import Foundation
import SwiftUI
import UniformTypeIdentifiers
import OrcaCore
import OrcaProtocol
import OrcaTransport
import OrcaVisuals
#if os(iOS)
import PhotosUI
#endif

struct BotChatView: View {
    @Environment(\.scenePhase) private var phase
    @State private var model: ConversationModel
    @State private var visual: VisualOpening?
    @State private var attachment: ChatAttachment?
    @State private var chosenItem: Item?
    @State private var importing = false
    @State private var showChats = false
    #if os(iOS)
    @State private var photo: PhotosPickerItem?
    #endif

    init(service: OrcaService, host: SavedHost, bot: Bot, capabilities: Set<String>,
         session: String? = nil, provider: AgentProvider? = nil) {
        _model = State(initialValue: ConversationModel(service: service, host: host, bot: bot,
                                                      capabilities: capabilities, session: session, provider: provider))
    }

    var body: some View {
        List {
            if let notice = model.notice { Text(notice).font(.callout).foregroundStyle(.secondary) }
            if !model.connected {
                Label(model.projection.items.isEmpty ? "Connecting…" : "Offline · Saved conversation",
                      systemImage: "arrow.clockwise").foregroundStyle(.secondary)
            }
            if model.restart != nil || model.interruptedTurn != nil {
                Button(model.restart == nil ? "Continue interrupted turn" : "Resume after restart") {
                    Task { await model.continueRun() }
                }.disabled(!model.connected || model.writing)
            }
            if !model.items.isEmpty {
                Section("Needs you") {
                    ForEach(model.items) { item in
                        Button { chosenItem = item } label: {
                            VStack(alignment: .leading) {
                                Text(item.title)
                                if let text = item.question["gist"].string ?? item.question["text"].string {
                                    Text(text).font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }
            }
            if !model.projection.pendingRequests.isEmpty {
                Section("Agent requests") {
                    ForEach(model.projection.pendingRequests) { request($0).id("\($0.id):\($0.revision)") }
                }
            }
            Section("Conversation") {
                if model.projection.earlier != nil {
                    Button("Load earlier messages") { Task { await model.loadEarlier() } }
                        .disabled(!model.connected)
                }
                ForEach(model.projection.items) { row in
                    TranscriptRow(bodyData: row.body, speaker: model.provider.name,
                                  openVisual: openVisual, openAttachment: { attachment = $0 })
                }
            }
        }
        .safeAreaInset(edge: .bottom) { composer }
        .navigationTitle(model.bot.name)
        .toolbar {
            Button("Conversations", systemImage: "bubble.left.and.bubble.right") { showChats = true }
            if model.turnRunning {
                Button("Stop", systemImage: "stop.circle") { Task { await model.stop() } }
                    .disabled(!model.connected || model.writing)
            }
        }
        .task(id: phase) {
            if phase == .active { await model.watch() }
            else { await model.suspend() }
        }
        .task(id: requestIdentity) { await model.refreshRequests() }
        .refreshable { await model.refreshItems() }
        .onDisappear { Task { await model.suspend() } }
        .sheet(item: $visual) { entry in
            if let scope = model.scope {
                VisualPreview(reference: entry.reference,
                              scope: VisualScope(device: scope.device, host: scope.host, session: scope.session),
                              rpc: model.service.rpc, allowedFiles: entry.allowedFiles)
            }
        }
        .sheet(item: $attachment) { AttachmentPreview(file: $0, client: AttachmentClient(rpc: model.service.rpc)) }
        .sheet(item: $chosenItem, onDismiss: { Task { await model.refreshItems() } }) { item in
            ItemDecisionSheet(service: model.service, item: item, capabilities: model.capabilities)
        }
        .sheet(isPresented: $showChats) { ConversationList(model: model) }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.item]) { result in
            Task {
                do {
                    let url = try result.get()
                    let bytes = try await Task.detached(priority: .userInitiated) { try Self.readFile(url) }.value
                    model.attach(name: url.lastPathComponent, bytes: bytes, image: false)
                } catch { model.notice = error.localizedDescription }
            }
        }
        #if os(iOS)
        .onChange(of: photo) { _, selected in
            Task {
                guard let selected else { return }
                defer { photo = nil }
                do {
                    guard let bytes = try await selected.loadTransferable(type: Data.self),
                          bytes.count <= AttachmentClient.maxBytes else {
                        throw OrcaError.malformed("Choose a photo no larger than 50 MB.")
                    }
                    let suffix = selected.supportedContentTypes.first?.preferredFilenameExtension ?? "jpg"
                    model.attach(name: "Photo.\(suffix)", bytes: bytes, image: true)
                } catch { model.notice = error.localizedDescription }
            }
        }
        #endif
    }

    private var requestIdentity: String {
        "\(model.connected):\(model.projection.requestMarker?["version"].string ?? "")"
    }

    private var composer: some View {
        VStack(alignment: .leading, spacing: 8) {
            if model.pending != nil {
                Button("Check previous send") { Task { await model.reconcile() } }
                    .disabled(!model.connected || model.writing)
            }
            if let uploading = model.uploading {
                HStack {
                    ProgressView(uploading, value: model.uploadProgress)
                    Button("Cancel upload", systemImage: "xmark.circle") { model.cancelUpload() }.labelStyle(.iconOnly)
                }
            }
            ForEach(model.attachments) { file in
                HStack {
                    Button(file.name, systemImage: file.image ? "photo" : "doc") { attachment = file }
                    Spacer()
                    Button("Remove attachment", systemImage: "xmark.circle") {
                        model.attachments.removeAll { $0.id == file.id }
                    }.labelStyle(.iconOnly).disabled(model.pending != nil || model.writing)
                }.font(.callout)
            }
            HStack(alignment: .bottom) {
                if model.capabilities.contains("agent-session.attachments.phone.v1") {
                    Button("Attach file", systemImage: "paperclip") { importing = true }
                        .labelStyle(.iconOnly).disabled(!canAttach)
                    #if os(iOS)
                    PhotosPicker(selection: $photo, matching: .images) {
                        Label("Attach photo", systemImage: "photo").labelStyle(.iconOnly)
                    }.disabled(!canAttach)
                    #endif
                }
                TextField("Message \(model.bot.name)", text: $model.draft, axis: .vertical).lineLimit(1...5)
                    .disabled(model.pending != nil || model.writing)
                Button("Send", systemImage: "arrow.up.circle.fill") { Task { await model.send() } }
                    .labelStyle(.iconOnly).font(.title2)
                    .disabled(!model.connected || model.writing || model.pending != nil || model.uploading != nil ||
                              (model.attachments.isEmpty && model.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty))
            }
        }
        .padding()
        .background(.bar)
    }

    private var canAttach: Bool {
        model.connected && model.uploading == nil && model.pending == nil && !model.writing
    }

    @ViewBuilder private func request(_ row: JournalRow) -> some View {
        let body = row.body
        let questions = DecisionQuestion.agentQuestions(body)
        VStack(alignment: .leading, spacing: 10) {
            Text(body["title"].string ?? body["question"].string ?? "Agent request").font(.headline)
            if let detail = body["detail"].string ?? body["description"].string { ChatMarkdown(text: detail, finished: true) }
            if !questions.isEmpty {
                if model.capabilities.contains("agent-session.question-answers.v1") {
                    DecisionEditor(questions: questions, disabled: !model.connected || model.writing) { answers in
                        Task { await model.respond(row, answers: answers) }
                    }
                } else { Text("Update the host to answer this multi-part question.").foregroundStyle(.secondary) }
            } else {
                ForEach(DecisionQuestion.agentChoices(body["options"])) { choice in
                    Button(choice.label) { Task { await model.respond(row, option: choice.id) } }
                        .buttonStyle(.borderless).disabled(!model.connected || model.writing)
                    if let detail = choice.detail { Text(detail).font(.caption).foregroundStyle(.secondary) }
                }
            }
        }
    }

    private struct VisualOpening: Identifiable {
        let reference: VisualReference
        let allowedFiles: Set<String>
        var id: String { reference.file }
    }

    private func openVisual(_ ref: VisualReference) {
        let files = model.projection.items.lazy.flatMap { $0.body["blocks"].array ?? [] }
            .compactMap { $0["text"].string }
            .flatMap { $0.split(whereSeparator: \.isNewline) }
            .compactMap { VisualReference.parse(String($0))?.file }
        visual = VisualOpening(reference: ref, allowedFiles: Set(files.prefix(128)).union([ref.file]))
    }

    private nonisolated static func readFile(_ url: URL) throws -> Data {
        let granted = url.startAccessingSecurityScopedResource()
        defer { if granted { url.stopAccessingSecurityScopedResource() } }
        let metadata = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
        guard metadata.isRegularFile == true, let size = metadata.fileSize,
              (0...AttachmentClient.maxBytes).contains(size) else {
            throw OrcaError.malformed("Choose a regular file no larger than 50 MB.")
        }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: size + 1) ?? Data()
        guard data.count == size else { throw OrcaError.malformed("The selected file changed while reading.") }
        return data
    }
}

struct TranscriptRow: View {
    let bodyData: JSON
    let speaker: String
    var openVisual: (VisualReference) -> Void = { _ in }
    var openAttachment: (ChatAttachment) -> Void = { _ in }

    var body: some View {
        switch bodyData["kind"].string {
        case "message", nil:
            let role = bodyData["role"].string ?? ""
            let blocks = bodyData["blocks"].array ?? []
            if !blocks.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Text(role == "user" ? "You" : (role == "reasoning" ? "Thinking" : speaker))
                        .font(.caption).foregroundStyle(.secondary)
                    ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                        content(block, live: ["streaming", "running", "in_progress"].contains(bodyData["state"].string ?? ""))
                    }
                }
            }
        case "tool-call": tool(bodyData)
        case "status":
            if let text = bodyData["text"].string { ChatMarkdown(text: text, finished: true) }
        case "turn":
            if let failure = bodyData["failure"].string ?? bodyData["failure"]["message"].string
                ?? bodyData["reason"].string, !failure.isEmpty {
                Label(failure, systemImage: "exclamationmark.circle").foregroundStyle(.secondary)
            }
        case "agent-start", "agent-handoff":
            Label(bodyData["agent"].string.map { AgentProvider($0).name } ?? "Agent session", systemImage: "cpu")
                .font(.caption).foregroundStyle(.secondary)
        default: EmptyView()
        }
    }

    @ViewBuilder private func content(_ block: JSON, live: Bool) -> some View {
        switch block["type"].string {
        case "text":
            if let text = block["text"].string {
                ChatMarkdown(text: text, finished: !live, openVisual: openVisual)
            }
        case "tool-call", "tool-result": tool(block)
        case "image-ref":
            if let path = block["path"].string, AttachmentClient.isStoredPath(path) {
                Button("View image", systemImage: "photo") {
                    openAttachment(ChatAttachment(path: path, name: "Image", byteLength: 0, image: true))
                }.buttonStyle(.borderless)
            }
        default: EmptyView()
        }
    }

    private func tool(_ raw: JSON) -> some View {
        let output = raw["output"].string ?? raw["output"]["head"].string ?? raw["output"]["text"].string
            ?? raw["content"].string ?? raw["text"].string
        let input = raw["command"].string ?? raw["input"].string ?? raw["input"]["command"].string
        return DisclosureGroup {
            if let input { Text(input.prefix(16_384)).font(.system(.callout, design: .monospaced)).textSelection(.enabled) }
            if let output { ChatMarkdown(text: output, finished: true, openVisual: openVisual) }
            if raw["output"]["truncated"].bool == true {
                Text("Output preview shortened by the host.").font(.caption).foregroundStyle(.secondary)
            }
        } label: {
            Label(raw["displayName"].string ?? raw["title"].string ?? raw["name"].string ?? raw["toolName"].string ?? "Tool",
                  systemImage: raw["isError"].bool == true || raw["state"].string == "failed" ? "exclamationmark.circle" : "wrench")
            if let state = raw["state"].string { Text(state).font(.caption).foregroundStyle(.secondary) }
        }
    }
}
