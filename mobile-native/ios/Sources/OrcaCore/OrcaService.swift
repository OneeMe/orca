import Foundation
import OrcaProtocol
import OrcaTransport

public struct Bot: Identifiable, Sendable {
    public let id: String
    public let name: String
    public let provider: String?

    static let sessionDisplay = Bot(id: "", name: "会话", provider: nil)

    private init(id: String, name: String, provider: String?) {
        self.id = id
        self.name = name
        self.provider = provider
    }

    init?(_ raw: JSON) {
        guard let id = raw["id"].string, let name = raw["name"].string else { return nil }
        self.id = id
        self.name = name
        provider = raw["agent"].string
    }
}

public struct Item: Identifiable, Sendable {
    public let id: String
    public let title: String
    public let status: String
    public let question: JSON
    public let images: [ChatAttachment]
    public let openDecisionIDs: Set<String>?
    public var allDecisions: [DecisionQuestion] { DecisionQuestion.itemQuestions(question) }
    public var decisions: [DecisionQuestion] {
        guard let openDecisionIDs else { return allDecisions }
        return allDecisions.filter { openDecisionIDs.contains($0.id) }
    }

    init?(_ raw: JSON) {
        guard let id = raw["uid"].string, let title = raw["title"].string,
              let status = raw["status"].string else { return nil }
        self.id = id
        self.title = title
        self.status = status
        self.question = raw["question"]
        openDecisionIDs = raw["openDecisionIDs"].array.map { Set($0.compactMap(\.string)) }
        var paths: Set<String> = []
        let attachmentRows = (raw["question"]["images"].array ?? []) + (raw["eventImages"].array ?? [])
        images = attachmentRows.compactMap {
            guard let path = $0["path"].string, paths.insert(path).inserted,
                  let name = $0["name"].string, let bytes = $0["bytes"].int else { return nil }
            return ChatAttachment(path: path, name: name, byteLength: bytes, image: true)
        }
    }

    public var quickReplyLabels: [String] {
        guard status == "needs_you", question["partiallyAnswered"].bool != true,
              let decisions = question["decisions"].array, decisions.count == 1,
              let decision = decisions.first, decision["multi"].bool != true
        else { return [] }
        return decision["replies"].array?.compactMap { $0["label"].string } ?? []
    }

    public func answerParams(index: Int, capabilities: Set<String>) throws -> JSON {
        guard capabilities.contains("bots.item-comment-question-id.v1"),
              let askID = question["eventId"].string, quickReplyLabels.indices.contains(index) else {
            throw OrcaError.incompatible("This decision has changed or needs the full Items editor.")
        }
        var fields: [String: JSON] = ["item": .string(id), "text": .string(quickReplyLabels[index]),
                                      "questionId": .string(askID)]
        if capabilities.contains("bots.item-comment-request-id.v1") {
            fields["requestId"] = .string("needs-you:\(askID):\(index)")
        }
        return .object(fields)
    }
}

public struct OrcaService: Sendable {
    public let rpc: LogicalRPC

    public init(rpc: LogicalRPC) { self.rpc = rpc }

    public func status() async throws -> HostStatus { try await HostStatus(rpc.call("status.get")) }

    public func bots() async throws -> [Bot] {
        let reply = try await rpc.call("bots.roster")
        guard let bots = reply["bots"].array else { throw OrcaError.malformed("Invalid Bot roster.") }
        return bots.compactMap(Bot.init)
    }

    public func homeChat(bot: String) async throws -> String {
        let reply = try await rpc.call("bots.chat.open", .object(["botId": .string(bot)]), mutating: true)
        guard let id = reply["sessionId"].string else { throw OrcaError.malformed("The Bot chat did not open.") }
        return id
    }

    public func create(session: String, worktree: String, agent: String) async throws -> JSON {
        try await mutation("agentSession.create", session: session, fence: nil,
                           fields: ["worktree": .string(worktree), "agent": .string(agent)])
    }

    public func ensure(session: String, fence: Int?, location: JSON, provider: String, agent: String,
                       accountHome: JSON, providerHandle: JSON) async throws -> JSON {
        let fields: [String: JSON] = [
            "location": location, "provider": .string(provider), "agent": .string(agent),
            "accountHome": accountHome, "runtimeKind": .string("native"), "providerHandle": providerHandle
        ]
        let digest = fields.merging(["expectedRuntimeFence": fence.map(JSON.integer) ?? .null]) { current, _ in current }
        return try await mutation("agentSession.ensure", fingerprintMethod: "agentSession.attach",
                                  session: session, fence: fence, fields: fields, fingerprintFields: digest)
    }

    public func send(session: String, fence: Int?, text: String, operationID: String, attachments: [ChatAttachment] = []) async throws {
        _ = try await mutation("agentSession.send", session: session, fence: fence, operationID: operationID,
                               fields: AgentWire.sendFields(text, attachments: attachments))
    }

    public enum SendReceipt: Sendable { case recorded, neverAdmitted, unknown }

    public func sendReceipt(session: String, operationID: String, closeIfAbsent: Bool) async throws -> SendReceipt {
        var params: [String: JSON] = ["sessionId": .string(session), "clientMessageId": .string(operationID)]
        if closeIfAbsent { params["closeIfAbsent"] = .bool(true) }
        let reply = try await rpc.call("agentSession.sendRecorded", .object(params), mutating: closeIfAbsent)
        guard let recorded = reply["recorded"].bool else { throw OrcaError.malformed("Invalid message receipt.") }
        if recorded { return .recorded }
        if reply["neverAdmitted"].bool == true { return .neverAdmitted }
        return .unknown
    }

    public func history(session: String, direction: String = "tail", cursor: JournalCursor? = nil) async throws -> JSON {
        var params: [String: JSON] = ["sessionId": .string(session), "direction": .string(direction)]
        if let cursor { params["cursor"] = cursor.json }
        return try await rpc.call("agentSession.history", .object(params))
    }

    public func subscribe(session: String, cursor: JournalCursor?, capabilities: Set<String>)
        async throws -> (LogicalRPC.Connection, AsyncThrowingStream<JSON, Error>) {
        var params: [String: JSON] = ["sessionId": .string(session)]
        if let cursor { params["cursor"] = cursor.json }
        if capabilities.contains("agent-session.live-text-viewer.v1") {
            params["capabilities"] = .object(["liveTextViewer": .object([
                "id": .string(UUID().uuidString.lowercased()), "shown": .bool(true), "seq": .integer(0)
            ])])
        }
        return try await rpc.subscribe("agentSession.subscribe", .object(params))
    }

    public func currentRequests(session: String, marker: JSON) async throws -> [JournalRow] {
        guard let version = marker["version"].string, UUID(uuidString: version) != nil,
              marker["sessionId"].string == session else {
            throw OrcaError.malformed("Invalid current requests marker.")
        }
        var joined = ""
        var count = 0
        var cursor = 0
        while !Task.isCancelled {
            let piece = try await rpc.call("agentSession.currentRequests", .object([
                "sessionId": .string(session), "version": .string(version), "cursor": .integer(cursor)
            ]))
            guard piece["marker"] == marker, piece["restart"].bool != true else {
                throw OrcaError.refused(code: "request_changed", message: "The host published newer questions.")
            }
            guard let text = piece["json"].string else { throw OrcaError.malformed("Invalid current requests page.") }
            count += text.utf8.count
            guard count <= 4 * 1024 * 1024 else { throw OrcaError.malformed("Current requests exceeded the read budget.") }
            joined += text
            if piece["nextCursor"] == .null {
                guard let raw = try JSON.parse(Data(joined.utf8)).array else {
                    throw OrcaError.malformed("Invalid current requests.")
                }
                let rows = raw.compactMap(JournalRow.init)
                guard rows.count == raw.count, rows.allSatisfy(\.isPending) else {
                    throw OrcaError.malformed("Invalid pending requests.")
                }
                return rows
            }
            guard let next = piece["nextCursor"].int, next > cursor else {
                throw OrcaError.malformed("Invalid current requests cursor.")
            }
            cursor = next
        }
        throw CancellationError()
    }

    public func respond(session: String, fence: Int?, row: JournalRow, option: String) async throws {
        guard row.isPending else { throw OrcaError.malformed("This request is no longer pending.") }
        let approval = row.body["kind"] == .string("approval")
        _ = try await mutation(approval ? "agentSession.respondToApproval" : "agentSession.respondToQuestion",
                               fingerprintMethod: approval ? "agentSession.respondTo:approval" : "agentSession.respondTo:question",
                               session: session, fence: fence, fields: [
                                "itemId": .string(row.id), "expectedRevision": .integer(row.revision),
                                "optionId": .string(option)
                               ])
    }

    public func items(bot: String) async throws -> [Item] {
        let reply = try await rpc.call("bots.items.owner.list", .object(["botId": .string(bot), "needsYouOnly": .bool(true)]))
        guard let items = reply["items"].array else { throw OrcaError.malformed("Invalid Bot Items list.") }
        return items.compactMap(Item.init).filter { $0.status == "needs_you" }
    }

    public func item(_ id: String) async throws -> Item {
        let reply = try await rpc.call("bots.items.owner.show", .object(["item": .string(id), "newest": .bool(true)]))
        guard let item = Item(reply["item"]) else { throw OrcaError.malformed("The Item is no longer available.") }
        return item
    }

    public func answer(_ original: Item, index: Int, capabilities: Set<String>) async throws {
        let fresh = try await item(original.id)
        guard fresh.question["eventId"] == original.question["eventId"],
              fresh.quickReplyLabels == original.quickReplyLabels else {
            throw OrcaError.refused(code: "item_changed", message: "The Item changed. Read the current question before replying.")
        }
        let reply = try await rpc.call("bots.items.owner.comment", fresh.answerParams(index: index, capabilities: capabilities),
                                       mutating: true)
        guard reply["eventId"].string != nil else {
            throw OrcaError.refused(code: "item_changed", message: "The host did not record the decision.")
        }
    }

    public func setItemStatus(_ id: String, status: String) async throws {
        _ = try await rpc.call("bots.items.owner.status",
                               .object(["items": .array([.string(id)]), "status": .string(status)]), mutating: true)
    }

    func mutation(_ method: String, fingerprintMethod: String? = nil, session: String, fence: Int?,
                          operationID: String = AgentWire.operationID(), fields: [String: JSON],
                          fingerprintFields: [String: JSON]? = nil) async throws -> JSON {
        let params = try AgentWire.mutation(method: fingerprintMethod ?? method, sessionID: session, fence: fence,
                                            operationID: operationID, fields: fields, fingerprintFields: fingerprintFields)
        return try await AgentWire.result(rpc.call(method, params, mutating: true))
    }
}
