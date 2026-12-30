import Foundation
import OrcaProtocol

public protocol RPCChannel: Sendable {
    func call(_ method: String, _ params: JSON) async throws -> JSON
    func call(_ method: String, _ params: JSON, executionHost: String) async throws -> JSON
    func subscribe(_ method: String, _ params: JSON) async throws -> AsyncThrowingStream<JSON, Error>
    func subscribe(_ method: String, _ params: JSON, executionHost: String) async throws -> AsyncThrowingStream<JSON, Error>
    func terminalStream(_ params: JSON, executionHost: String?) async throws -> AsyncThrowingStream<PTYWireEvent, Error>
    func disconnect() async
}

public extension RPCChannel {
    func subscribe(_ method: String, _ params: JSON, executionHost: String) async throws -> AsyncThrowingStream<JSON, Error> {
        throw OrcaError.incompatible("This connection cannot subscribe to an execution host.")
    }
    func terminalStream(_ params: JSON, executionHost: String?) async throws -> AsyncThrowingStream<PTYWireEvent, Error> {
        throw OrcaError.incompatible("This connection cannot stream an interactive terminal.")
    }

    func call(_ method: String, _ params: JSON, executionHost: String) async throws -> JSON {
        throw OrcaError.incompatible("This connection cannot route to an execution host.")
    }
}

public actor RPCConnection: RPCChannel {
    private enum Pending {
        case call(CheckedContinuation<JSON, Error>, deadline: Task<Void, Never>)
        case stream(AsyncThrowingStream<JSON, Error>.Continuation)
        case terminal(AsyncThrowingStream<PTYWireEvent, Error>.Continuation)

        func fail(_ error: any Error) {
            switch self {
            case let .call(continuation, deadline):
                deadline.cancel()
                continuation.resume(throwing: error)
            case let .stream(continuation):
                continuation.finish(throwing: error)
            case let .terminal(continuation):
                continuation.finish(throwing: error)
            }
        }
    }

    private let socket: any Socket
    private let credential: DeviceCredential
    private var frames: EncryptedFrames
    private var pending: [String: Pending] = [:]
    private var terminalStreams: [UInt32: String] = [:]
    private var outgoing: [SocketMessage] = []
    private var reader: Task<Void, Never>?
    private var writer: Task<Void, Never>?
    private var closed = false

    init(socket: any Socket, frames: EncryptedFrames, credential: DeviceCredential) {
        self.socket = socket
        self.frames = frames
        self.credential = credential
    }

    public func call(_ method: String, _ params: JSON) async throws -> JSON {
        try await request(method, params, executionHost: nil)
    }

    public func call(_ method: String, _ params: JSON, executionHost: String) async throws -> JSON {
        try await request(method, params, executionHost: executionHost)
    }

    private func request(_ method: String, _ params: JSON, executionHost: String?) async throws -> JSON {
        guard !closed else { throw OrcaError.disconnected }
        let id = UUID().uuidString.lowercased()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard !Task.isCancelled else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                let deadline = Task { [weak self] in
                    do {
                        try await Task.sleep(for: .seconds(30))
                        await self?.expire(id, error: OrcaError.timedOut)
                    } catch {}
                }
                pending[id] = .call(continuation, deadline: deadline)
                enqueue(id, method, params, executionHost: executionHost)
            }
        } onCancel: {
            Task { await self.expire(id, error: CancellationError()) }
        }
    }

    public func subscribe(_ method: String, _ params: JSON) throws -> AsyncThrowingStream<JSON, Error> {
        try subscribeTo(method, params, executionHost: nil)
    }

    public func subscribe(_ method: String, _ params: JSON, executionHost: String) async throws -> AsyncThrowingStream<JSON, Error> {
        try subscribeTo(method, params, executionHost: executionHost)
    }

    private func subscribeTo(_ method: String, _ params: JSON, executionHost: String?) throws -> AsyncThrowingStream<JSON, Error> {
        guard !closed else { throw OrcaError.disconnected }
        let id = UUID().uuidString.lowercased()
        let (stream, continuation) = AsyncThrowingStream<JSON, Error>.makeStream(bufferingPolicy: .bufferingOldest(128))
        continuation.onTermination = { [weak self] _ in
            Task { await self?.endStream(id, method: method, params: params, executionHost: executionHost) }
        }
        pending[id] = .stream(continuation)
        enqueue(id, method, params, executionHost: executionHost)
        return stream
    }

    public func terminalStream(_ params: JSON, executionHost: String?) async throws -> AsyncThrowingStream<PTYWireEvent, Error> {
        guard !closed, !Task.isCancelled,
              let terminal = params["terminal"].string, let client = params["client"]["id"].string else {
            throw OrcaError.disconnected
        }
        let id = UUID().uuidString.lowercased()
        let (stream, continuation) = AsyncThrowingStream<PTYWireEvent, Error>.makeStream(bufferingPolicy: .bufferingOldest(256))
        continuation.onTermination = { [weak self] _ in
            Task { await self?.endTerminal(id, terminal: terminal, client: client, executionHost: executionHost) }
        }
        pending[id] = .terminal(continuation)
        enqueue(id, "terminal.subscribe", params, executionHost: executionHost)
        return stream
    }

    public func disconnect() { close(OrcaError.disconnected) }

    private func enqueue(_ id: String, _ method: String, _ params: JSON, executionHost: String? = nil) {
        do {
            var fields = credential.rpcFields
            fields["id"] = .string(id)
            fields["method"] = .string(method)
            fields["params"] = params
            if let executionHost { fields["executionHost"] = .string(executionHost) }
            let payload = try JSON.object(fields).data()
            outgoing.append(.text(try frames.seal(payload, binary: false).base64EncodedString()))
        } catch {
            close(error)
            return
        }
        if reader == nil {
            reader = Task { [weak self, socket] in
                do {
                    while !Task.isCancelled {
                        let message = try await socket.receive()
                        guard let self else { return }
                        try await self.consume(message)
                    }
                } catch { await self?.close(OrcaError.disconnected) }
            }
        }
        if writer == nil { writer = Task { [weak self] in await self?.flush() } }
    }

    private func flush() async {
        defer { writer = nil }
        while !closed, !outgoing.isEmpty {
            let message = outgoing.removeFirst()
            do { try await socket.send(message) } catch {
                close(OrcaError.disconnected)
                return
            }
        }
    }

    private func consume(_ message: SocketMessage) throws {
        switch message {
        case let .binary(data):
            let plaintext = try frames.open(data, binary: true)
            guard let sid = PTYFrame.streamID(plaintext), let id = terminalStreams[sid],
                  case let .terminal(continuation) = pending[id] else { return }
            if case .dropped = continuation.yield(.frame(try PTYFrame(plaintext))) { throw OrcaError.disconnected }
        case let .text(text):
            if text == #"{"type":"keepalive-ack"}"# { return }
            guard let data = Data(base64Encoded: text), data.base64EncodedString() == text else {
                throw OrcaError.malformed("Invalid encrypted RPC frame.")
            }
            let reply = try JSON.parse(frames.open(data, binary: false))
            guard let id = reply["id"].string, let entry = pending[id] else { return }
            if reply["ok"].bool == false {
                pending.removeValue(forKey: id)
                terminalStreams = terminalStreams.filter { $0.value != id }
                entry.fail(OrcaError.refused(code: reply["error"]["code"].string ?? "rpc_error",
                                             message: reply["error"]["message"].string ?? "The host refused the request."))
                return
            }
            guard reply["ok"].bool == true, let result = reply.object?["result"] else {
                throw OrcaError.malformed("Invalid RPC reply.")
            }
            switch entry {
            case let .call(continuation, deadline):
                pending.removeValue(forKey: id)
                deadline.cancel()
                continuation.resume(returning: result)
            case let .stream(continuation):
                if reply["streaming"].bool == true {
                    if case .dropped = continuation.yield(result) { throw OrcaError.disconnected }
                } else {
                    pending.removeValue(forKey: id)
                    continuation.finish()
                }
            case let .terminal(continuation):
                if reply["streaming"].bool == true {
                    if result["type"].string == "subscribed", let value = result["streamId"].int,
                       let sid = UInt32(exactly: value), sid != 0 {
                        guard terminalStreams[sid] == nil || terminalStreams[sid] == id else {
                            throw OrcaError.malformed("Host reused an active PTY stream ID.")
                        }
                        terminalStreams[sid] = id
                    }
                    if case .dropped = continuation.yield(.rpc(result)) { throw OrcaError.disconnected }
                } else {
                    pending.removeValue(forKey: id)
                    terminalStreams = terminalStreams.filter { $0.value != id }
                    continuation.finish()
                }
            }
        }
    }

    private func endTerminal(_ id: String, terminal: String, client: String, executionHost: String?) {
        guard pending.removeValue(forKey: id) != nil, !closed else { return }
        terminalStreams = terminalStreams.filter { $0.value != id }
        enqueue(UUID().uuidString.lowercased(), "terminal.unsubscribe", .object([
            "requestId": .string(id), "subscriptionId": .string(terminal + ":" + client)
        ]), executionHost: executionHost)
    }

    private func expire(_ id: String, error: any Error) {
        pending.removeValue(forKey: id)?.fail(error)
    }

    private func endStream(_ id: String, method: String, params: JSON, executionHost: String?) {
        guard pending.removeValue(forKey: id) != nil, !closed else { return }
        let closeID = UUID().uuidString.lowercased()
        if method == "agentSession.subscribe", let session = params["sessionId"].string {
            enqueue(closeID, "agentSession.unsubscribe", .object([
                "sessionId": .string(session), "subscriptionId": .string(id)
            ]), executionHost: executionHost)
        } else if method == "nativeChat.subscribe", let token = params["subscriptionId"].string {
            enqueue(closeID, "nativeChat.unsubscribe", .object(["subscriptionId": .string(token)]), executionHost: executionHost)
        }
    }

    private func close(_ error: any Error) {
        guard !closed else { return }
        closed = true
        socket.close()
        reader?.cancel()
        writer?.cancel()
        outgoing.removeAll()
        let abandoned = pending
        pending.removeAll()
        terminalStreams.removeAll()
        for entry in abandoned.values { entry.fail(error) }
    }

    deinit { socket.close() }
}

public actor LogicalRPC {
    public struct Connection: Sendable {
        public let generation: UInt64
        public let path: HostPath
    }

    private let dial: @Sendable () async throws -> DialedHost
    private var ready: (generation: UInt64, host: DialedHost)?
    private var opening: Task<DialedHost, Error>?
    private var generation: UInt64 = 0

    public init(initial: DialedHost? = nil, dial: @escaping @Sendable () async throws -> DialedHost) {
        self.dial = dial
        if let initial {
            generation = 1
            ready = (1, initial)
        }
    }

    public func connect() async throws -> Connection {
        let (stamp, host) = try await acquire()
        return Connection(generation: stamp, path: host.path)
    }

    public func call(_ method: String, _ params: JSON = .object([:]), mutating: Bool = false,
                     executionHost: String? = nil, generation requiredGeneration: UInt64? = nil) async throws -> JSON {
        if let requiredGeneration, ready?.generation != requiredGeneration { throw OrcaError.disconnected }
        let (stamp, host) = try await acquire()
        if let requiredGeneration, stamp != requiredGeneration { throw OrcaError.disconnected }
        do {
            if let executionHost { return try await host.channel.call(method, params, executionHost: executionHost) }
            return try await host.channel.call(method, params)
        }
        catch let error as OrcaError {
            switch error {
            case .disconnected, .timedOut:
                await invalidate(stamp)
                if mutating { throw OrcaError.deliveryUnknown }
                throw error
            default: throw error
            }
        }
    }

    public func subscribe(_ method: String, _ params: JSON, executionHost: String? = nil,
                          generation requiredGeneration: UInt64? = nil) async throws -> (Connection, AsyncThrowingStream<JSON, Error>) {
        if let requiredGeneration, ready?.generation != requiredGeneration { throw OrcaError.disconnected }
        let (stamp, host) = try await acquire()
        if let requiredGeneration, stamp != requiredGeneration { throw OrcaError.disconnected }
        do {
            let stream = if let executionHost {
                try await host.channel.subscribe(method, params, executionHost: executionHost)
            } else {
                try await host.channel.subscribe(method, params)
            }
            return (Connection(generation: stamp, path: host.path), stream)
        } catch {
            await invalidate(stamp)
            throw error
        }
    }

    public func terminalStream(_ params: JSON, executionHost: String?, generation requiredGeneration: UInt64)
        async throws -> (Connection, AsyncThrowingStream<PTYWireEvent, Error>) {
        let (stamp, host) = try await acquire()
        guard stamp == requiredGeneration else { throw OrcaError.disconnected }
        do {
            let stream = try await host.channel.terminalStream(params, executionHost: executionHost)
            return (Connection(generation: stamp, path: host.path), stream)
        } catch let error as OrcaError where error == .disconnected {
            await invalidate(stamp)
            throw error
        }
    }

    public func invalidate(_ stamp: UInt64) async {
        guard let current = ready, current.generation == stamp else { return }
        ready = nil
        await current.host.channel.disconnect()
    }

    public func disconnect() async {
        generation += 1
        opening?.cancel()
        opening = nil
        if let current = ready {
            ready = nil
            await current.host.channel.disconnect()
        }
    }

    private func acquire() async throws -> (UInt64, DialedHost) {
        if let ready { return ready }
        if opening == nil {
            generation += 1
            opening = Task { try await dial() }
        }
        let stamp = generation
        guard let task = opening else { throw OrcaError.disconnected }
        let host: DialedHost
        do { host = try await task.value } catch {
            if generation == stamp { opening = nil }
            throw error
        }
        guard generation == stamp else {
            await host.channel.disconnect()
            throw OrcaError.disconnected
        }
        if let ready { return ready }
        opening = nil
        ready = (stamp, host)
        return (stamp, host)
    }
}
