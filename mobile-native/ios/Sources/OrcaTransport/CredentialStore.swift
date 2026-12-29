import Foundation
import OrcaProtocol
import Security

public struct SavedHost: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public let name: String
    public let endpoint: String?
    public let publicKey: Data
    public let credential: DeviceCredential
    public let relay: RelayAccess?

    public init(id: String, name: String, endpoint: String?, publicKey: Data,
                credential: DeviceCredential, relay: RelayAccess?) {
        self.id = id
        self.name = name
        self.endpoint = endpoint
        self.publicKey = publicKey
        self.credential = credential
        self.relay = relay
    }
}

public protocol CredentialStore: Sendable {
    func hosts() async throws -> [SavedHost]
    func save(_ host: SavedHost) async throws
    func remove(_ id: String) async throws
}

public actor KeychainCredentialStore: CredentialStore {
    private let service: String

    public init(service: String = "dev.onee.orca-native.hosts") { self.service = service }

    public func hosts() throws -> [SavedHost] {
        var query = baseQuery
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitAll
        var value: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &value)
        if status == errSecItemNotFound { return [] }
        try check(status)
        guard let items = value as? [Data] else { throw OrcaError.malformed("Could not read saved hosts.") }
        return try items.map { try JSONDecoder().decode(SavedHost.self, from: $0) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    public func save(_ host: SavedHost) throws {
        let query = itemQuery(host.id)
        let data = try JSONEncoder().encode(host)
        let update = [kSecValueData as String: data] as CFDictionary
        let status = SecItemUpdate(query as CFDictionary, update)
        if status == errSecItemNotFound {
            var attributes = query
            attributes[kSecValueData as String] = data
            attributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            try check(SecItemAdd(attributes as CFDictionary, nil))
        } else { try check(status) }
    }

    public func remove(_ id: String) throws {
        let status = SecItemDelete(itemQuery(id) as CFDictionary)
        if status != errSecItemNotFound { try check(status) }
    }

    private var baseQuery: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service]
    }

    private func itemQuery(_ id: String) -> [String: Any] {
        var query = baseQuery
        query[kSecAttrAccount as String] = id
        return query
    }

    private func check(_ status: OSStatus) throws {
        if status != errSecSuccess {
            throw OrcaError.refused(code: "keychain", message: "Keychain could not access the host credential (\(status)).")
        }
    }
}
