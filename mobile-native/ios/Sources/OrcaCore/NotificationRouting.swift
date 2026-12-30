import CryptoKit
import Foundation
import OrcaProtocol
import OrcaTransport

public struct NotificationRoute: Equatable, Sendable {
    public enum Host: Equatable, Sendable { case fingerprint(String), pairedID(String), discover }
    public enum Destination: Equatable, Sendable {
        case host
        case bot(String)
        case session(String, bot: String?, approval: String?)
        case item(String, bot: String?)
        case terminal(String)
        case pane(String)
    }

    public let host: Host
    public let destination: Destination
    public let workspace: String?
    public let executionHost: String?

    public init?(url: URL) {
        guard url.absoluteString.utf8.count <= 8192,
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.scheme?.lowercased() == "orca", parts.user == nil, parts.password == nil,
              parts.port == nil, parts.fragment == nil else { return nil }
        let segments = parts.percentEncodedPath.split(separator: "/", omittingEmptySubsequences: false).dropFirst()
        guard segments.count <= 1 else { return nil }
        let id = segments.first.flatMap { $0.removingPercentEncoding }.flatMap { Self.identifier($0, max: 512) }
        let query = Dictionary(grouping: parts.queryItems ?? [], by: \.name)
        guard query.values.allSatisfy({ $0.count == 1 && $0[0].value != nil }) else { return nil }
        func field(_ name: String, limit: Int = 512) -> String? {
            query[name]?.first?.value.flatMap { Self.identifier($0, max: limit) }
        }
        let execution = field("executionHost")
        guard Self.validExecution(execution), query["executionHost"] == nil || execution != nil else { return nil }
        executionHost = execution
        workspace = field("workspace", limit: 4096)
        let owner = field("host")
        guard query["host"] == nil || owner != nil else { return nil }
        host = parts.host == "host" ? .pairedID(id ?? "") : (owner.map(Host.pairedID) ?? .discover)
        guard let id else { return nil }
        switch parts.host {
        case "bot" where id != "access-request":
            if let item = field("botItem"), item.utf8.count <= 10, Int(item).map({ $0 > 0 }) == true {
                destination = .item(item, bot: id)
            } else if let session = field("session") {
                destination = .session(session, bot: id, approval: field("approval") ?? field("item"))
            } else {
                guard query["botItem"] == nil, query["session"] == nil, query["conversation"] == nil else { return nil }
                destination = .bot(id)
            }
        case "session": destination = .session(id, bot: field("bot"), approval: field("approval"))
        case "approval":
            guard let session = field("session") else { return nil }
            destination = .session(session, bot: field("bot"), approval: id)
        case "item": destination = .item(id, bot: field("bot"))
        case "terminal": destination = .terminal(id)
        case "host":
            destination = .host
        default: return nil
        }
    }

    public init?(notification: JSON) {
        let data = notification["orca"].object == nil ? notification : notification["orca"]
        guard data["kind"].string != "dismiss",
              let fingerprint = Self.identifier(data["hostFingerprint"].string, max: 64),
              Data(orcaBase64URL: fingerprint)?.count == 12 else { return nil }
        host = .fingerprint(fingerprint)
        workspace = Self.identifier(data["worktreeId"].string, max: 4096)
        executionHost = Self.identifier(data["executionHost"].string, max: 512)
        guard Self.validExecution(executionHost), data["executionHost"] == .null || executionHost != nil else { return nil }
        let bot = Self.identifier(data["botId"].string, max: 512)
        if let item = Self.identifier(data["botItemId"].string, max: 512) {
            destination = .item(item, bot: bot)
        } else if let session = Self.identifier(data["sessionId"].string, max: 512) {
            destination = .session(session, bot: bot, approval: Self.identifier(data["approvalId"].string, max: 512))
        } else if let pane = Self.identifier(data["paneKey"].string, max: 1024) {
            if pane.hasPrefix("bot-item:"), pane.count > 9 {
                destination = .item(String(pane.dropFirst(9)), bot: bot)
            } else if let session = Self.chatSession(pane) {
                destination = .session(session, bot: bot, approval: data["agentState"].string == "needs-input" ? "@pending" : nil)
            } else {
                guard !pane.hasPrefix("structured-agent-session-") else { return nil }
                destination = .pane(pane)
            }
        } else if let bot {
            destination = .bot(bot)
        } else {
            destination = .host
        }
    }

    public static func fingerprint(_ publicKey: Data) -> String {
        Data(SHA256.hash(data: publicKey).prefix(12)).orcaBase64URL
    }

    public func candidates(_ paired: [SavedHost]) -> [SavedHost] {
        switch host {
        case let .fingerprint(value):
            let matches = paired.filter { Self.fingerprint($0.publicKey) == value }
            return matches.count == 1 ? matches : []
        case let .pairedID(id): return paired.filter { $0.id == id }
        case .discover: return paired
        }
    }

    private static func validExecution(_ value: String?) -> Bool {
        guard let value else { return true }
        return value == "local" || (value.hasPrefix("runtime:") && value.count > 8)
    }

    private static func identifier(_ value: String?, max: Int) -> String? {
        guard let value, !value.isEmpty, value.utf8.count <= max,
              !value.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
              value == value.trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
        return value
    }

    private static func chatSession(_ pane: String) -> String? {
        let prefix = "structured-agent-session-"
        guard pane.hasPrefix(prefix), let separator = pane.lastIndex(of: ":"),
              let session = identifier(String(pane[..<separator].dropFirst(prefix.count)), max: 512) else { return nil }
        let hash = SHA256.hash(data: Data(session.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
        let parts = Array(hash)
        let leaf = String(parts[0..<8]) + "-" + String(parts[8..<12]) + "-4" + String(parts[13..<16])
            + "-a" + String(parts[17..<20]) + "-" + String(parts[20..<32])
        return String(pane[pane.index(after: separator)...]) == leaf ? session : nil
    }
}
