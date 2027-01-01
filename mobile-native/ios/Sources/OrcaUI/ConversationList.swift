import SwiftUI
import OrcaCore
import OrcaProtocol
import OrcaTransport

struct ConversationList: View {
    let model: ConversationModel
    @Environment(\.dismiss) private var dismiss
    @State private var conversations: [BotConversation] = []
    @State private var providers: [AgentProvider] = []
    @State private var selection: Target?
    @State private var notice: String?
    @State private var creating = false

    struct Target: Hashable {
        let session: String
        let provider: AgentProvider?
    }

    var body: some View {
        NavigationStack {
            List {
                if let notice { Text(notice).foregroundStyle(.secondary) }
                Section("New conversation") {
                    ForEach(providers) { provider in
                        Button(provider.name) { Task { await start(provider) } }.disabled(creating)
                    }
                }
                Section("Chats") {
                    ForEach(conversations) { chat in
                        NavigationLink(value: Target(session: chat.id, provider: nil)) { Text(chat.title) }
                    }
                }
            }
            .navigationTitle("Conversations")
            .toolbar { OrcaCloseItem(title: "Close") { dismiss() } }
            .navigationDestination(for: Target.self) { target in
                BotChatView(service: model.service, host: model.host, bot: model.bot, capabilities: model.capabilities,
                            session: target.session, provider: target.provider)
            }
            .navigationDestination(item: $selection) { target in
                BotChatView(service: model.service, host: model.host, bot: model.bot, capabilities: model.capabilities,
                            session: target.session, provider: target.provider)
            }
            .task {
                providers = await model.service.availableProviders(default: model.bot.provider ?? "codex")
                do { conversations = try await model.service.conversations(bot: model.bot.id) }
                catch { notice = error.localizedDescription }
            }
        }
    }

    private func start(_ provider: AgentProvider) async {
        guard !creating else { return }
        creating = true
        defer { creating = false }
        do {
            let id = try await model.service.newConversation(bot: model.bot.id, provider: provider)
            selection = Target(session: id, provider: provider)
        } catch { notice = error.localizedDescription }
    }
}

struct ItemDecisionSheet: View {
    let service: OrcaService
    let item: Item
    let capabilities: Set<String>
    @Environment(\.dismiss) private var dismiss
    @State private var detail: Item?
    @State private var image: ChatAttachment?
    @State private var notice: String?
    @State private var sending = false
    @State private var requestID = UUID().uuidString.lowercased()
    @State private var submittedAnswers: [String: DecisionAnswer]?

    var body: some View {
        NavigationStack {
            List {
                if let notice { Text(notice).foregroundStyle(.secondary) }
                if let detail {
                    if let text = detail.question["text"].string { ChatMarkdown(text: text, finished: true) }
                    ForEach(detail.images) { file in
                        Button(file.name, systemImage: "photo") { image = file }
                    }
                    if !detail.decisions.isEmpty {
                        DecisionEditor(questions: detail.decisions,
                                       disabled: sending || !capabilities.contains("bots.item-comment-question-id.v1")) { answer in
                            Task { await send(detail, answer: answer) }
                        }.id(detail.question["eventId"].string)
                    } else { Text("No current decision.").foregroundStyle(.secondary) }
                } else if notice == nil { ProgressView() }
            }
            .navigationTitle(item.title)
            .toolbar { OrcaCloseItem(title: "Close", disabled: sending) { dismiss() } }
            .task {
                do { detail = try await service.itemDetail(item.id) }
                catch { if !Task.isCancelled { notice = error.localizedDescription } }
            }
            .sheet(item: $image) { AttachmentPreview(file: $0, client: AttachmentClient(rpc: service.rpc)) }
        }
    }

    private func send(_ detail: Item, answer: [String: DecisionAnswer]) async {
        guard !sending else { return }
        if let submittedAnswers, submittedAnswers != answer {
            notice = "The previous answer is unconfirmed. Reopen the Item before editing it."
            return
        }
        sending = true
        defer { sending = false }
        do {
            try await service.answerItem(detail, answers: answer, requestID: requestID, capabilities: capabilities)
            dismiss()
        } catch OrcaError.deliveryUnknown {
            submittedAnswers = answer
            notice = OrcaError.deliveryUnknown.localizedDescription
        } catch { notice = error.localizedDescription }
    }
}

struct TerminalTranscriptScreen: View {
    let service: OrcaService
    @State private var provider = "codex"
    @State private var session = ""
    @State private var query: Query?
    @State private var projection = TerminalTranscript()
    @State private var error: String?

    private struct Query: Equatable { let provider: String; let session: String; let id = UUID() }

    var body: some View {
        List {
            Section {
                TextField("Provider ID", text: $provider)
                TextField("Provider session ID", text: $session)
                Button("Open transcript") {
                    projection = TerminalTranscript()
                    query = Query(provider: provider.trimmingCharacters(in: .whitespacesAndNewlines),
                                  session: session.trimmingCharacters(in: .whitespacesAndNewlines))
                }.disabled(provider.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                           session.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            if let notice = error ?? projection.notice { Text(notice).foregroundStyle(.secondary) }
            ForEach(projection.rows, id: \.selfID) { row in
                TranscriptRow(bodyData: row, speaker: AgentProvider(query?.provider ?? provider).name)
            }
        }
        .navigationTitle("Terminal transcript")
        .task(id: query) {
            guard let query else { return }
            let provider = AgentProvider(query.provider)
            error = nil
            do {
                let history = try await service.terminalHistory(provider: provider, session: query.session)
                try Task.checkCancellation()
                projection.apply(history)
                let (_, stream) = try await service.terminalSubscribe(provider: provider, session: query.session)
                for try await frame in stream {
                    try Task.checkCancellation()
                    projection.apply(frame)
                }
            } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
        }
    }
}

private extension JSON {
    var selfID: String { self["id"].string ?? "" }
}
