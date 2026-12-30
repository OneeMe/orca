import SwiftUI
import OrcaCore
import OrcaProtocol
import OrcaTransport
import OrcaTerminal

struct OpenNotificationView: View {
    let target: OpenedDestination
    let host: SavedHost
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Group {
                switch target {
                case .host:
                    EmptyView()
                case let .chat(bot, session, provider, approval, service):
                    NotificationChat(service: service, host: host, bot: bot, session: session, provider: provider, approval: approval)
                case let .item(item, service, capabilities):
                    ItemDecisionSheet(service: service, item: item, capabilities: capabilities)
                case let .terminal(record, service):
                    InteractiveTerminal(service: service, terminal: record)
                case let .terminals(service, workspace):
                    WorkspaceTerminals(service: service, workspace: workspace)
                }
            }
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } } }
        }
    }
}

private struct NotificationChat: View {
    let service: OrcaService
    let host: SavedHost
    let bot: Bot
    let session: String?
    let provider: AgentProvider?
    let approval: String?
    @Environment(\.orcaRecovery) private var recovery
    @State private var status: HostStatus?
    @State private var failure: String?

    var body: some View {
        Group {
            if let status {
                BotChatView(service: service, host: host, bot: bot, capabilities: status.capabilities,
                            session: session, provider: provider, approvalTarget: approval)
            } else {
                WorkspaceScroll { WorkspaceLoadState(error: failure) { Task { await load() } } }
            }
        }
        .task(id: recovery) { if recovery.active && status == nil { await load() } }
    }

    private func load() async {
        do { status = try await service.status(); failure = nil }
        catch { if !Task.isCancelled { failure = error.localizedDescription } }
    }
}
