import Foundation
import SwiftUI
import OrcaCore
import OrcaProtocol
import OrcaTransport

struct BotChatView: View {
    let service: OrcaService
    let bot: Bot
    let capabilities: Set<String>
    @Environment(\.scenePhase) private var phase
    @State private var projection = JournalProjection()
    @State private var sessionID: String?
    @State private var connected = false
    @State private var activeGeneration: UInt64?
    @State private var items: [Item] = []
    @State private var draft = ""
    @State private var writing = false
    @State private var notice: String?
    @State private var recovery: PendingSend?

    var body: some View {
        List {
            if let notice { Text(notice).font(.callout).foregroundStyle(.secondary) }
            if !connected {
                Section { Label("Reconnecting…", systemImage: "arrow.clockwise").foregroundStyle(.secondary) }
            }
            if !items.isEmpty {
                Section("Needs you") {
                    ForEach(items) { item in
                        VStack(alignment: .leading, spacing: 8) {
                            Text(item.title).font(.headline)
                            if let question = item.question["gist"].string ?? item.question["text"].string {
                                Text(question).font(.callout)
                            }
                            ForEach(Array(item.quickReplyLabels.enumerated()), id: \.offset) { index, label in
                                Button(label) { Task { await decide(item, index: index) } }
                                    .buttonStyle(.bordered)
                                    .disabled(!connected || writing ||
                                              !capabilities.contains("bots.item-comment-question-id.v1"))
                            }
                        }
                    }
                }
            }
            if !projection.pendingRequests.isEmpty {
                Section("Agent requests") {
                    ForEach(projection.pendingRequests) { row in requestCard(row) }
                }
            }
            Section("Conversation") {
                ForEach(projection.items) { row in
                    if let text = render(row), !text.isEmpty {
                        VStack(alignment: .leading, spacing: 5) {
                            if let role = row.body["role"].string {
                                Text(role == "user" ? "You" : bot.name).font(.caption).foregroundStyle(.secondary)
                            }
                            Text(text).textSelection(.enabled)
                        }
                    }
                }
            }
        }
        .safeAreaInset(edge: .bottom) {
            VStack(alignment: .leading, spacing: 6) {
                if recovery != nil {
                    Button("Check message delivery") { Task { await reconcileSend() } }
                        .disabled(!connected || writing)
                }
                HStack(alignment: .bottom) {
                    TextField("Message \(bot.name)", text: $draft, axis: .vertical).lineLimit(1...5)
                    Button("Send", systemImage: "arrow.up.circle.fill") { Task { await send() } }
                        .labelStyle(.iconOnly)
                        .font(.title2)
                        .disabled(!connected || writing || recovery != nil ||
                                  draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .padding()
            .background(.bar)
        }
        .navigationTitle(bot.name)
        .task(id: phase) {
            if phase == .active {
                if let activeGeneration { await service.rpc.invalidate(activeGeneration) }
                await watch()
            } else {
                connected = false
            }
        }
        .task(id: projection.requestMarker?["version"].string) { await refreshRequests() }
        .refreshable { await refreshItems() }
    }

    private func requestCard(_ row: JournalRow) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(row.body["title"].string ?? row.body["question"].string ?? "Agent request").font(.headline)
            if let detail = row.body["detail"].string, !detail.isEmpty { Text(detail).font(.callout) }
            if let questions = row.body["questions"].array, !questions.isEmpty {
                if questions.count == 1, let question = questions.first,
                   question["multiSelect"].bool != true, let questionID = question["id"].string {
                    Text(question["question"].string ?? "")
                    choices(question["options"].array ?? []) { option in
                        await respond(row, option: option, question: questionID)
                    }
                } else {
                    Text("Open this conversation in Orca to answer all questions.").font(.callout)
                }
            } else {
                choices(row.body["options"].array ?? []) { option in await respond(row, option: option) }
            }
        }
    }

    private func choices(_ options: [JSON], respond: @escaping (String) async -> Void) -> some View {
        ForEach(Array(options.enumerated()), id: \.offset) { _, option in
            if let id = option["id"].string, let label = option["label"].string {
                Button(label) { Task { await respond(id) } }
                    .buttonStyle(.bordered)
                    .disabled(!connected || writing)
            }
        }
    }

    private func watch() async {
        connected = false
        do {
            if sessionID == nil { sessionID = try await service.homeChat(bot: bot.id) }
        } catch {
            notice = error.localizedDescription
            return
        }
        guard let sessionID else { return }
        var delay = 1
        while !Task.isCancelled {
            var generation: UInt64?
            do {
                let (connection, stream) = try await service.subscribe(session: sessionID, cursor: projection.cursor,
                                                                       capabilities: capabilities)
                generation = connection.generation
                activeGeneration = generation
                await refreshItems()
                for try await event in stream {
                    try Task.checkCancellation()
                    if event["type"] == .string("end") { break }
                    switch projection.apply(event, sessionID: sessionID) {
                    case .applied: connected = true; delay = 1
                    case .needsSnapshot:
                        projection.reset()
                        throw OrcaError.disconnected
                    case .ignored: break
                    }
                }
            } catch is CancellationError {
                return
            } catch {
                if !Task.isCancelled { notice = error.localizedDescription }
            }
            guard !Task.isCancelled else { return }
            connected = false
            if let generation { await service.rpc.invalidate(generation) }
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            delay = min(15, delay * 2)
        }
    }

    private func refreshItems() async {
        do { items = try await service.items(bot: bot.id) }
        catch { if !Task.isCancelled { notice = error.localizedDescription } }
    }

    private func refreshRequests() async {
        guard let marker = projection.requestMarker, let sessionID else { return }
        do {
            let rows = try await service.currentRequests(session: sessionID, marker: marker)
            if !Task.isCancelled { projection.applyRequests(rows, marker: marker) }
        } catch {
            if !Task.isCancelled, projection.requestMarker == marker { notice = error.localizedDescription }
        }
    }

    private struct PendingSend {
        let id: String
        let text: String
    }

    private func send() async {
        guard let sessionID, !writing, connected, recovery == nil else { return }
        let attempt = PendingSend(id: AgentWire.operationID(), text: draft)
        writing = true
        defer { writing = false }
        do {
            try await service.send(session: sessionID, fence: projection.fence, text: attempt.text, operationID: attempt.id)
            if draft == attempt.text { draft = "" }
            notice = nil
        } catch OrcaError.deliveryUnknown {
            recovery = attempt
            notice = OrcaError.deliveryUnknown.localizedDescription
        } catch { notice = error.localizedDescription }
    }

    private func reconcileSend() async {
        guard let sessionID, let recovery, !writing else { return }
        writing = true
        defer { writing = false }
        do {
            let receipt = try await service.sendReceipt(
                session: sessionID, operationID: recovery.id,
                closeIfAbsent: capabilities.contains("agent-session.close-lost-send.v1")
            )
            switch receipt {
            case .recorded:
                if draft == recovery.text { draft = "" }
                self.recovery = nil
                notice = nil
            case .neverAdmitted:
                self.recovery = nil
                notice = "The original send did not reach the agent. Your draft is ready to send."
            case .unknown:
                notice = "The host has not confirmed this message yet."
            }
        } catch { notice = error.localizedDescription }
    }

    private func respond(_ row: JournalRow, option: String, question: String? = nil) async {
        guard let sessionID, !writing, connected, projection.pendingRequests.contains(row) else { return }
        writing = true
        defer { writing = false }
        do {
            if let question {
                guard capabilities.contains("agent-session.question-answers.v1") else {
                    throw OrcaError.incompatible("This host requires the full Orca question editor.")
                }
                try await service.answerQuestion(session: sessionID, fence: projection.fence, row: row,
                                                 question: question, choices: [option])
            } else {
                try await service.respond(session: sessionID, fence: projection.fence, row: row, option: option)
            }
            notice = nil
        } catch { notice = error.localizedDescription }
    }

    private func decide(_ item: Item, index: Int) async {
        guard !writing, connected else { return }
        writing = true
        defer { writing = false }
        do {
            try await service.answer(item, index: index, capabilities: capabilities)
            notice = nil
        } catch { notice = error.localizedDescription }
        await refreshItems()
    }

    private func render(_ row: JournalRow) -> String? {
        switch row.body["kind"].string {
        case "message": row.body["blocks"].array?.compactMap { $0["text"].string }.joined(separator: "\n")
        case "tool-call":
            [row.body["title"].string ?? row.body["name"].string ?? "Tool", row.body["state"].string]
                .compactMap { $0 }.joined(separator: " · ")
        case "status": row.body["text"].string
        default: nil
        }
    }
}
