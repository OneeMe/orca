import Foundation
import Observation
import OrcaCore
import OrcaProtocol
import OrcaTransport

@MainActor @Observable final class ConversationModel {
    let service: OrcaService
    let host: SavedHost
    let bot: Bot
    let capabilities: Set<String>
    private let isHome: Bool
    let store: ConversationStore
    var projection = JournalProjection()
    var sessionID: String?
    var connected = false
    var items: [Item] = []
    var draft = ""
    var quote: String?
    var attachments: [ChatAttachment] = []
    var uploading: String?
    var uploadProgress = 0.0
    var writing = false
    var notice: String?
    var pending: PendingMessage?
    var restart: JSON?
    var provider: AgentProvider
    @ObservationIgnored private var watcher = 0
    @ObservationIgnored private var checkpoint: Task<Void, Never>?
    @ObservationIgnored private var upload: Task<Void, Never>?

    init(service: OrcaService, host: SavedHost, bot: Bot, capabilities: Set<String>,
         session: String? = nil, provider: AgentProvider? = nil, store: ConversationStore = .shared) {
        self.service = service
        self.host = host
        self.bot = bot
        self.capabilities = capabilities
        self.store = store
        isHome = session == nil
        sessionID = session
        self.provider = provider ?? AgentProvider(bot.provider ?? "codex")
    }

    var scope: ConversationScope? { sessionID.map { ConversationScope(host: host, session: $0) } }

    var turnRunning: Bool {
        ["open", "active", "running", "working", "requested", "in_progress"].contains(turn["state"].string ?? "")
    }

    var interruptedTurn: String? {
        guard capabilities.contains("agent-session.continue-interrupted.phone.v1"),
              turn["outcome"].string == "interrupted" || turn["state"].string == "interrupted" else { return nil }
        return projection.latestTurn?["itemId"].string ?? projection.items.last { $0.body["kind"] == .string("turn") }?.id
    }

    private var turn: JSON {
        if let node = projection.latestTurn?["turn"], node.object != nil { return node }
        return projection.items.last { $0.body["kind"] == .string("turn") }?.body ?? .null
    }

    func watch() async {
        watcher &+= 1
        let generationID = watcher
        connected = false
        let homeKey = ConversationScope(host: host, session: "bot-home:" + bot.id)
        if isHome, let cached = try? await store.home(homeKey) { await restore(cached) }
        else if let sessionID { await restore(sessionID) }
        var delay = 1
        while !Task.isCancelled && generationID == watcher {
            var generation: UInt64?
            do {
                if isHome {
                    let resolved = try await service.homeChat(bot: bot.id)
                    try Task.checkCancellation()
                    if sessionID != resolved { await restore(resolved) }
                    try? await store.rememberHome(resolved, in: homeKey)
                }
                guard let sessionID else { return }
                let (connection, stream) = try await service.subscribe(session: sessionID, cursor: projection.cursor,
                                                                       capabilities: capabilities)
                generation = connection.generation
                try Task.checkCancellation()
                for try await event in stream {
                    try Task.checkCancellation()
                    guard generationID == watcher else { return }
                    if event["type"] == .string("end") { break }
                    switch projection.apply(event, sessionID: sessionID) {
                    case .applied:
                        scheduleCheckpoint()
                        if !connected {
                            connected = true
                            delay = 1
                            notice = nil
                            await reconcile()
                            await refreshItems()
                            if capabilities.contains("agent-session.restart-resume.phone.v1") {
                                restart = try? await service.restartOffer(session: sessionID)
                            }
                        }
                    case .needsSnapshot:
                        projection.reset()
                        throw OrcaError.disconnected
                    case .ignored: break
                    }
                }
            } catch is CancellationError { break }
            catch { if !Task.isCancelled { notice = error.localizedDescription } }
            guard !Task.isCancelled else { break }
            connected = false
            if let generation { await service.rpc.invalidate(generation) }
            do { try await Task.sleep(for: .seconds(delay)) } catch { break }
            delay = min(15, delay * 2)
        }
        if generationID == watcher { connected = false }
    }

    func suspend() async {
        watcher &+= 1
        connected = false
        checkpoint?.cancel()
        checkpoint = nil
        if let scope, projection.cursor != nil { try? await store.save(projection, in: scope) }
    }

    private func restore(_ session: String) async {
        let scope = ConversationScope(host: host, session: session)
        checkpoint?.cancel()
        checkpoint = nil
        sessionID = session
        projection = (try? await store.transcript(scope)) ?? JournalProjection()
        pending = try? await store.pending(scope)
    }

    private func scheduleCheckpoint() {
        guard checkpoint == nil else { return }
        checkpoint = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(850)) } catch { return }
            guard let self else { return }
            checkpoint = nil
            if let scope { try? await store.save(projection, in: scope) }
        }
    }

    func loadEarlier() async {
        guard let sessionID, let cursor = projection.earlier else { return }
        do {
            let response = try await service.history(session: sessionID, direction: "before", cursor: cursor)
            guard response["ok"].bool == true else { return }
            projection.prependHistory(response["page"], sessionID: sessionID)
        } catch { notice = error.localizedDescription }
    }

    func refreshItems() async {
        guard !bot.id.isEmpty else { return }
        do { items = try await service.items(bot: bot.id) }
        catch { if !Task.isCancelled { notice = error.localizedDescription } }
    }

    func refreshRequests() async {
        guard connected, let marker = projection.requestMarker, let sessionID else { return }
        do {
            let rows = try await service.currentRequests(session: sessionID, marker: marker)
            if !Task.isCancelled { projection.applyRequests(rows, marker: marker) }
        } catch {
            if !Task.isCancelled, projection.requestMarker == marker { notice = error.localizedDescription }
        }
    }

    func send() async {
        guard let scope, !writing, uploading == nil, connected, pending == nil else { return }
        let text: String
        if let quote {
            let citation = quote.components(separatedBy: .newlines).map { "> " + $0 }.joined(separator: "\n")
            text = citation + "\n\n" + draft
        } else {
            text = draft
        }
        let attempt = PendingMessage(text: text, attachments: attachments)
        writing = true
        defer { writing = false }
        do {
            _ = try AgentWire.sendFields(attempt.text, attachments: attempt.attachments)
            try await store.reserve(attempt, in: scope)
            draft = text
            quote = nil
            pending = attempt
            try await service.send(session: scope.session, fence: projection.fence, text: attempt.text,
                                   operationID: attempt.id, attachments: attempt.attachments)
            try await settle(attempt, in: scope, delivered: true)
            notice = nil
        } catch let OrcaError.refused(code, message) {
            if pending?.id == attempt.id, !code.contains("unknown"), !code.contains("operation_conflict") {
                do { try await settle(attempt, in: scope, delivered: false) }
                catch { notice = error.localizedDescription; return }
            }
            notice = message
        } catch { notice = error.localizedDescription }
    }

    func reconcile() async {
        guard let scope, let pending, !writing, capabilities.contains("agent-session.send-recorded.v1") else { return }
        writing = true
        defer { writing = false }
        do {
            switch try await service.sendReceipt(session: scope.session, operationID: pending.id,
                                                 closeIfAbsent: capabilities.contains("agent-session.close-lost-send.v1")) {
            case .recorded:
                try await settle(pending, in: scope, delivered: true)
                notice = "The host recorded the previous send."
            case .neverAdmitted:
                try await settle(pending, in: scope, delivered: false)
                notice = "The previous send did not reach the agent. Your draft is ready."
            case .unknown:
                notice = "The host has not confirmed the previous send."
            }
        } catch { notice = error.localizedDescription }
    }

    private func settle(_ attempt: PendingMessage, in scope: ConversationScope, delivered: Bool) async throws {
        try await store.settle(id: attempt.id, in: scope)
        guard self.scope == scope, pending?.id == attempt.id else { return }
        if delivered {
            if draft == attempt.text { draft = "" }
            let sent = Set(attempt.attachments.map(\.id))
            attachments.removeAll { sent.contains($0.id) }
        } else {
            draft = attempt.text
            attachments = attempt.attachments
        }
        pending = nil
    }

    func respond(_ row: JournalRow, option: String? = nil, answers: [String: DecisionAnswer] = [:]) async {
        guard let sessionID, projection.pendingRequests.contains(row) else { return }
        await action {
            if let option { try await service.respond(session: sessionID, fence: projection.fence, row: row, option: option) }
            else { try await service.answerQuestion(session: sessionID, fence: projection.fence, row: row, answers: answers) }
        }
    }

    func stop() async {
        guard let sessionID, turnRunning else { return }
        await action { try await service.cancel(session: sessionID, fence: projection.fence, turnID: turn["turnId"].string) }
    }

    func continueRun() async {
        guard let sessionID else { return }
        await action {
            if restart != nil {
                let outcome = try await service.resume(session: sessionID)
                if outcome == "continued" { restart = nil }
                if outcome != "continued" { notice = "Resume: \(outcome ?? "unconfirmed")" }
            } else if let interruptedTurn { try await service.continueInterrupted(session: sessionID, turnItemID: interruptedTurn) }
        }
    }

    private func action(_ work: () async throws -> Void) async {
        guard connected, !writing else { return }
        writing = true
        defer { writing = false }
        notice = nil
        do { try await work() } catch { notice = error.localizedDescription }
    }

    func attach(name: String, bytes: Data, image: Bool) {
        guard let sessionID, connected, upload == nil, pending == nil, attachments.count < 20,
              attachments.reduce(bytes.count, { $0 + $1.byteLength }) <= 64 * 1024 * 1024 else {
            notice = "Wait for the current upload or remove an attachment."
            return
        }
        uploading = name
        uploadProgress = 0
        let pasteID = UUID()
        let client = AttachmentClient(rpc: service.rpc)
        upload = Task { [weak self] in
            guard let self else { return }
            defer { uploading = nil; upload = nil }
            do {
                let attachment = try await client.upload(session: sessionID, name: name, bytes: bytes, image: image,
                                                         pasteID: pasteID) { [weak self] done, total in
                    await self?.noteProgress(done, total: total)
                }
                guard !Task.isCancelled else { return }
                attachments.append(attachment)
            } catch {
                if !Task.isCancelled { notice = error.localizedDescription }
            }
        }
    }

    func cancelUpload() { upload?.cancel() }

    private func noteProgress(_ completed: Int, total: Int) {
        uploadProgress = total == 0 ? 1 : Double(completed) / Double(total)
    }
}
