import CryptoKit
import Foundation
import Testing
@testable import OrcaProtocol
@testable import OrcaTransport

@Test func advertisesStructuredSessionAudienceDuringKeyAuthentication() async throws {
    let device = DeviceKey()
    let host = CapabilityHandshakeSocket()
    _ = try await HostDialer.handshake(socket: host, publicKey: host.publicKey,
                                      credential: .key(deviceId: "fixture", secret: device.secret),
                                      relayHostID: nil)
    let auth = await host.authentication
    let scope = Set(auth["clientCapabilities"].array?.compactMap(\.string) ?? [])
    #expect(auth["deviceId"] == .string("fixture"))
    #expect(scope.isSuperset(of: [
        "agent-session.structured.v1", "agent-session.structured.claude.v1",
        "agent-session.structured.registered-agents.v1", "agent-session.structured.pi-dialogs.v1",
        "agent-session.current-requests.v1", "agent-session.turn-item.v1"
    ]))
}

private actor CapabilityHandshakeSocket: Socket {
    private let host = Curve25519.KeyAgreement.PrivateKey()
    nonisolated var publicKey: Data { host.publicKey.rawRepresentation }
    private var frames: EncryptedFrames?
    private var reply: SocketMessage?
    private(set) var authentication: JSON = .null

    func send(_ message: SocketMessage) throws {
        if var frames {
            guard case let .text(text) = message else { throw OrcaError.disconnected }
            let envelope = try #require(Data(base64Encoded: text))
            authentication = try JSON.parse(frames.open(envelope, binary: false))
            let accepted = JSON.object([
                "type": .string("e2ee_authenticated"), "v": .integer(2),
                "transcriptHashB64": .string(frames.schedule.transcriptHash.base64EncodedString())
            ])
            reply = .text(try frames.seal(accepted.data(), binary: false).base64EncodedString())
            self.frames = frames
            return
        }

        let hello = try message.json()
        let clientKey = try #require(Data(base64Encoded: hello["clientPublicKeyB64"].string ?? ""))
        let clientNonce = try #require(Data(base64Encoded: hello["clientNonceB64"].string ?? ""))
        let nonce = Data(repeating: 42, count: 32)
        let transcript = ClientHandshake.transcript(clientPublic: clientKey, clientNonce: clientNonce,
                                                    desktopPublic: publicKey, desktopNonce: nonce,
                                                    transport: "direct", relayHostID: nil)
        let shared = try SodiumBox.shared(secret: host.rawRepresentation, peer: clientKey)
        frames = EncryptedFrames(schedule: KeySchedule(shared: shared, transcript: transcript,
                                                       clientNonce: clientNonce, desktopNonce: nonce),
                                 isResponder: true)
        reply = try SocketMessage(json: .object([
            "type": .string("e2ee_ready"), "v": .integer(2), "context": hello["context"],
            "clientNonceB64": hello["clientNonceB64"], "desktopNonceB64": .string(nonce.base64EncodedString()),
            "desktopPublicKeyB64": .string(publicKey.base64EncodedString()),
            "selection": .object(["framing": .integer(2), "payloadKinds": .array([.string("text"), .string("binary")])])
        ]))
    }

    func receive() throws -> SocketMessage { try #require(reply) }

    nonisolated func close() {}
}

@Test(.timeLimit(.minutes(1))) func routesEncryptedUnaryAndStreamingResponses() async throws {
    let key = Data(repeating: 1, count: 32)
    let keys = KeySchedule(shared: key, transcript: Data(), clientNonce: key, desktopNonce: key)
    let socket = LoopbackSocket(keys: keys)
    let peer = RPCConnection(socket: socket, frames: EncryptedFrames(schedule: keys), credential: .token("fixture"))
    let status = try await peer.call("status.get", .object([:]))
    #expect(status["runtimeId"].string == "fixture-host")

    let routed = try await peer.call("repo.list", .object(["deferInlineIcons": .bool(true)]), executionHost: "runtime:worker")
    #expect(routed["target"] == .string("runtime:worker"))
    #expect(routed["params"] == .object(["deferInlineIcons": .bool(true)]))

    let stream = try await peer.subscribe("agentSession.subscribe", .object(["sessionId": .string("chat")]))
    var reader = stream.makeAsyncIterator()
    #expect(try await reader.next()?["type"].string == "snapshot")
    #expect(try await reader.next()?["type"].string == "end")

    let terminal = try await peer.terminalStream(.object([
        "terminal": .string("fixture-terminal"),
        "client": .object(["id": .string("fixture-phone")])
    ]), executionHost: "runtime:worker")
    var terminalReader = terminal.makeAsyncIterator()
    guard case let .rpc(subscribed) = try await terminalReader.next() else {
        Issue.record("PTY did not receive its subscription acknowledgement")
        return
    }
    #expect(subscribed["streamId"] == .integer(19))
    guard case let .frame(output) = try await terminalReader.next() else {
        Issue.record("PTY did not receive the authenticated binary frame")
        return
    }
    #expect(output.opcode == .output && output.payload == Data("中".utf8))
    await peer.disconnect()
}

@Test func reconnectCoalescesDialsAndNeverReplaysAnAmbiguousWrite() async throws {
    let counter = DialCounter()
    let logical = LogicalRPC {
        let peer = await counter.make()
        return DialedHost(channel: peer, path: .direct, relayEndpoint: nil, transcriptHash: Data())
    }
    async let first = logical.connect()
    async let second = logical.connect()
    let (a, b) = try await (first, second)
    #expect(a.generation == b.generation)
    #expect(await counter.dials == 1)
    await #expect(throws: OrcaError.deliveryUnknown) {
        _ = try await logical.call("agentSession.send", mutating: true)
    }
    #expect(await counter.dials == 1)
    #expect(try await logical.connect().generation > a.generation)
    await logical.invalidate(a.generation)
    #expect(await counter.dials == 2)
    #expect(try await logical.call("status.get")["runtimeId"] == .string("fixture-host"))
    #expect(await counter.dials == 2)
    await logical.disconnect()
}

@Test func relayFramesAcceptOnlyNewerAssignment() throws {
    let previous = RelayEndpoint(directorUrl: "https://directory.example", cellUrl: "https://cell.example",
                                 assignmentEpoch: 4, relayHostId: "AbCdEf0123_-xyZ9")
    #expect(RelayWire.authenticate("token") == .object([
        "type": .string("relay-auth"), "v": .integer(1), "mode": .string("connect"), "credential": .string("token")
    ]))
    let move: JSON = .object([
        "type": .string("relay-moved"), "v": .integer(1), "cellUrl": .string("https://new.example"),
        "assignmentEpoch": .integer(5)
    ])
    let next = try RelayWire.move(move, from: previous)
    #expect(next.cellUrl == "https://new.example")
    #expect(throws: OrcaError.self) { try RelayWire.move(move, from: next) }
}

private actor LoopbackSocket: Socket {
    private var server: EncryptedFrames
    private let stream: AsyncStream<SocketMessage>
    private nonisolated let replies: AsyncStream<SocketMessage>.Continuation

    init(keys: KeySchedule) {
        server = EncryptedFrames(schedule: keys, isResponder: true)
        (stream, replies) = AsyncStream<SocketMessage>.makeStream()
    }

    func send(_ message: SocketMessage) throws {
        guard case let .text(encoded) = message, let bytes = Data(base64Encoded: encoded) else {
            throw OrcaError.malformed("Expected encrypted request.")
        }
        let request = try JSON.parse(server.open(bytes, binary: false))
        guard request["deviceToken"].string == "fixture" else { throw OrcaError.malformed("Missing request credential.") }
        switch request["method"].string {
        case "status.get":
            try reply(id: request["id"], result: .object(["runtimeId": .string("fixture-host")]), streaming: false)
        case "repo.list":
            try reply(id: request["id"], result: .object(["target": request["executionHost"], "params": request["params"]]), streaming: false)
        case "terminal.subscribe":
            guard request["executionHost"].string == "runtime:worker" else {
                throw OrcaError.malformed("Missing the PTY execution host.")
            }
            try reply(id: request["id"], result: .object([
                "type": .string("subscribed"), "streamId": .integer(19)
            ]), streaming: true)
            let header = Data([0x74, 1, 1, 0, 19, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0])
            replies.yield(.binary(try server.seal(header + Data("中".utf8), binary: true)))
        case "agentSession.subscribe":
            try reply(id: request["id"], result: .object(["type": .string("snapshot")]), streaming: true)
            try reply(id: request["id"], result: .object(["type": .string("end")]), streaming: true)
        default: break
        }
    }

    func receive() async throws -> SocketMessage {
        try await queue.take(from: stream)
    }

    nonisolated func close() { replies.finish() }

    private let queue = MessageQueue()

    private func reply(id: JSON, result: JSON, streaming: Bool) throws {
        var fields: [String: JSON] = ["id": id, "ok": .bool(true), "result": result]
        if streaming { fields["streaming"] = .bool(true) }
        replies.yield(.text(try server.seal(JSON.object(fields).data(), binary: false).base64EncodedString()))
    }
}

private actor MessageQueue {
    func take(from stream: AsyncStream<SocketMessage>) async throws -> SocketMessage {
        var iterator = stream.makeAsyncIterator()
        guard let message = await iterator.next() else { throw OrcaError.disconnected }
        return message
    }
}

private actor DialCounter {
    private(set) var dials = 0
    func make() -> FailingPeer {
        dials += 1
        return FailingPeer()
    }
}

private actor FailingPeer: RPCChannel {
    func call(_ method: String, _ params: JSON) throws -> JSON {
        if method == "agentSession.send" { throw OrcaError.disconnected }
        return .object(["runtimeId": .string("fixture-host")])
    }

    func subscribe(_ method: String, _ params: JSON) throws -> AsyncThrowingStream<JSON, Error> {
        throw OrcaError.disconnected
    }

    func disconnect() {}
}
