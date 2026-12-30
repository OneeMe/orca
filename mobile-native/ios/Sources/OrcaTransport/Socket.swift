import Foundation
import OrcaProtocol

enum SocketMessage: Sendable {
    case text(String)
    case binary(Data)

    init(json: JSON) throws {
        self = .text(String(decoding: try json.data(), as: UTF8.self))
    }

    func json() throws -> JSON {
        guard case let .text(text) = self else { throw OrcaError.malformed("Expected a text frame.") }
        return try JSON.parse(Data(text.utf8))
    }
}

protocol Socket: Sendable {
    func send(_ message: SocketMessage) async throws
    func receive() async throws -> SocketMessage
    func close()
}

final class RejectRedirects: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? { nil }
}

final class WebSocket: Socket, Sendable {
    private let session: URLSession
    private let task: URLSessionWebSocketTask

    init(_ url: URL, authorization: String? = nil) {
        var request = URLRequest(url: url, timeoutInterval: 15)
        if let authorization { request.setValue("Bearer \(authorization)", forHTTPHeaderField: "Authorization") }
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        session = URLSession(configuration: config, delegate: RejectRedirects(), delegateQueue: nil)
        task = session.webSocketTask(with: request)
        task.maximumMessageSize = 8 * 1024 * 1024
        task.resume()
    }

    func send(_ message: SocketMessage) async throws {
        switch message {
        case let .text(text): try await task.send(.string(text))
        case let .binary(data): try await task.send(.data(data))
        }
    }

    func receive() async throws -> SocketMessage {
        switch try await task.receive() {
        case let .string(text): return .text(text)
        case let .data(data): return .binary(data)
        @unknown default: throw OrcaError.malformed("Unsupported WebSocket message.")
        }
    }

    func close() {
        task.cancel(with: .goingAway, reason: nil)
        session.invalidateAndCancel()
    }

    deinit { close() }
}

func opening<T: Sendable>(socket: any Socket, _ work: @Sendable () async throws -> T) async throws -> T {
    let deadline = Task {
        try await Task.sleep(for: .seconds(12))
        socket.close()
    }
    defer { deadline.cancel() }
    return try await withTaskCancellationHandler(operation: {
        do {
            let value = try await work()
            try Task.checkCancellation()
            return value
        } catch {
            socket.close()
            throw error
        }
    }, onCancel: { socket.close() })
}

public enum HostPath: String, Sendable { case direct, relay }

public struct DialedHost: Sendable {
    public let channel: any RPCChannel
    public let path: HostPath
    public let relayEndpoint: RelayEndpoint?
    public let transcriptHash: Data

    public init(channel: any RPCChannel, path: HostPath, relayEndpoint: RelayEndpoint?, transcriptHash: Data) {
        self.channel = channel
        self.path = path
        self.relayEndpoint = relayEndpoint
        self.transcriptHash = transcriptHash
    }
}

public enum HostDialer {
    public static let clientCapabilities = [
        "agent-session.structured.v1", "agent-session.structured.claude.v1",
        "agent-session.structured.registered-agents.v1", "agent-session.structured.pi-dialogs.v1",
        "agent-session.current-requests.v1", "agent-session.turn-item.v1",
    ]

    public static func direct(url: URL, publicKey: Data, credential: DeviceCredential) async throws -> DialedHost {
        let socket = WebSocket(url)
        let frames = try await opening(socket: socket) {
            try await handshake(socket: socket, publicKey: publicKey, credential: credential, relayHostID: nil)
        }
        return DialedHost(channel: RPCConnection(socket: socket, frames: frames, credential: credential),
                          path: .direct, relayEndpoint: nil, transcriptHash: frames.schedule.transcriptHash)
    }

    // When only a local listener is available, this exercises the real WebSocket/hello without a device credential.
    public static func probeHello(url: URL) async throws -> String {
        let socket = WebSocket(url)
        defer { socket.close() }
        return try await opening(socket: socket) {
            let hello = try ClientHandshake(pinnedKey: Data(repeating: 0, count: 32)).hello
            try await socket.send(SocketMessage(json: hello))
            let ready = try await socket.receive().json()
            guard ready["type"] == .string("e2ee_ready"), ready["v"] == .integer(2),
                  ready["context"] == hello["context"], ready["clientNonceB64"] == hello["clientNonceB64"],
                  let key = ready["desktopPublicKeyB64"].string, Data(base64Encoded: key)?.count == 32 else {
                throw OrcaError.incompatible("The listener did not return an Orca v2 hello response.")
            }
            return "Orca returned e2ee_ready v2 and echoed the client nonce."
        }
    }

    static func handshake(socket: any Socket, publicKey: Data, credential: DeviceCredential,
                          relayHostID: String?) async throws -> EncryptedFrames {
        let handshake = try ClientHandshake(pinnedKey: publicKey, relayHostID: relayHostID)
        try await socket.send(SocketMessage(json: handshake.hello))
        var frames = try handshake.accept(await socket.receive().json())
        let transcript = frames.schedule.transcriptHash
        var auth: [String: JSON] = [
            "type": .string("e2ee_auth"), "v": .integer(2), "transcriptHashB64": .string(transcript.base64EncodedString())
        ]
        switch credential {
        case let .token(token):
            auth["deviceToken"] = .string(token)
        case let .key(deviceId, secret):
            auth["deviceId"] = .string(deviceId)
            auth["deviceProofB64"] = .string(try DeviceKey(secret: secret).proof("auth", transcriptHash: transcript))
            auth["clientCapabilities"] = .array(clientCapabilities.map(JSON.string))
        }
        let sealed = try frames.seal(JSON.object(auth).data(), binary: false)
        try await socket.send(.text(sealed.base64EncodedString()))
        guard case let .text(text) = try await socket.receive(),
              let frame = Data(base64Encoded: text), frame.base64EncodedString() == text else {
            throw OrcaError.malformed("Invalid encrypted authentication reply.")
        }
        let reply = try JSON.parse(frames.open(frame, binary: false))
        guard reply == .object([
            "type": .string("e2ee_authenticated"), "v": .integer(2),
            "transcriptHashB64": .string(transcript.base64EncodedString())
        ]) else {
            throw OrcaError.refused(code: reply["error"]["code"].string ?? "bad_auth",
                                    message: "The host rejected this device credential.")
        }
        return frames
    }
}
