import CryptoKit
import Foundation
import OrcaProtocol
import OrcaTransport

public struct HostStatus: Sendable {
    public let runtimeID: String
    public let name: String?
    public let protocolVersion: Int?
    public let pairedDeviceID: String?
    public let capabilities: Set<String>

    public init(_ value: JSON) throws {
        guard let id = value["runtimeId"].string, !id.isEmpty else {
            throw OrcaError.malformed("Host status has no runtime identity.")
        }
        runtimeID = id
        pairedDeviceID = value["pairedDeviceId"].string
        name = value["machineName"].string
        protocolVersion = value["protocolVersion"].int
        capabilities = Set(value["capabilities"].array?.compactMap(\.string) ?? [])
        if (protocolVersion ?? 2) < 2 || (value["minCompatibleMobileVersion"].int ?? 0) > 3 {
            throw OrcaError.incompatible("This Orca host is below the supported protocol version.")
        }
    }

    public func acceptsPairedIdentity(savedRuntime: String, credential: DeviceCredential) -> Bool {
        if case let .key(deviceID, _) = credential, let pairedDeviceID { return pairedDeviceID == deviceID }
        return savedRuntime == runtimeID || (pairedDeviceID?.isEmpty == false && credential.isLegacyToken)
    }

}

public struct Pairing: Sendable {
    private let store: any CredentialStore

    public init(store: any CredentialStore) { self.store = store }

    public func pair(_ offer: PairingOffer, deviceLabel: String) async throws -> SavedHost {
        guard offer.scope != "runtime",
              let key = Data(base64Encoded: offer.publicKeyB64) else {
            throw OrcaError.incompatible("Use an Orca mobile pairing offer.")
        }
        let ticket = DeviceCredential.token(offer.deviceToken)
        let relay = offer.relay.map { RelayAccess(endpoint: $0.endpoint, token: $0.inviteToken) }
        let opening = try await Self.dial(endpoint: offer.directURL, relay: relay, invite: true,
                                          publicKey: key, credential: ticket)
        do {
            let status = try await HostStatus(opening.channel.call("status.get", .object([:])))
            let relayAccess = try await installRelay(offer.relay, on: opening, publicKey: key)
            let credential = try await finalize(ticket, status: status, host: opening, deviceLabel: deviceLabel)
            let existing = try? await store.hosts().first { $0.publicKey == key }
            let saved = SavedHost(
                id: existing?.id ?? status.runtimeID, name: status.name ?? offer.directURL?.host ?? "Orca Host",
                endpoint: offer.directURL?.absoluteString, publicKey: key, credential: credential, relay: relayAccess
            )
            try await store.save(saved)
            await opening.channel.disconnect()
            return saved
        } catch {
            await opening.channel.disconnect()
            throw error
        }
    }

    public static func dial(_ saved: SavedHost, store: (any CredentialStore)? = nil) async throws -> DialedHost {
        let stored = try? await store?.hosts().first { $0.id == saved.id && $0.credential == saved.credential && $0.publicKey == saved.publicKey }
        let host = stored ?? saved
        let endpoint = host.endpoint.flatMap(PairingOffer.directURL)
        var candidates: [@Sendable () async throws -> DialedHost] = []
        if let endpoint {
            candidates.append {
                let link = try await HostDialer.direct(url: endpoint, publicKey: host.publicKey, credential: host.credential)
                return try await validate(link, for: host)
            }
        }
        if let relay = host.relay {
            candidates.append {
                if endpoint != nil { try await Task.sleep(for: .milliseconds(300)) }
                let link = try await HostDialer.relay(relay, invite: false, publicKey: host.publicKey, credential: host.credential)
                return try await validate(link, for: host)
            }
        }
        let candidate = try await HostDialer.race(candidates)
        if let store, candidate.path == .relay {
            await rememberEndpoints(candidate, for: host, in: store)
        }
        return candidate
    }

    private static func validate(_ candidate: DialedHost, for host: SavedHost) async throws -> DialedHost {
        do {
            if case .token = host.credential {
                do {
                    _ = try await candidate.channel.call("runtime.clientCapabilities.update", .object([
                        "clientCapabilities": .array(HostDialer.clientCapabilities.map(JSON.string))
                    ]))
                } catch let OrcaError.refused(code, _) where code == "method_not_found" {}
            }
            let status = try await HostStatus(candidate.channel.call("status.get", .object([:])))
            guard status.acceptsPairedIdentity(savedRuntime: host.id, credential: host.credential) else {
                throw OrcaError.malformed("The authenticated host did not confirm the paired device.")
            }
            return candidate
        } catch {
            await candidate.channel.disconnect()
            throw error
        }
    }

    private static func rememberEndpoints(_ link: DialedHost, for host: SavedHost, in store: any CredentialStore) async {
        let reply = try? await link.channel.call("pairing.getDirectEndpoints", .object([:]))
        let direct = reply?["v"].int == 1 ? reply?["endpoints"].array?.prefix(64)
            .compactMap { $0.string.flatMap(PairingOffer.directURL) }.first?.absoluteString : nil
        guard !Task.isCancelled, let known = try? await store.hosts().first(where: { $0.id == host.id }), known == host else { return }
        let relay = host.relay.map { RelayAccess(endpoint: link.relayEndpoint ?? $0.endpoint, token: $0.token) }
        let refreshed = SavedHost(id: host.id, name: host.name, endpoint: direct ?? host.endpoint,
                                  publicKey: host.publicKey, credential: host.credential, relay: relay)
        if refreshed != host { try? await store.save(refreshed) }
    }

    private static func dial(endpoint: URL?, relay: RelayAccess?, invite: Bool, publicKey: Data,
                             credential: DeviceCredential) async throws -> DialedHost {
        var candidates: [@Sendable () async throws -> DialedHost] = []
        if let endpoint {
            candidates.append { try await HostDialer.direct(url: endpoint, publicKey: publicKey, credential: credential) }
        }
        if let relay {
            candidates.append {
                if endpoint != nil { try await Task.sleep(for: .milliseconds(300)) }
                return try await HostDialer.relay(relay, invite: invite, publicKey: publicKey, credential: credential)
            }
        }
        return try await HostDialer.race(candidates)
    }

    private func installRelay(_ offer: RelayOffer?, on host: DialedHost, publicKey: Data) async throws -> RelayAccess? {
        guard let offer else { return nil }
        let token = try secureRandom().orcaBase64URL
        let requestID = UUID().uuidString.lowercased()
        let digest = Data(SHA256.hash(data: Data(token.utf8))).orcaBase64URL
        let installed: JSON
        do {
            installed = try await host.channel.call("pairing.provisionRelay",
                                                    .object(["reqId": .string(requestID), "newResumeTokenHash": .string(digest)]))
        } catch let OrcaError.refused(code, _) where host.path == .direct && code == "method_not_found" {
            return nil
        }
        let reply = try await host.channel.call("pairing.getEndpoints", .object(["installReqId": .string(requestID)]))
        guard reply["v"] == .integer(1), installed["v"] == .integer(1), installed["reqId"] == .string(requestID),
              installed["currentVersion"].int.map({ $0 > 0 }) == true,
              installed["authorizationMode"].string == (host.path == .direct ? "authenticated-direct" : "relay-basis"),
              reply["installStatus"]["state"] == .string("committed"),
              reply["installStatus"]["result"] == installed else {
            throw OrcaError.malformed("Relay credential installation could not be confirmed.")
        }
        let endpoint = try JSONDecoder().decode(RelayEndpoint.self, from: reply["relay"].data())
        guard endpoint.isValid, endpoint.relayHostId == offer.endpoint.relayHostId,
              endpoint.relayHostId == Data(SHA256.hash(data: publicKey).prefix(12)).orcaBase64URL,
              endpoint.directorUrl == offer.endpoint.directorUrl else {
            throw OrcaError.malformed("Relay assignment does not match the paired host.")
        }
        return RelayAccess(endpoint: endpoint, token: token)
    }

    private func finalize(_ ticket: DeviceCredential, status: HostStatus, host: DialedHost,
                          deviceLabel: String) async throws -> DeviceCredential {
        if status.capabilities.contains("pairing.device-key.v1") {
            let key = DeviceKey()
            do {
                let reply = try await host.channel.call("pairing.registerDeviceKey", .object([
                    "devicePublicKeyB64": .string(key.publicKeyB64),
                    "deviceProofB64": .string(try key.proof("register", transcriptHash: host.transcriptHash)),
                    "deviceLabel": .string(String(deviceLabel.prefix(64)))
                ]))
                guard let id = reply["deviceId"].string, !id.isEmpty else {
                    throw OrcaError.malformed("The registered device has no ID.")
                }
                return .key(deviceId: id, secret: key.secret)
            } catch let OrcaError.refused(code, _) where code == "method_not_found" {}
        }
        if status.capabilities.contains("pairing.ticket-exchange.v1") {
            let key = try secureRandom().prefix(24).map { String(format: "%02x", $0) }.joined()
            do {
                let answer = try await host.channel.call("pairing.exchangeTicket", .object(["deviceToken": .string(key)]))
                guard answer["deviceId"].string != nil else { throw OrcaError.malformed("The host did not confirm the ticket exchange.") }
                return .token(key)
            } catch let OrcaError.refused(code, _) where code == "method_not_found" {}
        }
        return ticket
    }

    private func secureRandom() throws -> Data {
        Data(Curve25519.Signing.PrivateKey().rawRepresentation)
    }
}

private extension DeviceCredential {
    var isLegacyToken: Bool {
        if case .token = self { return true }
        return false
    }
}
