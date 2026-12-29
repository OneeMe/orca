import Foundation
import CryptoKit

public struct RelayEndpoint: Codable, Equatable, Sendable {
    public let v: Int
    public let directorUrl: String
    public let cellUrl: String
    public let assignmentEpoch: Int
    public let relayHostId: String
    public let e2eeFraming: Int

    public init(directorUrl: String, cellUrl: String, assignmentEpoch: Int, relayHostId: String) {
        self.v = 1
        self.directorUrl = directorUrl
        self.cellUrl = cellUrl
        self.assignmentEpoch = assignmentEpoch
        self.relayHostId = relayHostId
        self.e2eeFraming = 2
    }

    public var isValid: Bool {
        v == 1 && e2eeFraming == 2 && (0...9_007_199_254_740_991).contains(assignmentEpoch)
            && Self.isOrigin(directorUrl) && Self.isOrigin(cellUrl)
            && relayHostId.utf8.count == 16 && Data(orcaBase64URL: relayHostId)?.count == 12
    }

    public static func isOrigin(_ raw: String) -> Bool {
        guard raw.utf8.count <= 2048, let parts = URLComponents(string: raw),
              parts.scheme == "https", let host = parts.host, host == host.lowercased(), !host.isEmpty,
              parts.user == nil, parts.password == nil, parts.path.isEmpty,
              parts.query == nil, parts.fragment == nil, parts.port != 443, parts.port != 0 else {
            return false
        }
        return parts.string == raw
    }

    public func webSocketURL(director: Bool = false) throws -> URL {
        let origin = director ? directorUrl : cellUrl
        guard isValid, let url = URL(string: "wss" + origin.dropFirst(5) + "/v1/connect/" + relayHostId) else {
            throw OrcaError.malformed("Invalid Relay address.")
        }
        return url
    }
}

public struct RelayOffer: Codable, Equatable, Sendable {
    public let inviteToken: String
    public let inviteExpiresAt: Int
    public let endpoint: RelayEndpoint

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        inviteToken = try values.decode(String.self, forKey: .inviteToken)
        inviteExpiresAt = try values.decode(Int.self, forKey: .inviteExpiresAt)
        endpoint = try RelayEndpoint(from: decoder)
    }

    public func encode(to encoder: any Encoder) throws {
        try endpoint.encode(to: encoder)
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(inviteToken, forKey: .inviteToken)
        try values.encode(inviteExpiresAt, forKey: .inviteExpiresAt)
    }

    private enum CodingKeys: String, CodingKey { case inviteToken, inviteExpiresAt }
}

public struct PairingOffer: Decodable, Equatable, Sendable {
    public let v: Int
    public let endpoint: String
    public let deviceToken: String
    public let publicKeyB64: String
    public let pairedDeviceId: String?
    public let scope: String?
    public let hostDescriptor: JSON?
    public let relay: RelayOffer?

    public static func parse(_ input: String, now: Date = .now) throws -> PairingOffer {
        let invalid = OrcaError.malformed("Invalid or unsupported Orca pairing code.")
        guard input.utf8.count <= 132_096 else { throw invalid }
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let code: String
        if trimmed.lowercased().hasPrefix("orca://") {
            guard let parts = URLComponents(string: trimmed), parts.scheme?.lowercased() == "orca",
                  parts.host?.lowercased() == "pair", parts.user == nil, parts.password == nil,
                  parts.port == nil, ["", "/"].contains(parts.path),
                  let value = parts.queryItems?.first(where: { $0.name == "code" })?.value ?? parts.fragment else {
                throw invalid
            }
            code = value
        } else {
            code = trimmed
        }
        guard !code.isEmpty, code.utf8.count <= 131_072,
              let data = Data(orcaBase64URL: code) ?? Data(base64Encoded: code),
              let offer = try? JSONDecoder().decode(PairingOffer.self, from: data),
              offer.v == 2, !offer.deviceToken.isEmpty, offer.deviceToken.utf8.count <= 65_536,
              !offer.endpoint.isEmpty, offer.endpoint.utf8.count <= 16_384,
              let publicKey = Data(base64Encoded: offer.publicKeyB64),
              publicKey.count == 32, publicKey.base64EncodedString() == offer.publicKeyB64,
              offer.scope.map({ ["mobile", "runtime"].contains($0) }) ?? true,
              offer.pairedDeviceId.map({ !$0.isEmpty && $0.utf16.count <= 128 }) ?? true else {
            throw invalid
        }
        if let relay = offer.relay {
            let time = now.timeIntervalSince1970 * 1000
            guard offer.scope != "runtime", relay.endpoint.isValid,
                  Data(orcaBase64URL: relay.inviteToken)?.count == 32,
                  relay.inviteExpiresAt >= 0, Double(relay.inviteExpiresAt) > time,
                  Double(relay.inviteExpiresAt) <= time + 630_000 else { throw invalid }
            guard Data(SHA256.hash(data: publicKey).prefix(12)).orcaBase64URL == relay.endpoint.relayHostId else {
                throw OrcaError.malformed("The Relay invitation does not match the host key.")
            }
        }
        guard offer.directURL != nil || offer.relay != nil else { throw invalid }
        return offer
    }

    public var fingerprint: String? {
        guard let key = Data(base64Encoded: publicKeyB64) else { return nil }
        let digest = Array(SHA256.hash(data: key).prefix(8))
        return stride(from: 0, to: digest.count, by: 2).map { index in
            String(format: "%02X%02X", digest[index], digest[index + 1])
        }.joined(separator: " ")
    }

    public var directURL: URL? { Self.directURL(endpoint) }

    public static func directURL(_ endpoint: String) -> URL? {
        guard !endpoint.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 }),
              var parts = URLComponents(string: endpoint),
              let host = parts.host, !["", "*", "0.0.0.0", "::", "[::]", "::ffff:0:0", "[::ffff:0:0]"].contains(host.lowercased()),
              parts.user == nil, parts.password == nil, parts.fragment == nil, parts.port != 0 else { return nil }
        if parts.scheme == "http" { parts.scheme = "ws" }
        if parts.scheme == "https" { parts.scheme = "wss" }
        guard parts.scheme == "ws" || parts.scheme == "wss" else { return nil }
        return parts.url
    }
}

public extension Data {
    init?(orcaBase64URL raw: String) {
        guard !raw.isEmpty, raw.utf8.allSatisfy({
            (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 95
        }) else { return nil }
        let padding = String(repeating: "=", count: (4 - raw.utf8.count % 4) % 4)
        let base64 = raw.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        guard let data = Data(base64Encoded: base64 + padding), data.orcaBase64URL == raw else { return nil }
        self = data
    }

    var orcaBase64URL: String {
        base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
}
