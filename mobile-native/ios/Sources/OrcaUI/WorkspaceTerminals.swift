import SwiftUI
import OrcaCore
import OrcaProtocol
import OrcaTerminal

struct WorkspaceTerminals: View {
    let service: TerminalService
    var workspace: Workspace?
    var transcript: OrcaService?
    @State private var entries: [TerminalRecord]?
    @State private var error: String?
    @State private var revision = 0
    @State private var created: TerminalRecord?
    @State private var creating = false
    @State private var requestID = UUID().uuidString.lowercased()
    @State private var creationUnknown = false

    var body: some View {
        WorkspaceScroll {
            if let workspace, entries != nil {
                Button(creationUnknown ? "确认上次新建" : "新建终端", systemImage: "plus") {
                    Task { await create(workspace) }
                }
                .buttonStyle(.borderedProminent)
                .disabled(creating)
            }
            if let entries {
                if entries.isEmpty { Text("没有终端").foregroundStyle(OrcaTheme.muted) }
                ForEach(entries) { item in
                    NavigationLink(value: item) {
                        WorkspaceRow(title: item.title, subtitle: item.workspacePath, icon: "terminal")
                    }
                    .buttonStyle(.plain)
                }
            }
            if entries == nil || error != nil {
                WorkspaceLoadState(error: error) { revision += 1 }
            }
            if let transcript {
                NavigationLink { TerminalTranscriptScreen(service: transcript) } label: {
                    WorkspaceRow(title: String(localized: "只读会话记录"), icon: "text.alignleft")
                }.buttonStyle(.plain)
            }
        }
        .navigationTitle("终端")
        .navigationDestination(for: TerminalRecord.self) { InteractiveTerminal(service: service, terminal: $0) }
        .navigationDestination(item: $created) { InteractiveTerminal(service: service, terminal: $0) }
        .task(id: revision) { await refresh() }
        .refreshable { await refresh() }
    }

    private func refresh() async {
        do {
            let latest = try await service.list(workspace)
            if !Task.isCancelled { entries = latest; error = nil }
        } catch {
            if !Task.isCancelled { self.error = error.localizedDescription }
        }
    }

    private func create(_ workspace: Workspace) async {
        guard !creating else { return }
        creating = true
        defer { creating = false }
        do {
            let item = try await service.create(workspace, requestID: requestID, reconcile: creationUnknown)
            requestID = UUID().uuidString.lowercased()
            creationUnknown = false
            if entries?.contains(where: { $0.id == item.id }) == false { entries?.insert(item, at: 0) }
            error = nil
            created = item
        } catch OrcaError.deliveryUnknown {
            creationUnknown = true
            error = String(localized: "宿主可能已创建终端。可以用同一请求确认结果。")
        } catch {
            self.error = error.localizedDescription
        }
    }
}
