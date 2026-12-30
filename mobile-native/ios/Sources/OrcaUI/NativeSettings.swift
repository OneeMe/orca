import SwiftUI
import OrcaCore
import OrcaTerminal
import OrcaTransport

struct NativeSettings: View {
    let hosts: [SavedHost]
    let selected: String?
    let pending: [String: Int]
    let pushStates: [String: PushSyncState]
    let paths: [String: HostPath]
    let notifications: NativeNotifications
    @Binding var pushPreference: String
    @AppStorage("orca.terminal.renderer") private var engine = TerminalEngine.swiftTerm
    @Environment(\.dismiss) private var dismiss
    let choose: (String) -> Void
    let retry: () -> Void
    let pair: () -> Void

    var body: some View {
        NavigationStack {
            WorkspaceScroll {
                Text("宿主").font(.headline)
                ForEach(hosts) { host in
                    Button { choose(host.id); dismiss() } label: {
                        WorkspaceRow(title: host.name, subtitle: hostSubtitle(host),
                                     icon: selected == host.id ? "checkmark.circle.fill" : "desktopcomputer")
                    }.buttonStyle(.plain)
                }
                Button("配对宿主", systemImage: "plus") { dismiss(); pair() }
                Text("终端").font(.headline).padding(.top, 8)
                Picker("渲染引擎", selection: $engine) {
                    ForEach(TerminalEngine.allCases, id: \.self) { Text($0.label).tag($0) }
                }.orcaCard()
                Text("推送").font(.headline).padding(.top, 8)
                VStack(alignment: .leading, spacing: 10) {
                    Text(notifications.permission)
                    if let problem = notifications.problem { Text(problem).foregroundStyle(OrcaTheme.muted) }
                    if let environment = notifications.environment { Text("APNs · \(environment.rawValue)").font(.caption) }
                    if !notifications.topic.isEmpty { Text(notifications.topic).font(.caption.monospaced()) }
                    if !notifications.expectedGateway.isEmpty {
                        Text(notifications.expectedGateway).font(.caption.monospaced()).textSelection(.enabled)
                    } else {
                        Text("网关由宿主配置").font(.caption).foregroundStyle(OrcaTheme.muted)
                    }
                    if pushPreference == "enabled" {
                        Button("重新注册", systemImage: "arrow.clockwise") {
                            Task { await notifications.enable(); retry() }
                        }
                        Button("关闭推送", role: .destructive) { pushPreference = "disabled"; notifications.disable(); retry() }
                    } else {
                        Button("启用推送", systemImage: "bell") {
                            pushPreference = "enabled"
                            Task { await notifications.enable(); retry() }
                        }
                    }
                }.orcaCard()
            }
            .navigationTitle("设置")
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } } }
        }
    }

    private func hostSubtitle(_ host: SavedHost) -> String {
        let push: String
        switch pushStates[host.id] {
        case .ready: push = "推送已注册"
        case .removed: push = "推送已解绑"
        case .unsupported: push = "宿主未开启推送"
        case let .failure(reason): push = "推送待重试 · " + reason
        case .superseded, nil: push = pushPreference == "enabled" ? "等候推送注册" : "已配对"
        }
        let connection = switch paths[host.id] {
        case .direct: "直连"
        case .relay: "Relay"
        case nil: "未连接"
        }
        if let count = pending[host.id], count > 0 { return connection + " · " + push + " · \(count) 项待决定" }
        return connection + " · " + push
    }
}
