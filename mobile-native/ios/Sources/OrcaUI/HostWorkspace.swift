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
    @State private var columns: NavigationSplitViewVisibility = .all
    @State private var compactColumn: NavigationSplitViewColumn = .detail
    @State private var sidebarFrame = CGRect.null
    @State private var detailFrame = CGRect.null
    @State private var home: ConversationModel?
    @State private var showConversations = false
    @State private var section = WorkspaceSection.bots
    @State private var showingHosts = false
    @State private var showingTerminal = false
    @Environment(\.orcaRecovery) private var recovery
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
        NavigationSplitView(columnVisibility: $columns, preferredCompactColumn: $compactColumn) {
            BotSidebar(
                bots: bots, selected: current?.id, activity: activity,
                pins: preferences.pins(on: host.id), host: host, hostCount: hosts.count,
                status: statusLabel, connected: route != nil, section: section,
                chooseSection: showDetail, showHosts: { showingHosts = true },
                pair: pair, showConversations: {
                    showDetail(.bots)
                    showConversations = true
                },
                choose: { bot in
                    preferences.selected[host.id] = bot.id
                    updateHome()
                    showDetail(.bots)
                }, pin: { preferences.togglePin($0.id, on: host.id) }
            )
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { sidebarFrame = $0 }
        } detail: {
            Group {
                if section != .bots, let status {
                    WorkspaceBrowser(section: section, service: service, paired: status,
                                     label: host.name, credential: host.credential)
                        .id(section)
                } else {
                    conversation
                }
            }
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { detailFrame = $0 }
        }
        .navigationSplitViewStyle(.balanced)
        .sheet(isPresented: $showConversations) {
            if let home { ConversationList(model: home).orcaSheet() }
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
                    .toolbar { OrcaCloseItem(title: "关闭") { showingTerminal = false } }
            }
            .orcaSheet()
        }
    }

    @ViewBuilder private var conversation: some View {
        if let home {
            BotChatView(
                model: home,
                sidebarHasActivity: pending && (horizontalSize == .compact || columns == .detailOnly),
                hostActions: { showingHosts = true }, pairHost: pair,
                openTerminal: { showingTerminal = true },
                pinned: preferences.pins(on: host.id).contains(home.bot.id),
                pin: { preferences.togglePin(home.bot.id, on: host.id) }
            )
            .id(home.bot.id)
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
                OrcaCloseItem(title: "关闭") { showingHosts = false }
                ToolbarItem(placement: .primaryAction) {
                    Button("设置", systemImage: "gearshape") { showingHosts = false; settings() }
                }
            }
        }
    }

    private func showDetail(_ next: WorkspaceSection) {
        section = next
        if horizontalSize == .regular && sidebarFrame.intersects(detailFrame) {
            columns = .detailOnly
        }
        compactColumn = .detail
    }

    private func updateHome() {
        guard let bot = current, let status else { home = nil; return }
        guard home?.bot.id != bot.id else { return }
        home = ConversationModel(service: service, host: host, bot: bot, capabilities: status.capabilities)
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
            updateHome()
            notice = nil
            if let facts = try? await service.sidebarActivityChecked(), !Task.isCancelled { activity = facts }
        } catch {
            guard !Task.isCancelled else { return }
            route = nil
            notice = error.localizedDescription
        }
    }
}
