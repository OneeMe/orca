import Foundation
import OrcaProtocol

public enum SidebarFilter: String, CaseIterable {
    case all, decisions, unread
}

public struct SidebarPreferences: Codable, Equatable {
    public var host: String?
    public var selected: [String: String] = [:]
    private var pinned: [String: Set<String>] = [:]

    public init() {}

    public func pins(on host: String) -> Set<String> { pinned[host] ?? [] }

    public mutating func togglePin(_ bot: String, on host: String) {
        if pinned[host, default: []].remove(bot) == nil {
            pinned[host, default: []].insert(bot)
        }
    }
}

public struct BotSidebarActivity: Equatable, Sendable {
    public var decisions: [String: Int]
    public var unread: [String: Int]

    public init(decisions: [String: Int] = [:], unread: [String: Int] = [:]) {
        self.decisions = decisions
        self.unread = unread
    }

    public func matching(_ bots: [Bot], query: String, filter: SidebarFilter) -> [Bot] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return bots.filter { bot in
            guard term.isEmpty || bot.name.localizedStandardContains(term)
                    || bot.provider?.localizedStandardContains(term) == true else { return false }
            switch filter {
            case .all: return true
            case .decisions: return decisions[bot.id, default: 0] > 0
            case .unread: return unread[bot.id, default: 0] > 0
            }
        }
    }
}

extension OrcaService {
    public func sidebarActivity() async -> BotSidebarActivity {
        (try? await sidebarActivityChecked()) ?? BotSidebarActivity()
    }

    public func sidebarActivityChecked() async throws -> BotSidebarActivity {
        async let listing = rpc.call("bots.list")
        async let unseen = try? rpc.call("bots.upNext.unseen")
        let (bots, next) = try await (listing, unseen)
        return BotSidebarActivity(decisions: counts(bots["needsYou"]), unread: counts(next?["unseen"]))
    }

    private func counts(_ value: JSON?) -> [String: Int] {
        value?.object?.compactMapValues { entry in
            guard let count = entry.int, count > 0 else { return nil }
            return count
        } ?? [:]
    }
}

public struct SidebarLayout: Equatable {
    private var drawerOpen = false
    private var splitOpen = true

    public init() {}

    public static func isWide(_ width: CGFloat, regular: Bool = false) -> Bool {
        width >= 690 || (regular && width >= 560)
    }

    public static func width(_ available: CGFloat, wide: Bool) -> CGFloat {
        wide ? min(324, available * 0.46) : available * 0.74
    }

    public func isOpen(wide: Bool) -> Bool { wide ? splitOpen : drawerOpen }

    public mutating func toggle(wide: Bool) {
        if wide { splitOpen.toggle() }
        else { drawerOpen.toggle() }
    }
}
