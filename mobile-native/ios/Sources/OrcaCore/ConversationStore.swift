import CryptoKit
import Foundation
import OrcaProtocol
import OrcaTransport

public struct ConversationScope: Hashable, Sendable {
    public let device: String
    public let host: String
    public let session: String

    public init(device: String, host: String, session: String) {
        self.device = device
        self.host = host
        self.session = session
    }

    public init(host: SavedHost, session: String) {
        let identity: String
        switch host.credential {
        case let .key(deviceID, _): identity = "key:" + deviceID
        case let .token(token): identity = "token:" + Self.digest(token)
        }
        self.init(device: identity, host: host.id, session: session)
    }

    var directory: String { [device, host, session].map(Self.digest).joined(separator: "/") }

    private static func digest(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

public struct PendingMessage: Codable, Equatable, Sendable {
    public let id: String
    public let text: String
    public let attachments: [ChatAttachment]

    public init(id: String = AgentWire.operationID(), text: String, attachments: [ChatAttachment] = []) {
        self.id = id
        self.text = text
        self.attachments = attachments
    }
}

public actor ConversationStore {
    public static let shared = ConversationStore(root: defaultRoot)
    private static let defaultRoot = URL.applicationSupportDirectory.appending(path: "OrcaNative/Sessions")
    private let root: URL
    private static let transcriptLimit = 8 * 1024 * 1024

    public init(root: URL) { self.root = root }

    public func transcript(_ scope: ConversationScope) throws -> JournalProjection? {
        guard let data = try read(scope, "journal.json", limit: Self.transcriptLimit) else { return nil }
        return try JSONDecoder().decode(JournalProjection.self, from: data)
    }

    public func save(_ projection: JournalProjection, in scope: ConversationScope) throws {
        let trimmed = projection.retained(maxRows: 400, maxBodyBytes: Self.transcriptLimit / 2)
        if let current = try? transcript(scope), let old = current.cursor, let new = projection.cursor,
           old.epoch == new.epoch, old.sequence > new.sequence { return }
        let data = try JSONEncoder().encode(trimmed)
        guard data.count <= Self.transcriptLimit else { return }
        try write(data, scope, "journal.json")
    }

    public func pending(_ scope: ConversationScope) throws -> PendingMessage? {
        guard let raw = try read(scope, "pending.json", limit: 2 * 1024 * 1024) else { return nil }
        return try JSONDecoder().decode(PendingMessage.self, from: raw)
    }

    public func reserve(_ message: PendingMessage, in scope: ConversationScope) throws {
        if let existing = try pending(scope) {
            guard existing == message else { throw OrcaError.deliveryUnknown }
            return
        }
        let data = try JSONEncoder().encode(message)
        guard data.count <= 2 * 1024 * 1024 else { throw OrcaError.malformed("The draft is too large.") }
        try write(data, scope, "pending.json")
    }

    public func settle(id: String, in scope: ConversationScope) throws {
        guard try pending(scope)?.id == id else { return }
        try FileManager.default.removeItem(at: location(scope, "pending.json"))
    }

    public func home(_ scope: ConversationScope) throws -> String? {
        guard let data = try read(scope, "home.json", limit: 4096) else { return nil }
        return try JSONDecoder().decode(String.self, from: data)
    }

    public func rememberHome(_ session: String, in scope: ConversationScope) throws {
        try write(JSONEncoder().encode(session), scope, "home.json")
    }

    private func location(_ scope: ConversationScope, _ name: String) -> URL {
        root.appending(path: scope.directory).appending(path: name)
    }

    private func read(_ scope: ConversationScope, _ name: String, limit: Int) throws -> Data? {
        let url = location(scope, name)
        do {
            let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            guard size <= limit else { throw OrcaError.malformed("Local chat data exceeded its storage limit.") }
            return try Data(contentsOf: url)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return nil
        }
    }

    private func write(_ data: Data, _ scope: ConversationScope, _ name: String) throws {
        let url = location(scope, name)
        var folder = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try folder.setResourceValues(excludedFromBackup)
        #if os(iOS)
        try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try data.write(to: url, options: .atomic)
        #endif
    }

    private var excludedFromBackup: URLResourceValues {
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        return values
    }
}
