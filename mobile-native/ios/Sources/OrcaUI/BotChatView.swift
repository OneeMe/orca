import Foundation
import SwiftUI
import UniformTypeIdentifiers
import OrcaCore
import OrcaProtocol
import OrcaTransport
import OrcaVisuals
import OrcaTerminal
#if os(iOS)
import PhotosUI
#endif

struct BotChatView: View {
    @Environment(\.scenePhase) private var phase
    @Environment(\.orcaRecovery) private var recovery
    private let approvalTarget: String?
    @State private var focusedApproval = false
    @State private var model: ConversationModel
    @State private var visual: VisualOpening?
    @State private var attachment: ChatAttachment?
    @State private var chosenItem: Item?
    @State private var importing = false
    @State private var followsTail = true
    @State private var previousChat: String?
    private let sidebar: (() -> Void)?
    private let sidebarHasActivity: Bool
    private let hostActions: (() -> Void)?
    private let pairHost: (() -> Void)?
    private let openTerminal: (() -> Void)?
    private let pinned: Bool
    private let pin: (() -> Void)?
    private let conversationRequest: Bool
    private let consumeConversationRequest: () -> Void
    @State private var showChats = false
    #if os(iOS)
    @State private var photo: PhotosPickerItem?
    @State private var photoPicking = false
    #endif

    init(service: OrcaService, host: SavedHost, bot: Bot, capabilities: Set<String>,
         session: String? = nil, provider: AgentProvider? = nil, approvalTarget: String? = nil,
         sidebar: (() -> Void)? = nil, sidebarHasActivity: Bool = false,
         hostActions: (() -> Void)? = nil, pairHost: (() -> Void)? = nil, openTerminal: (() -> Void)? = nil,
         pinned: Bool = false, pin: (() -> Void)? = nil,
         conversationRequest: Bool = false, consumeConversationRequest: @escaping () -> Void = {}) {
        self.approvalTarget = approvalTarget
        self.sidebar = sidebar
        self.sidebarHasActivity = sidebarHasActivity
        self.hostActions = hostActions
        self.pairHost = pairHost
        self.openTerminal = openTerminal
        self.pinned = pinned
        self.pin = pin
        self.conversationRequest = conversationRequest
        self.consumeConversationRequest = consumeConversationRequest
        _model = State(initialValue: ConversationModel(service: service, host: host, bot: bot,
                                                      capabilities: capabilities, session: session, provider: provider))
    }

    var body: some View {
        transcript
            .safeAreaInset(edge: .bottom, spacing: 0) { composer }
            .overlay(alignment: .top) { header }
            .background(OrcaTheme.canvas)
            .onChange(of: conversationRequest, initial: true) { _, requested in
                guard requested else { return }
                showChats = true
                consumeConversationRequest()
            }
        .task(id: recovery) {
            if recovery.active { await model.watch() }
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
        .sheet(item: $attachment) {
            AttachmentPreview(file: $0, client: AttachmentClient(rpc: model.service.rpc)).orcaSheet()
        }
        .sheet(item: $chosenItem, onDismiss: { Task { await model.refreshItems() } }) { item in
            ItemDecisionSheet(service: model.service, item: item, capabilities: model.capabilities)
        }
        .sheet(isPresented: $showChats) { ConversationList(model: model).orcaSheet() }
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
        .photosPicker(isPresented: $photoPicking, selection: $photo, matching: .images)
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

    private var header: some View {
        ZStack(alignment: .topTrailing) {
            Rectangle().fill(.ultraThinMaterial)
                .overlay(OrcaTheme.canvas.opacity(0.66))
                .mask(LinearGradient(stops: [.init(color: .black, location: 0),
                                             .init(color: .black, location: 0.62),
                                             .init(color: .clear, location: 1)],
                                     startPoint: .top, endPoint: .bottom))
                .allowsHitTesting(false)
            VStack(spacing: 5) {
                OrcaAvatar(name: model.bot.name, size: 42)
                Button {
                    showChats = true
                } label: {
                    HStack(spacing: 7) {
                        Text(model.bot.name).font(.subheadline.weight(.semibold)).lineLimit(1)
                        Image(systemName: "chevron.down").font(.caption2.weight(.semibold))
                            .foregroundStyle(OrcaTheme.muted)
                    }
                    .padding(.horizontal, 13)
                    .frame(height: 31)
                    .orcaGlass(Capsule())
                }
                .frame(maxWidth: 210)
                .buttonStyle(.plain)
                .accessibilityLabel("会话 · \(model.bot.name)")
            }
            .padding(.horizontal, 60)
            .frame(maxWidth: .infinity)
            .padding(.top, 7)

            VStack(spacing: 7) {
                if let sidebar {
                    Button(action: sidebar) {
                        Image(systemName: "sidebar.left").orcaRoundIcon()
                            .overlay(alignment: .topTrailing) {
                                if sidebarHasActivity {
                                    Circle().fill(OrcaTheme.blue).frame(width: 8, height: 8).padding(7)
                                }
                            }
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("打开会话侧栏")
                }
                Menu {
                    Button("会话", systemImage: "bubble.left.and.bubble.right") { showChats = true }
                    if let hostActions {
                        Button("宿主与连接", systemImage: "desktopcomputer", action: hostActions)
                    }
                    if let pairHost {
                        Button("配对新宿主", systemImage: "plus", action: pairHost)
                    }
                    if let openTerminal {
                        Button("终端", systemImage: "terminal", action: openTerminal)
                    }
                    if let pin {
                        Button(pinned ? "取消置顶" : "置顶", systemImage: pinned ? "pin.slash" : "pin", action: pin)
                    }
                    if model.turnRunning {
                        Button("发送当前草稿", systemImage: "arrow.up") { Task { await model.send() } }
                            .disabled(!canSubmit)
                        Button("停止生成", systemImage: "stop.fill") { Task { await model.stop() } }
                            .disabled(!model.connected || model.writing)
                    }
                } label: { Image(systemName: "ellipsis").orcaRoundIcon() }
                .accessibilityLabel("更多对话操作")
            }
            .padding(.top, 8)
            .padding(.trailing, 13)
        }
        .frame(height: 117, alignment: .top)
    }

    private var transcript: some View {
        ScrollViewReader { reader in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    if let notice = model.notice {
                        Label(notice, systemImage: "info.circle").font(.callout)
                            .foregroundStyle(OrcaTheme.muted).orcaCard()
                    }
                    if !model.connected {
                        Label(model.projection.items.isEmpty ? "正在连接…" : "离线 · 缓存会话",
                              systemImage: "arrow.clockwise")
                            .font(.callout).foregroundStyle(OrcaTheme.muted)
                    }
                    if model.restart != nil || model.interruptedTurn != nil {
                        Button(model.restart == nil ? "Continue interrupted turn" : "Resume after restart") {
                            Task { await model.continueRun() }
                        }
                        .buttonStyle(.bordered).disabled(!model.connected || model.writing)
                    }
                    ForEach(model.items) { item in
                        Button { chosenItem = item } label: {
                            VStack(alignment: .leading, spacing: 7) {
                                Label("Needs you", systemImage: "checkmark.bubble")
                                    .font(.caption.weight(.semibold)).foregroundStyle(OrcaTheme.blue)
                                Text(item.title).font(.subheadline.weight(.semibold))
                                if let text = item.question["gist"].string ?? item.question["text"].string {
                                    Text(text).font(.callout).foregroundStyle(OrcaTheme.muted)
                                }
                            }
                            .orcaCard()
                        }
                        .buttonStyle(.plain)
                    }
                    ForEach(model.projection.pendingRequests) { row in
                        request(row).orcaCard().id("approval-" + row.id)
                            .overlay {
                                if focusedApproval && approvalTarget == row.id {
                                    RoundedRectangle(cornerRadius: 20).strokeBorder(OrcaTheme.blue)
                                }
                            }
                    }
                    if model.projection.earlier != nil {
                        Button("Load earlier messages") {
                            let first = model.projection.items.first?.id
                            Task {
                                await model.loadEarlier()
                                if let first { reader.scrollTo(first, anchor: .top) }
                            }
                        }
                        .font(.callout).disabled(!model.connected)
                    }
                    ForEach(model.projection.items) { row in
                        journalRow(row).id(row.id)
                    }
                    Color.clear.frame(height: 1).id("transcript-tail")
                        .onAppear { followsTail = true }
                        .onDisappear { followsTail = false }
                        .accessibilityHidden(true)
                }
                .padding(.top, 110)
                .padding(.horizontal, 15)
                .padding(.bottom, 10)
                .frame(maxWidth: 720)
                .frame(maxWidth: .infinity)
            }
            .defaultScrollAnchor(.bottom)
            .onChange(of: model.projection.pendingRequests.map(\.id), initial: true) { _, ids in
                guard let approvalTarget, !focusedApproval else { return }
                guard let match = approvalTarget == "@pending" ? ids.first : ids.first(where: { $0 == approvalTarget }) else { return }
                focusedApproval = true
                followsTail = false
                reader.scrollTo("approval-" + match, anchor: .center)
            }
            .onChange(of: model.projection.cursor) { _, cursor in
                if cursor != nil && approvalTarget == nil && (followsTail || previousChat != model.sessionID) {
                    previousChat = model.sessionID
                    reader.scrollTo("transcript-tail", anchor: .bottom)
                }
            }
        }
    }

    @ViewBuilder private func journalRow(_ row: JournalRow) -> some View {
        let view = TranscriptRow(bodyData: row.body, speaker: model.provider.name,
                                 openVisual: openVisual, openAttachment: { attachment = $0 })
        if row.body["kind"] == .string("message") {
            let own = row.body["role"] == .string("user")
            let text = row.body["blocks"].array?.compactMap { $0["text"].string }.joined(separator: "\n")
            HStack {
                if own { Spacer(minLength: 30) }
                view
                    .frame(maxWidth: own ? nil : .infinity, alignment: .leading)
                    .padding(13)
                    .background(own ? OrcaTheme.selected : OrcaTheme.panel, in: RoundedRectangle(cornerRadius: 17))
                    .contextMenu {
                        if let text, !text.isEmpty {
                            Button("引用到输入栏", systemImage: "quote.opening") { model.quote = String(text.prefix(2000)) }
                                .disabled(model.pending != nil || model.writing)
                        }
                    }
            }
        } else {
            view.font(.callout)
        }
    }

    private var composer: some View {
        HStack(alignment: .bottom, spacing: 9) {
            VStack(alignment: .leading, spacing: 7) {
                if model.pending != nil {
                    Button("Check previous send") { Task { await model.reconcile() } }
                        .font(.caption).disabled(!model.connected || model.writing)
                }
                if let uploading = model.uploading {
                    HStack {
                        ProgressView(uploading, value: model.uploadProgress).font(.caption)
                        Button("Cancel upload", systemImage: "xmark.circle") { model.cancelUpload() }.labelStyle(.iconOnly)
                    }
                }
                if let quote = model.quote {
                    contextChip("引用", icon: "quote.opening", text: quote) { model.quote = nil }
                }
                ForEach(model.attachments) { file in
                    contextChip(file.name, icon: file.image ? "photo" : "paperclip", text: nil,
                                open: { attachment = file }) {
                        model.attachments.removeAll { $0.id == file.id }
                    }
                }
                HStack(alignment: .bottom, spacing: 8) {
                    if model.capabilities.contains("agent-session.attachments.phone.v1") {
                        Menu {
                            Button("Attach file", systemImage: "doc") { importing = true }
                            #if os(iOS)
                            Button("Attach photo", systemImage: "photo") { photoPicking = true }
                            #endif
                        } label: {
                            Image(systemName: "plus").font(.system(size: 19, weight: .medium))
                                .frame(width: 29, height: 29)
                        }
                        .accessibilityLabel("添加附件")
                        .disabled(!canAttach)
                    }
                    TextField("向 \(model.bot.name) 提问", text: $model.draft, axis: .vertical)
                        .font(.body).lineLimit(1...5)
                        .padding(.vertical, 5)
                        .disabled(model.pending != nil || model.writing)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .frame(minHeight: 46)
            .orcaGlass(RoundedRectangle(cornerRadius: 23))

            Button {
                Task {
                    if model.turnRunning { await model.stop() }
                    else { await model.send() }
                }
            } label: {
                Image(systemName: model.turnRunning ? "stop.fill" : "arrow.up")
                    .font(.system(size: 18, weight: .semibold))
                    .frame(width: 46, height: 46)
                    .foregroundStyle(canAct ? OrcaTheme.canvas : OrcaTheme.muted)
                    .background(canAct ? OrcaTheme.blue : OrcaTheme.selected, in: Circle())
            }
            .accessibilityLabel(model.turnRunning ? "停止生成" : "发送")
            .buttonStyle(.plain)
            .disabled(!canAct)
        }
        .frame(maxWidth: 720)
        .padding(.horizontal, 13)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity)
        .background(alignment: .bottom) {
            LinearGradient(colors: [OrcaTheme.canvas.opacity(0), OrcaTheme.canvas],
                           startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea(edges: .bottom)
        }
    }

    private var canAct: Bool {
        guard model.connected, !model.writing else { return false }
        return model.turnRunning || canSubmit
    }

    private var canSubmit: Bool {
        canAttach && (!model.attachments.isEmpty || !model.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }

    private var canAttach: Bool {
        model.connected && model.uploading == nil && model.pending == nil && !model.writing
    }

    private func contextChip(_ name: String, icon: String, text: String?, open: (() -> Void)? = nil,
                             remove: @escaping () -> Void) -> some View {
        HStack(spacing: 8) {
            if let text {
                Label(text, systemImage: icon).lineLimit(1)
            } else if let open {
                Button(name, systemImage: icon, action: open).lineLimit(1)
            }
            Spacer(minLength: 0)
            Button("移除\(name)", systemImage: "xmark", action: remove)
                .labelStyle(.iconOnly)
                .disabled(model.pending != nil || model.writing)
        }
        .font(.caption)
        .foregroundStyle(OrcaTheme.muted)
        .buttonStyle(.plain)
        .padding(.horizontal, 9)
        .padding(.vertical, 7)
        .background(OrcaTheme.canvas.opacity(0.55), in: Capsule())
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
