import Foundation
import OrcaProtocol

public struct RelayAccess: Codable, Equatable, Sendable {
    public let endpoint: RelayEndpoint
    public let token: String

    public init(endpoint: RelayEndpoint, token: String) {
        self.endpoint = endpoint
        self.token = token
    }
}

enum RelayWire {
    static func authenticate(_ token: String) -> JSON {
        .object(["type": .string("relay-auth"), "v": .integer(1),
                 "mode": .string("connect"), "credential": .string(token)])
    }

    static func move(_ message: JSON, from previous: RelayEndpoint) throws -> RelayEndpoint {
        guard message["type"] == .string("relay-moved"), message["v"] == .integer(1),
              let cell = message["cellUrl"].string, let epoch = message["assignmentEpoch"].int,
              epoch > previous.assignmentEpoch else {
            throw OrcaError.malformed("Relay did not return a newer assignment.")
        }
        let next = RelayEndpoint(directorUrl: previous.directorUrl, cellUrl: cell,
                                 assignmentEpoch: epoch, relayHostId: previous.relayHostId)
        guard next.isValid else { throw OrcaError.malformed("Invalid Relay assignment.") }
        return next
    }
}

public extension HostDialer {
    static func relay(_ access: RelayAccess, invite: Bool, publicKey: Data,
                      credential: DeviceCredential) async throws -> DialedHost {
        guard Data(orcaBase64URL: access.token)?.count == 32 else {
            throw OrcaError.malformed("Invalid Relay credential.")
        }
        do {
            return try await attachCell(access, invite: invite, publicKey: publicKey, credential: credential)
        } catch {
            try Task.checkCancellation()
            if case let OrcaError.refused(code, _) = error, !["relay_4404", "relay_4503"].contains(code) {
                throw error
            }
            if case OrcaError.malformed = error { throw error }
            let endpoint = try await resolveRelay(access, invite: invite)
            return try await attachCell(RelayAccess(endpoint: endpoint, token: access.token), invite: invite,
                                        publicKey: publicKey, credential: credential)
        }
    }

    private static func attachCell(_ access: RelayAccess, invite: Bool, publicKey: Data,
                                   credential: DeviceCredential) async throws -> DialedHost {
        let socket = WebSocket(try access.endpoint.webSocketURL(), authorization: access.token)
        let frames = try await opening(socket: socket) {
            try await socket.send(SocketMessage(json: RelayWire.authenticate(access.token)))
            let reply = try await socket.receive().json()
            guard reply["type"] == .string("relay-hello") else {
                throw OrcaError.incompatible("The Relay cell did not accept the connection.")
            }
            if reply["ok"].bool == false {
                throw OrcaError.refused(code: "relay_\(reply["code"].int ?? 0)", message: "Relay refused the connection.")
            }
            guard reply["ok"].bool == true,
                  reply["credentialKind"] == .string(invite ? "invite" : "resume"),
                  reply["leaseExpiresAt"].int != nil, reply["e2eeHelloForwarded"].bool != true else {
                throw OrcaError.malformed("Invalid Relay hello.")
            }
            return try await handshake(socket: socket, publicKey: publicKey, credential: credential,
                                       relayHostID: access.endpoint.relayHostId)
        }
        return DialedHost(channel: RPCConnection(socket: socket, frames: frames, credential: credential),
                          path: .relay, relayEndpoint: access.endpoint, transcriptHash: frames.schedule.transcriptHash)
    }

    private static func resolveRelay(_ access: RelayAccess, invite: Bool) async throws -> RelayEndpoint {
        if invite {
            let socket = WebSocket(try access.endpoint.webSocketURL(director: true))
            defer { socket.close() }
            return try await opening(socket: socket) {
                try await socket.send(SocketMessage(json: RelayWire.authenticate(access.token)))
                return try RelayWire.move(await socket.receive().json(), from: access.endpoint)
            }
        }

        guard access.endpoint.isValid, let url = URL(string: access.endpoint.directorUrl + "/v1/resolve") else {
            throw OrcaError.malformed("Invalid Relay Director address.")
        }
        var request = URLRequest(url: url, timeoutInterval: 8)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSON.object([
            "v": .integer(1), "relayHostId": .string(access.endpoint.relayHostId), "resumeToken": .string(access.token)
        ]).data()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        let session = URLSession(configuration: configuration, delegate: RejectRedirects(), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let (raw, response) = try await session.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200, raw.count <= 16_384 else {
            throw OrcaError.disconnected
        }
        let reply = try JSON.parse(raw)
        guard reply["v"] == .integer(1), reply["leaseExpiresAt"].int != nil, let next = reply["cellUrl"].string,
              let epoch = reply["assignmentEpoch"].int, epoch >= access.endpoint.assignmentEpoch else {
            throw OrcaError.malformed("Invalid Relay resolve response.")
        }
        let endpoint = RelayEndpoint(directorUrl: access.endpoint.directorUrl, cellUrl: next,
                                     assignmentEpoch: epoch, relayHostId: access.endpoint.relayHostId)
        guard endpoint.isValid else { throw OrcaError.malformed("Invalid Relay address.") }
        return endpoint
    }

    static func race(_ candidates: [@Sendable () async throws -> DialedHost]) async throws -> DialedHost {
        try await withThrowingTaskGroup(of: DialedHost.self) { group in
            for candidate in candidates { group.addTask(operation: candidate) }
            var winner: DialedHost?
            var failure: any Error = OrcaError.disconnected
            while !group.isEmpty {
                do {
                    guard let result = try await group.next() else { break }
                    if winner == nil {
                        winner = result
                        group.cancelAll()
                    } else {
                        await result.channel.disconnect()
                    }
                } catch { failure = error }
            }
            if Task.isCancelled {
                await winner?.channel.disconnect()
                throw CancellationError()
            }
            guard let winner else { throw failure }
            return winner
        }
    }
}
