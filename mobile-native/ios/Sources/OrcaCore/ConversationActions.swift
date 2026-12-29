import Foundation
import OrcaProtocol
import OrcaTransport

public struct BotConversation: Identifiable, Sendable {
    public let id: String
    public let title: String
    public let isHome: Bool

    init?(_ raw: JSON) {
        guard let id = raw["id"].string else { return nil }
        self.id = id
        isHome = raw["home"].bool == true
        title = raw["title"].string ?? (isHome ? "Home Chat" : "Conversation")
    }
}

public extension OrcaService {
    func conversations(bot: String) async throws -> [BotConversation] {
        let reply = try await rpc.call("bots.chats", .object(["botId": .string(bot), "excludeWorkers": .bool(true)]))
        return (reply["chats"].array ?? []).compactMap(BotConversation.init)
    }

    func availableProviders(default provider: String?) async -> [AgentProvider] {
        let allowed: Set<String> = [
            "claude", "codex", "antigravity", "grok", "opencode", "omp", "pi", "cursor", "hermes", "copilot",
            "opencode2", "kimi", "kiro", "aug", "goose", "kilo", "mimo-code", "minimax-code", "gemini",
            "droid", "qwen-code", "cline", "devin", "codebuddy", "muse", "dsh", "qoder-cn", "zcode"
        ]
        let detected = try? await rpc.call("preflight.detectAgents")
        let ids = detected?.array?.compactMap { $0.string ?? $0["id"].string } ?? []
        return Set(ids + [provider].compactMap { $0 }).intersection(allowed).sorted().map(AgentProvider.init)
    }

    func newConversation(bot: String, provider: AgentProvider) async throws -> String {
        let reply = try await rpc.call("bots.session.start", .object([
            "botId": .string(bot), "agent": .string(provider.id)
        ]), mutating: true)
        guard let session = reply["sessionId"].string else { throw OrcaError.malformed("The host did not start a conversation.") }
        return session
    }

    func cancel(session: String, fence: Int?, turnID: String?) async throws {
        var fields: [String: JSON] = [:]
        if let turnID { fields["turnId"] = .string(turnID) }
        _ = try await mutation("agentSession.cancel", session: session, fence: fence, fields: fields)
    }

    func restartOffer(session: String) async throws -> JSON? {
        let reply = try await rpc.call("agentSession.restartResumable", .object(["sessionIds": .array([.string(session)])]))
        return (reply["sessions"].array ?? []).first { $0["sessionId"].string == session && $0["surface"].string != "terminal" }
    }

    func resume(session: String) async throws -> String? {
        let reply = try await rpc.call("agentSession.restartContinue", .object(["sessionIds": .array([.string(session)])]),
                                       mutating: true)
        return reply["results"].array?.first { $0["sessionId"].string == session }?["outcome"].string
    }

    func continueInterrupted(session: String, turnItemID: String) async throws {
        let reply = try await rpc.call("agentSession.continueInterrupted", .object([
            "sessionId": .string(session), "turnItemId": .string(turnItemID)
        ]), mutating: true)
        if reply["ok"].bool == false || reply["outcome"].string == "refused" {
            throw OrcaError.refused(code: "continue_refused", message: "The host could not continue that turn.")
        }
    }

    func answerQuestion(session: String, fence: Int?, row: JournalRow, answers: [String: DecisionAnswer]) async throws {
        guard row.isPending, row.body["kind"].string == "question" else {
            throw OrcaError.malformed("This question is no longer pending.")
        }
        let fields = try DecisionAnswer.agentWire(questions: DecisionQuestion.agentQuestions(row.body), answers: answers)
        _ = try await mutation("agentSession.respondToQuestion", fingerprintMethod: "agentSession.respondTo:question",
                               session: session, fence: fence, fields: [
                                "itemId": .string(row.id), "expectedRevision": .integer(row.revision), "answers": .array(fields)
                               ])
    }

    func terminalHistory(provider: AgentProvider, session: String, before: Int? = nil) async throws -> JSON {
        var params = terminalParams(provider: provider, session: session)
        if let before { params["beforeOffset"] = .integer(before) }
        return try await rpc.call("nativeChat.readSession", .object(params))
    }

    func terminalSubscribe(provider: AgentProvider, session: String)
        async throws -> (LogicalRPC.Connection, AsyncThrowingStream<JSON, Error>) {
        var params = terminalParams(provider: provider, session: session)
        params["subscriptionId"] = .string(UUID().uuidString.lowercased())
        return try await rpc.subscribe("nativeChat.subscribe", .object(params))
    }

    private func terminalParams(provider: AgentProvider, session: String) -> [String: JSON] {
        ["agent": .string(provider.id), "sessionId": .string(session), "limit": .integer(120)]
    }

    func itemDetail(_ id: String) async throws -> Item {
        let reply = try await rpc.call("bots.items.owner.show", .object(["item": .string(id), "newest": .bool(true)]))
        guard var item = reply["item"].object else { throw OrcaError.malformed("The Item is no longer available.") }
        let events = reply["events"].array ?? []
        let askID = item["waitingAsk"]?.string ?? item["question"]?["eventId"].string
        if let askID, let event = events.first(where: { $0["id"].string == askID }),
           let questions = event["data"]["ask"]["questions"].array {
            let data = event["data"]
            var question = item["question"]?.object ?? [:]
            question["eventId"] = .string(askID)
            question["text"] = data["text"]
            question["images"] = data["images"]
            question["decisions"] = .array(questions.compactMap { row in
                guard let prompt = row["prompt"].string else { return nil }
                return .object(["question": .string(prompt), "replies": row["options"], "multi": row["multi"]])
            })
            item["question"] = .object(question)
        }
        if let askID {
            let replies = events.filter { $0["data"]["answers"].string == askID }
            let covered = Set(replies.flatMap { reply -> [Int] in
                let recorded = (reply["data"]["decisions"].array ?? []).enumerated().compactMap {
                    $0.element.object != nil ? $0.offset : nil
                }
                return recorded + (reply["data"]["skipped"].array ?? []).compactMap(\.int)
            })
            let count = item["question"]?["decisions"].array?.count ?? 0
            if !covered.isEmpty {
                item["openDecisionIDs"] = .array((0..<count).filter { !covered.contains($0) }.map { .string(String($0)) })
            } else if item["question"]?["partiallyAnswered"].bool == true {
                // Without answer evidence, let the owner see the ask without resubmitting a possibly settled line.
                item["openDecisionIDs"] = .array([])
            }
        }
        let attached = events.flatMap { $0["data"]["images"].array ?? [] }
        if !attached.isEmpty { item["eventImages"] = .array(attached) }
        guard let detail = Item(.object(item)) else { throw OrcaError.malformed("Invalid Item detail.") }
        return detail
    }

    func answerItem(_ original: Item, answers: [String: DecisionAnswer], requestID: String,
                    capabilities: Set<String>) async throws {
        let fresh = try await itemDetail(original.id)
        guard fresh.status == "needs_you", fresh.question["eventId"] == original.question["eventId"],
              fresh.decisions == original.decisions, let ask = fresh.question["eventId"].string,
              capabilities.contains("bots.item-comment-question-id.v1") else {
            throw OrcaError.refused(code: "item_changed", message: "The Item changed. Reopen it before replying.")
        }
        let answer = try DecisionAnswer.itemWire(questions: fresh.allDecisions, answers: answers, openIDs: fresh.openDecisionIDs)
        var fields: [String: JSON] = ["item": .string(original.id), "text": .string(answer.text),
                                      "questionId": .string(ask)]
        if !answer.skipped.isEmpty, capabilities.contains("bots.item-comment-skipped.v1") {
            fields["skipped"] = .array(answer.skipped.map(JSON.integer))
        }
        if capabilities.contains("bots.item-comment-request-id.v1") { fields["requestId"] = .string(requestID) }
        let result = try await rpc.call("bots.items.owner.comment", .object(fields), mutating: true)
        guard result["eventId"].string != nil else {
            throw OrcaError.refused(code: "item_changed", message: "The host did not record the decision.")
        }
    }
}
