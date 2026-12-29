import SwiftUI
import OrcaCore
import OrcaProtocol
import OrcaTransport

enum WorkspaceSection: String, CaseIterable, Identifiable {
    case bots, workspaces, automations
    var id: Self { self }
    var label: LocalizedStringKey {
        switch self { case .bots: "Bot"; case .workspaces: "工作区"; case .automations: "自动化" }
    }
    var icon: String {
        switch self { case .bots: "bubble.left"; case .workspaces: "folder"; case .automations: "clock.arrow.circlepath" }
    }
}

struct WorkspaceBrowser: View {
    let section: WorkspaceSection
    let service: OrcaService
    let paired: HostStatus
    let label: String
    let credential: DeviceCredential
    var openSidebar: (() -> Void)?
    @State private var hosts: [ExecutionHost] = []
    @State private var selectedHost: String?
    @State private var discoveryError: String?
    @State private var retry = 0

    var body: some View {
        NavigationStack {
            Group {
                if section == .automations {
                    AutomationBrowser(endpoint: endpoint, label: hostLabel)
                } else {
                    WorkspaceDirectory(endpoint: endpoint, paired: paired, label: hostLabel, credential: credential)
                }
            }
            .id(selectedHost)
            .safeAreaInset(edge: .top, spacing: 0) {
                VStack(alignment: .leading, spacing: 8) {
                    Menu {
                        Button(label, systemImage: selectedHost == nil ? "checkmark" : "desktopcomputer") { selectedHost = nil }
                        ForEach(hosts) { host in
                            Button(host.ready ? host.label : "\(host.label)（不可用）",
                                   systemImage: selectedHost == host.id ? "checkmark" : "server.rack") { selectedHost = host.id }
                                .disabled(!host.ready)
                        }
                        Button("刷新宿主", systemImage: "arrow.clockwise") { retry += 1 }
                    } label: {
                        Label(hostLabel, systemImage: "server.rack")
                            .font(.subheadline.weight(.medium))
                            .padding(.horizontal, 12).padding(.vertical, 8).orcaGlass(Capsule())
                    }
                    if let discoveryError { Text(discoveryError).font(.caption).foregroundStyle(OrcaTheme.muted) }
                }
                .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 16).padding(.bottom, 6)
                .background(OrcaTheme.canvas)
            }
            .navigationTitle(section.label)
            .toolbar {
                if let openSidebar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("打开侧栏", systemImage: "sidebar.left", action: openSidebar).labelStyle(.iconOnly)
                    }
                }
            }
        }
        .task(id: retry) {
            do {
                hosts = try await endpoint.hosts()
                discoveryError = nil
            } catch {
                if !Task.isCancelled { discoveryError = error.localizedDescription }
            }
        }
    }

    private var hostLabel: String { hosts.first { $0.id == selectedHost }?.label ?? selectedHost ?? label }
    private var endpoint: WorkspaceEndpoint {
        WorkspaceEndpoint(rpc: service.rpc, routing: WorkspaceRouting(capabilities: paired.capabilities, hosts: hosts), selection: selectedHost)
    }
}

struct WorkspaceDirectory: View {
    let endpoint: WorkspaceEndpoint
    let paired: HostStatus
    let label: String
    let credential: DeviceCredential
    @State private var inventory: WorkspaceCatalog?
    @State private var status: HostStatus?
    @State private var error: String?
    @State private var query = ""
    @State private var retry = 0

    var body: some View {
        WorkspaceScroll {
            if inventory == nil { WorkspaceLoadState(error: error) { retry += 1 } }
            if let inventory {
                if inventory.possiblyLimited { Text("宿主目录达到列表上限。").foregroundStyle(OrcaTheme.muted) }
                let visible = inventory.workspaces.filter {
                    query.isEmpty || [$0.name, $0.branch, $0.path].contains { $0.localizedCaseInsensitiveContains(query) }
                }
                ForEach(projects(inventory)) { repo in
                    let items = visible.filter { $0.repoID == repo.id && $0.isOn(endpoint.selection) }
                    if !items.isEmpty {
                        Text(repo.name).font(.headline).padding(.top, 6)
                        ForEach(items, id: \.catalogID) { row($0) }
                    }
                }
                ForEach(visible.filter { workspace in !inventory.repos.contains { $0.id == workspace.repoID } && workspace.isOn(endpoint.selection) }, id: \.catalogID) {
                    row($0)
                }
                let unavailable = visible.filter { !$0.isOn(endpoint.selection) }
                if !unavailable.isEmpty {
                    Text("其他执行宿主").font(.headline)
                    ForEach(unavailable, id: \.catalogID) { item in
                        WorkspaceRow(title: item.name, subtitle: item.owner, icon: "server.rack")
                    }
                    Text("请在顶部选择对应的在线宿主。").font(.footnote).foregroundStyle(OrcaTheme.muted)
                }
                if visible.isEmpty { Text(query.isEmpty ? "没有工作区" : "没有匹配的工作区").foregroundStyle(OrcaTheme.muted) }
            }
        }
        .searchable(text: $query, prompt: "搜索工作区")
        .task(id: retry) { await load() }
        .refreshable { await load() }
    }

    private func projects(_ catalog: WorkspaceCatalog) -> [WorkspaceRepo] {
        var seen = Set<String>()
        return catalog.repos.filter { seen.insert($0.id).inserted }
    }

    private func row(_ item: Workspace) -> some View {
        let type = item.kind == .git ? String(localized: "Git 工作区") : item.kind == .folder ? String(localized: "文件夹") : String(localized: "工作区")
        let subtitle = [type, item.branch.isEmpty ? nil : item.branch,
                        item.activeAgents > 0 ? String(localized: "\(item.activeAgents) 个活跃 Agent") : nil].compactMap { $0 }.joined(separator: " · ")
        return NavigationLink {
            WorkspaceDetail(endpoint: endpoint, host: status ?? paired, workspace: item, label: label, credential: credential)
        } label: { WorkspaceRow(title: item.name, subtitle: subtitle, icon: item.kind == .git ? "point.3.connected.trianglepath.dotted" : "folder") }
        .buttonStyle(.plain)
    }

    private func load() async {
        do {
            error = nil
            status = endpoint.selection == nil ? paired : try await HostStatus(endpoint.call(.status))
            inventory = try await endpoint.catalog()
        } catch {
            if !Task.isCancelled { self.error = error.localizedDescription; inventory = nil }
        }
    }
}

private struct WorkspaceDetail: View {
    let endpoint: WorkspaceEndpoint
    let host: HostStatus
    let workspace: Workspace
    let label: String
    let credential: DeviceCredential

    var body: some View {
        WorkspaceScroll {
            VStack(alignment: .leading, spacing: 7) {
                Text(label).font(.headline)
                if !workspace.branch.isEmpty { Text(workspace.branch).font(.subheadline.monospaced()) }
                Text(workspace.path).font(.caption.monospaced()).foregroundStyle(OrcaTheme.muted).textSelection(.enabled)
                if workspace.activeAgents > 0 { Text("\(workspace.activeAgents) 个活跃 Agent").foregroundStyle(OrcaTheme.blue) }
            }.orcaCard()
            NavigationLink { WorkspaceFileBrowser(endpoint: endpoint, workspace: workspace) } label: {
                WorkspaceRow(title: String(localized: "文件"), icon: "folder")
            }.buttonStyle(.plain)
            if WorkspaceRouting.allowsGit(workspace.kind, hostCapabilities: host.capabilities) {
                NavigationLink { WorkspaceGitBrowser(endpoint: endpoint, workspace: workspace, host: host) } label: {
                    WorkspaceRow(title: String(localized: "Git 变更"), icon: "point.3.connected.trianglepath.dotted")
                }.buttonStyle(.plain)
            }
            NavigationLink {
                WorkspaceTerminals(service: TerminalService(endpoint: endpoint, credential: credential), workspace: workspace)
            } label: {
                WorkspaceRow(title: String(localized: "交互式终端"), icon: "terminal")
            }.buttonStyle(.plain)
            NavigationLink { WorkspaceSessions(endpoint: endpoint, workspace: workspace) } label: {
                WorkspaceRow(title: String(localized: "关联会话"), icon: "bubble.left.and.bubble.right")
            }.buttonStyle(.plain)
        }
        .navigationTitle(workspace.name)
    }
}

private struct WorkspaceSessions: View {
    let endpoint: WorkspaceEndpoint
    let workspace: Workspace
    @State private var tabs: [WorkspaceTab]?
    @State private var error: String?
    @State private var retry = 0

    var body: some View {
        WorkspaceScroll {
            if let tabs {
                if tabs.isEmpty { Text("没有关联会话").foregroundStyle(OrcaTheme.muted) }
                ForEach(tabs) { tab in
                    if let session = tab.sessionID {
                        NavigationLink {
                            WorkspaceSessionHistory(endpoint: endpoint, tab: tab, session: session)
                        } label: { WorkspaceRow(title: tab.title, subtitle: tab.agent, icon: "bubble.left") }
                            .buttonStyle(.plain)
                    } else {
                        WorkspaceRow(title: tab.title, subtitle: String(localized: "终端"), icon: "terminal")
                    }
                }
            } else { WorkspaceLoadState(error: error) { retry += 1 } }
        }
        .navigationTitle("关联会话")
        .task(id: retry) {
            error = nil
            do { tabs = try await endpoint.tabs(workspace) }
            catch { if !Task.isCancelled { self.error = error.localizedDescription } }
        }
    }
}

private struct WorkspaceSessionHistory: View {
    let endpoint: WorkspaceEndpoint
    let tab: WorkspaceTab
    let session: String
    @State private var items: [JournalRow]?
    @State private var error: String?
    @State private var retry = 0

    var body: some View {
        WorkspaceScroll {
            if let items {
                if items.isEmpty { Text("没有可显示的消息").foregroundStyle(OrcaTheme.muted) }
                ForEach(items) { row in
                    let blocks = row.body["blocks"].array?.compactMap { $0["text"].string }.joined(separator: "\n")
                    if let text = blocks ?? row.body["text"].string, !text.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(row.body["role"].string ?? tab.agent ?? tab.title).font(.caption).foregroundStyle(OrcaTheme.muted)
                            Text(text).textSelection(.enabled)
                        }.orcaCard()
                    }
                }
            } else { WorkspaceLoadState(error: error) { retry += 1 } }
        }
        .navigationTitle(tab.title)
        .task(id: retry) {
            error = nil
            do { items = try await endpoint.history(session) }
            catch { if !Task.isCancelled { self.error = error.localizedDescription } }
        }
    }
}

struct WorkspaceScroll<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 10) { content }
                .padding(16).frame(maxWidth: 850).frame(maxWidth: .infinity, alignment: .center)
        }
        .background(OrcaTheme.canvas)
        .scrollDismissesKeyboard(.interactively)
    }
}

struct WorkspaceRow: View {
    let title: String
    var subtitle: String?
    let icon: String

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: icon).foregroundStyle(OrcaTheme.blue).frame(width: 25)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).fontWeight(.medium)
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle).font(.caption).foregroundStyle(OrcaTheme.muted)
                }
            }
            Spacer(minLength: 0)
        }.orcaCard()
    }
}

struct WorkspaceLoadState: View {
    let error: String?
    let retry: () -> Void
    var body: some View {
        if let error {
            VStack(alignment: .leading, spacing: 8) {
                Text(error).foregroundStyle(OrcaTheme.muted)
                Button("重试", systemImage: "arrow.clockwise", action: retry).buttonStyle(.bordered)
            }.orcaCard()
        } else { ProgressView().frame(maxWidth: .infinity, minHeight: 70) }
    }
}
