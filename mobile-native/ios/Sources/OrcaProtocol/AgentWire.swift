import CryptoKit
import Foundation

public struct JournalCursor: Codable, Equatable, Sendable {
    public let epoch: String
    public let sequence: Int

    public init?(_ raw: JSON) {
        guard let epoch = raw["epoch"].string, !epoch.isEmpty,
              let sequence = raw["sequence"].int, sequence >= 0 else { return nil }
        self.epoch = epoch
        self.sequence = sequence
    }

    public var json: JSON { .object(["epoch": .string(epoch), "sequence": .integer(sequence)]) }
}

public enum AgentWire {
    public static func operationID() -> String {
        "\(Int(Date.now.timeIntervalSince1970 * 1000))-\(UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased())"
    }

    public static func mutation(method: String, sessionID: String, fence: Int?, operationID: String,
                                fields: [String: JSON], fingerprintFields: [String: JSON]? = nil) throws -> JSON {
        let input = JSON.object(["method": .string(method), "sessionId": .string(sessionID), "fields": .object(fingerprintFields ?? fields)])
        let digest = SHA256.hash(data: Data(try canonical(input).utf8))
        let envelope: JSON = .object([
            "sessionId": .string(sessionID), "clientOperationId": .string(operationID),
            "expectedRuntimeFence": fence.map(JSON.integer) ?? .null,
            "payloadFingerprint": .string(digest.map { String(format: "%02x", $0) }.joined())
        ])
        var params = fields
        params["envelope"] = envelope
        return .object(params)
    }

    private static func canonical(_ value: JSON) throws -> String {
        switch value {
        case let .object(fields):
            let ordered = fields.keys.sorted { $0.utf16.lexicographicallyPrecedes($1.utf16) }
            return "{" + (try ordered.map { key in
                try canonical(.string(key)) + ":" + canonical(fields[key] ?? .null)
            }).joined(separator: ",") + "}"
        case let .array(items): return "[" + (try items.map(canonical)).joined(separator: ",") + "]"
        default: return String(decoding: try value.data(), as: UTF8.self)
        }
    }

    public static func sendFields(_ text: String, attachments: [ChatAttachment] = []) throws -> [String: JSON] {
        let end = text.lastIndex { !$0.isWhitespace }.map { text.index(after: $0) } ?? text.startIndex
        let references = attachments.filter { !$0.image }.map { fileReference($0.path) }.joined(separator: " ")
        let body = [String(text[..<end]), references].filter { !$0.isEmpty }.joined(separator: "\n")
        var blocks: [JSON] = []
        if !body.isEmpty { blocks.append(.object(["type": .string("text"), "text": .string(body)])) }
        blocks += attachments.filter(\.image).map { .object(["type": .string("image-ref"), "path": .string($0.path)]) }
        guard !blocks.isEmpty, body.utf8.count <= 512 * 1024,
              attachments.count <= 20 else { throw OrcaError.malformed("Enter a message within the attachment and text limits.") }
        return ["body": .object(["kind": .string("message"), "role": .string("user"), "blocks": .array(blocks)])]
    }

    private static func fileReference(_ path: String) -> String {
        if !path.contains(where: { $0.isWhitespace || $0 == "@" }), !path.hasPrefix("\""), !path.hasPrefix("'") {
            return "@" + path
        }
        if !path.contains("\"") { return "@\"\(path)\"" }
        if !path.contains("'") { return "@'\(path)'" }
        return "@\"" + path.replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    public static func result(_ value: JSON) throws -> JSON {
        guard value["ok"].bool == true else {
            throw OrcaError.refused(code: value["refusal"]["code"].string ?? "session_refused",
                                    message: value["refusal"]["message"].string ?? "The agent session refused this operation.")
        }
        return value["value"]
    }
}

public struct JournalRow: Codable, Identifiable, Equatable, Sendable {
    public let id: String
    public let revision: Int
    public let sequence: Int
    public let index: Int
    public let body: JSON

    public init?(_ raw: JSON) {
        guard let id = raw["itemId"].string, let revision = raw["revision"].int, revision > 0,
              let sequence = raw["sequence"].int, sequence >= 0, raw["body"].object != nil else { return nil }
        self.id = id
        self.revision = revision
        self.sequence = sequence
        index = raw["sequenceIndex"].int ?? 0
        body = raw["body"]
    }

    public var isPending: Bool {
        (body["kind"].string == "approval" || body["kind"].string == "question")
            && body["resolution"]["state"].string == "pending"
    }
}

public struct JournalProjection: Codable, Sendable {
    public enum Outcome: Equatable { case applied, ignored, needsSnapshot }
    public private(set) var cursor: JournalCursor?
    public private(set) var fence: Int?
    public private(set) var requestMarker: JSON?
    public private(set) var authoritativeRequests: [JournalRow]?
    public private(set) var latestTurn: JSON?
    public private(set) var earlier: JournalCursor?
    private var rows: [String: JournalRow] = [:]

    public func retained(maxRows: Int, maxBodyBytes: Int) -> Self {
        var result = self
        result.rows = [:]
        result.authoritativeRequests = nil
        result.requestMarker = nil
        var bytes = 0
        for row in items.suffix(maxRows).reversed() {
            guard let encoded = try? row.body.data(), bytes + encoded.count <= maxBodyBytes else { break }
            result.rows[row.id] = row
            bytes += encoded.count
        }
        return result
    }

    public mutating func prependHistory(_ page: JSON, sessionID: String) {
        guard page["sessionId"].string == sessionID, page["epoch"].string == cursor?.epoch,
              let history = page["items"].array else { return }
        for row in history.compactMap(JournalRow.init) where rows[row.id] == nil { rows[row.id] = row }
        earlier = page["hasOlder"].bool == true ? JournalCursor(page["window"]["nextCursor"]) : nil
    }

    public init() {}

    public var items: [JournalRow] {
        rows.values.sorted { ($0.sequence, $0.index, $0.id) < ($1.sequence, $1.index, $1.id) }
    }

    public var pendingRequests: [JournalRow] {
        if requestMarker != nil { return authoritativeRequests ?? [] }
        return items.filter(\.isPending)
    }

    public mutating func apply(_ event: JSON, sessionID: String) -> Outcome {
        guard event["sessionId"].string == sessionID else { return .ignored }
        switch event["type"].string {
        case "snapshot", "reset":
            let page = event["page"]
            guard let next = JournalCursor(page["liveCursor"]) ?? JournalCursor(page["window"]["nextCursor"]),
                  let items = page["items"].array, page["sessionId"].string == sessionID else { return .needsSnapshot }
            if event["type"].string == "snapshot", let cursor, cursor.epoch == next.epoch,
               next.sequence < cursor.sequence { return .ignored }
            cursor = next
            rows.removeAll(keepingCapacity: true)
            fence = event["fence"].int ?? page["fence"].int
            requestMarker = nil
            authoritativeRequests = nil
            merge(items)
            latestTurn = page["latestTurn"]
            earlier = page["hasOlder"].bool == true ? JournalCursor(page["window"]["oldest"]) : nil
            readMarker(event, page)
        case "batch":
            let batch = event["batch"]
            guard let cursor, let next = JournalCursor(batch["cursor"]), cursor.epoch == next.epoch,
                  let items = batch["items"].array else { return .needsSnapshot }
            guard next.sequence >= cursor.sequence else { return .ignored }
            for id in batch["removedItemIds"].array?.compactMap(\.string) ?? [] { rows.removeValue(forKey: id) }
            merge(items)
            self.cursor = next
            fence = event["fence"].int ?? fence
            if let turn = event.object?["latestTurn"] { latestTurn = turn }
            readMarker(event, batch)
        default: return .ignored
        }
        return .applied
    }

    public mutating func applyRequests(_ requests: [JournalRow], marker: JSON) {
        if requestMarker == marker { authoritativeRequests = requests }
    }

    public mutating func reset() { self = JournalProjection() }

    private mutating func merge(_ items: [JSON]) {
        for item in items.compactMap(JournalRow.init) where (rows[item.id]?.revision ?? 0) <= item.revision {
            rows[item.id] = item
        }
    }

    private mutating func readMarker(_ frame: JSON, _ nested: JSON) {
        let marker = frame.object?["currentRequests"] ?? nested.object?["currentRequests"]
        guard let marker else { return }
        if marker == .null {
            requestMarker = nil
            authoritativeRequests = []
        } else {
            let candidate = marker["marker"].object == nil ? marker : marker["marker"]
            if candidate["contract"].string == "agent-session.current-requests.v1", candidate != requestMarker {
                requestMarker = candidate
                authoritativeRequests = nil
            }
        }
    }
}
