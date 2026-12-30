import SwiftUI
import OrcaCore
import OrcaTransport
import OrcaTerminal

struct HostWorkspace: View {
    let host: SavedHost
    let hosts: [SavedHost]
    @Binding var preferences: SidebarPreferences
    let pair: () -> Void
    let rpc: LogicalRPC
    let settings: () -> Void
    @State private var status: HostStatus?
    @State private var bots: [Bot] = []
    @State private var activity = BotSidebarActivity()
    @State private var route: HostPath?
    @State private var notice: String?
    @State private var layout = SidebarLayout()
    @State private var section = WorkspaceSection.bots
    @State private var showingHosts = false
    @State private var showingTerminal = false
    @Environment(\.orcaRecovery) private var recovery
    @Environment(\.scenePhase) private var scene
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.horizontalSizeClass) private var horizontalSize

    init(host: SavedHost, hosts: [SavedHost], preferences: Binding<SidebarPreferences>, rpc: LogicalRPC,
         pair: @escaping () -> Void, settings: @escaping () -> Void) {
        self.host = host
        self.hosts = hosts
        _preferences = preferences
        self.pair = pair
        self.rpc = rpc
        self.settings = settings
    }

    private var service: OrcaService { OrcaService(rpc: rpc) }
    private var current: Bot? { bots.first { $0.id == preferences.selected[host.id] } ?? bots.first }
    private var pending: Bool {
        bots.contains { activity.unread[$0.id, default: 0] > 0 || activity.decisions[$0.id, default: 0] > 0 }
    }
    private var statusLabel: LocalizedStringKey {
        switch route {
        case .direct: "直连"
        case .relay: "Relay"
        case nil: !recovery.active || notice != nil ? "离线" : "正在连接"
        }
    }

    var body: some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            let wide = SidebarLayout.isWide(width, regular: horizontalSize == .regular)
            let open = layout.isOpen(wide: wide)
            let drawer = SidebarLayout.width(width, wide: wide)
            ZStack(alignment: .leading) {
                BotSidebar(
                    bots: bots, selected: current?.id, activity: activity,
                    pins: preferences.pins(on: host.id), host: host, hostCount: hosts.count,
                    status: statusLabel, connected: route != nil, section: section,
                    chooseSection: { next in
                        section = next
                        if !wide { toggle(false) }
                    },
                    close: wide ? { toggle(wide) } : nil, showHosts: { showingHosts = true },
                    pair: pair, showConversations: {
                        if let bot = current {
                            section = .bots
                            openConversations = bot.id
                        }
                    },
                    choose: { bot in
                        section = .bots
                        preferences.selected[host.id] = bot.id
                        if !wide { toggle(false) }
                    }, pin: { preferences.togglePin($0.id, on: host.id) }
                )
                .frame(width: drawer)
                .opacity(open ? 1 : 0)
                .accessibilityHidden(!open)
                .allowsHitTesting(open)

                ZStack {
                    let showingWorkspace = section != .bots && status != nil
                    conversation(wide: wide, open: open)
                        .opacity(showingWorkspace ? 0 : 1)
                        .accessibilityHidden(showingWorkspace)
                        .allowsHitTesting(!showingWorkspace)
                    if section != .bots, let status {
                        WorkspaceBrowser(section: section, service: service, paired: status, label: host.name, credential: host.credential,
                                         openSidebar: wide && open ? nil : { toggle(wide) })
                            .id(section)
                    }
                }
                    .frame(width: wide && open ? width - drawer : width)
                    .background(OrcaTheme.canvas)
                    .clipShape(RoundedRectangle(cornerRadius: !wide && open ? 30 : 0))
                    .overlay {
                        if !wide && open {
                            Button { toggle(false) } label: { Color.black.opacity(0.53) }
                                .buttonStyle(.plain)
                                .accessibilityLabel("关闭会话侧栏")
                                .simultaneousGesture(DragGesture(minimumDistance: 16).onEnded { value in
                                    if value.translation.width < -38 { toggle(false) }
                                })
                        }
                    }
                    .offset(x: open ? drawer : 0)
            }
            .frame(width: width, alignment: .leading)
            .frame(maxHeight: .infinity)
            .clipped()
            .overlay(alignment: .leading) {
                if !wide && !open {
                    Color.clear.contentShape(Rectangle()).frame(width: 14)
                        .gesture(DragGesture(minimumDistance: 16).onEnded { value in
                            if value.translation.width > 42 && abs(value.translation.height) < value.translation.width {
                                toggle(false)
                            }
                        })
                        .accessibilityHidden(true)
                }
            }
        }
        .task(id: recovery) {
            guard recovery.active else { route = nil; return }
            repeat {
                await load()
                try? await Task.sleep(for: .seconds(20))
            } while !Task.isCancelled
        }
        .sheet(isPresented: $showingHosts) { hostsSheet.orcaSheet() }
        .sheet(isPresented: $showingTerminal) {
            NavigationStack {
                WorkspaceTerminals(service: TerminalService(
                    endpoint: WorkspaceEndpoint(rpc: rpc, routing: WorkspaceRouting(capabilities: status?.capabilities ?? [], hosts: [])),
                    credential: host.credential
                ), transcript: service)
                    .toolbar { Button("关闭") { showingTerminal = false } }
            }
            .orcaSheet()
        }
    }

    @State private var openConversations: String?

    @ViewBuilder private func conversation(wide: Bool, open: Bool) -> some View {
        if let bot = current, let status {
            BotChatView(
                service: service, host: host, bot: bot, capabilities: status.capabilities,
                sidebar: open && wide ? nil : { toggle(wide) },
                sidebarHasActivity: pending,
                hostActions: { showingHosts = true }, pairHost: pair,
                openTerminal: { showingTerminal = true },
                pinned: preferences.pins(on: host.id).contains(bot.id),
                pin: { preferences.togglePin(bot.id, on: host.id) },
                conversationRequest: openConversations == bot.id,
                consumeConversationRequest: { openConversations = nil }
            )
            .id(bot.id)
        } else {
            VStack(spacing: 14) {
                Label(status == nil ? statusLabel : "没有可用的 Bot", systemImage: "bubble.left")
                    .font(.title2.weight(.semibold))
                if let notice { Text(notice).foregroundStyle(OrcaTheme.muted).multilineTextAlignment(.center) }
                if notice != nil { Button("重试") { Task { await load() } }.buttonStyle(.borderedProminent) }
                Button("宿主与连接", systemImage: "desktopcomputer") { showingHosts = true }
            }
            .padding(28)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay(alignment: .topLeading) {
                if !open {
                    Button { toggle(wide) } label: { Image(systemName: "sidebar.left").orcaRoundIcon() }
                        .buttonStyle(.plain)
                        .accessibilityLabel("打开会话侧栏")
                        .padding(16)
                }
            }
        }
    }

    private var hostsSheet: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(hosts) { saved in
                        Button {
                            preferences.host = saved.id
                            showingHosts = false
                        } label: {
                            HStack(spacing: 12) {
                                OrcaAvatar(name: saved.name, host: true)
                                VStack(alignment: .leading) {
                                    Text(saved.name).lineLimit(2)
                                    if saved.id == host.id {
                                        Text(statusLabel).font(.caption).foregroundStyle(OrcaTheme.muted)
                                    }
                                }
                                Spacer()
                                if saved.id == host.id { Image(systemName: "checkmark").foregroundStyle(OrcaTheme.blue) }
                            }
                            .orcaCard()
                        }.buttonStyle(.plain)
                    }
                    if let endpoint = host.endpoint {
                        Text(endpoint).font(.footnote.monospaced()).foregroundStyle(OrcaTheme.muted)
                    }
                    if let value = status?.protocolVersion {
                        Text("协议 v\(value)").font(.footnote).foregroundStyle(OrcaTheme.muted)
                    }
                    if let notice { Text(notice).foregroundStyle(OrcaTheme.muted) }
                }.padding(24)
            }
            .navigationTitle("宿主与连接")
            .toolbar {
                Button("关闭") { showingHosts = false }
                Button("设置", systemImage: "gearshape") { showingHosts = false; settings() }
            }
        }
    }

    private func toggle(_ wide: Bool) {
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.24)) { layout.toggle(wide: wide) }
    }

    private func load() async {
        do {
            let connected = try await rpc.connect()
            let latest = try await service.status()
            let listed = try await service.bots()
            guard !Task.isCancelled else { return }
            status = latest
            route = connected.path
            bots = listed
            notice = nil
            if let facts = try? await service.sidebarActivityChecked(), !Task.isCancelled { activity = facts }
        } catch {
            guard !Task.isCancelled else { return }
            route = nil
            notice = error.localizedDescription
        }
    }
}
