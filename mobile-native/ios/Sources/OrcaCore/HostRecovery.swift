import Foundation
import OrcaTransport

public struct HostRecoveryState: Sendable {
    public enum Decision: Equatable, Sendable { case unchanged, pause, reconnect }
    private var foreground = false
    private var path: String?
    private var reachable = true

    public init() {}

    public mutating func scene(active: Bool) -> Decision {
        guard foreground != active else { return .unchanged }
        foreground = active
        return active && reachable ? .reconnect : .pause
    }

    public mutating func network(signature: String, reachable: Bool) -> Decision {
        let known = path != nil
        guard signature != path || reachable != self.reachable else { return .unchanged }
        path = signature
        self.reachable = reachable
        guard foreground else { return .unchanged }
        if !reachable { return .pause }
        return known ? .reconnect : .unchanged
    }
}

@MainActor public final class HostConnectionPool {
    private var entries: [String: Entry] = [:]
    private let store: any CredentialStore

    private struct Entry {
        let host: SavedHost
        let link: LogicalRPC
        let push: HostPushRegistration
    }

    public init(store: any CredentialStore) { self.store = store }

    public func link(_ host: SavedHost) -> LogicalRPC { entry(host).link }
    public func push(_ host: SavedHost) -> HostPushRegistration { entry(host).push }

    private func entry(_ host: SavedHost) -> Entry {
        if let current = entries[host.id], current.host.credential == host.credential,
           current.host.publicKey == host.publicKey, current.host.endpoint == host.endpoint {
            return current
        }
        if let old = entries[host.id] { Task { await old.link.disconnect() } }
        let created = Entry(host: host, link: LogicalRPC { [store] in try await Pairing.dial(host, store: store) },
                            push: HostPushRegistration())
        entries[host.id] = created
        return created
    }

    public func disconnect() async {
        let links = entries.values.map(\.link)
        await withTaskGroup(of: Void.self) { group in
            for link in links { group.addTask { await link.disconnect() } }
        }
    }
}
