import SwiftUI
import OrcaCore
import OrcaProtocol

struct AutomationBrowser: View {
    let endpoint: WorkspaceEndpoint
    let label: String
    @State private var entries: [WorkspaceAutomation]?
    @State private var error: String?
    @State private var creating = false
    @State private var retry = 0

    var body: some View {
        WorkspaceScroll {
            if let entries {
                Button("新建自动化", systemImage: "plus") { creating = true }
                    .buttonStyle(.borderedProminent)
                if entries.isEmpty { Text("此宿主没有自动化").foregroundStyle(OrcaTheme.muted) }
                ForEach(entries) { entry in
                    NavigationLink {
                        AutomationDetail(endpoint: endpoint, initial: entry, changed: { retry += 1 })
                    } label: {
                        WorkspaceRow(title: entry.name, subtitle: [entry.enabled ? "已启用" : "已暂停", entry.agent, entry.schedule].joined(separator: " · "),
                                     icon: entry.enabled ? "clock.arrow.circlepath" : "pause.circle")
                    }.buttonStyle(.plain)
                }
            } else { WorkspaceLoadState(error: error) { retry += 1 } }
        }
        .task(id: retry) { await load() }
        .refreshable { await load() }
        .sheet(isPresented: $creating) {
            AutomationEditor(endpoint: endpoint, existing: nil, saved: { _ in retry += 1 }).orcaSheet()
        }
    }

    private func load() async {
        do {
            let value = try await endpoint.automations()
            if !Task.isCancelled { entries = value; error = nil }
        } catch {
            if !Task.isCancelled { entries = nil; self.error = error.localizedDescription }
        }
    }
}

private struct AutomationDetail: View {
    let endpoint: WorkspaceEndpoint
    let initial: WorkspaceAutomation
    let changed: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var entry: WorkspaceAutomation?
    @State private var history: [AutomationRun] = []
    @State private var cursor: String?
    @State private var busy = false
    @State private var mutationsBlocked = false
    @State private var error: String?
    @State private var editing = false
    @State private var deleting = false
    @State private var retry = 0

    var body: some View {
        WorkspaceScroll {
            if let entry {
                VStack(alignment: .leading, spacing: 8) {
                    Text(entry.enabled ? "已启用" : "已暂停").foregroundStyle(entry.enabled ? OrcaTheme.blue : OrcaTheme.muted)
                    Text(entry.prompt).textSelection(.enabled)
                    Text([entry.agent, entry.schedule, entry.timezone].filter { !$0.isEmpty }.joined(separator: " · "))
                        .font(.caption.monospaced()).foregroundStyle(OrcaTheme.muted)
                    if entry.enabled, let next = entry.nextRun {
                        Text(next.formatted(date: .abbreviated, time: .shortened)).font(.caption)
                    }
                }.orcaCard()
                if entry.canManage {
                    ViewThatFits(in: .horizontal) {
                        HStack { actions(entry) }
                        VStack(alignment: .leading) { actions(entry) }
                    }.disabled(busy || mutationsBlocked)
                }
                Text("运行历史").font(.headline).padding(.top, 8)
                Text("重跑和取消运行请在 Orca Desktop 操作。").font(.footnote).foregroundStyle(OrcaTheme.muted)
                if history.isEmpty && !busy && error == nil { Text("没有运行记录").foregroundStyle(OrcaTheme.muted) }
                ForEach(history) { run in
                    DisclosureGroup {
                        VStack(alignment: .leading, spacing: 7) {
                            if let time = run.time { Text(time.formatted(date: .abbreviated, time: .shortened)) }
                            if let error = run.error, !error.isEmpty { Text(error).foregroundStyle(.orange) }
                            if let output = run.output, !output.isEmpty { Text(output).font(.system(.caption, design: .monospaced)).textSelection(.enabled) }
                            if run.limited { Text("仅显示部分运行输出。").foregroundStyle(OrcaTheme.muted) }
                        }.frame(maxWidth: .infinity, alignment: .leading).padding(.top, 6)
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(run.title).fontWeight(.medium)
                            Text([run.status, run.trigger].joined(separator: " · ")).font(.caption).foregroundStyle(OrcaTheme.muted)
                        }
                    }.orcaCard()
                }
                if let cursor { Button("加载更多运行") { Task { await more(entry, cursor: cursor) } }.disabled(busy) }
            }
            if entry == nil || error != nil { WorkspaceLoadState(error: error) { retry += 1 } }
            if busy { ProgressView() }
        }
        .navigationTitle(entry?.name ?? initial.name)
        .task(id: retry) { await reload() }
        .refreshable { await reload() }
        .sheet(isPresented: $editing) {
            if let entry {
                AutomationEditor(endpoint: endpoint, existing: entry, saved: { value in
                    self.entry = value
                    changed()
                    retry += 1
                }).orcaSheet()
            }
        }
        .confirmationDialog("删除自动化？", isPresented: $deleting, titleVisibility: .visible) {
            if let entry {
                Button("删除", role: .destructive) {
                    Task {
                        await perform {
                            try await endpoint.deleteAutomation(entry)
                            changed()
                            dismiss()
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder private func actions(_ entry: WorkspaceAutomation) -> some View {
        Button("编辑", systemImage: "pencil") { editing = true }.buttonStyle(.bordered)
        Button(entry.enabled ? "暂停" : "启用", systemImage: entry.enabled ? "pause" : "play") {
            Task {
                await perform {
                    self.entry = try await endpoint.updateAutomation(entry, fields: ["enabled": .bool(!entry.enabled)])
                    changed()
                }
            }
        }.buttonStyle(.bordered)
        Button("立即运行", systemImage: "bolt") {
            Task {
                await perform {
                    let run = try await endpoint.runAutomation(entry)
                    history.removeAll { $0.id == run.id }
                    history.insert(run, at: 0)
                    changed()
                }
            }
        }.buttonStyle(.bordered)
        Button("删除", systemImage: "trash", role: .destructive) { deleting = true }.buttonStyle(.bordered)
    }

    private func reload() async {
        await perform {
            let fresh = try await endpoint.automation(initial.id)
            entry = fresh
            (history, cursor) = try await endpoint.automationRuns(fresh)
            mutationsBlocked = false
        }
    }

    private func more(_ entry: WorkspaceAutomation, cursor: String) async {
        await perform {
            let (fresh, next) = try await endpoint.automationRuns(entry, cursor: cursor)
            let existing = Set(history.map(\.id))
            history += fresh.filter { !existing.contains($0.id) }
            self.cursor = next == cursor ? nil : next
        }
    }

    private func perform(_ action: () async throws -> Void) async {
        guard !busy else { return }
        busy = true
        error = nil
        defer { busy = false }
        do { try await action() }
        catch OrcaError.deliveryUnknown {
            mutationsBlocked = true
            error = String(localized: "宿主可能已收到操作。请先刷新并核对自动化和运行历史。")
        } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
    }
}

private struct AutomationEditor: View {
    let endpoint: WorkspaceEndpoint
    let existing: WorkspaceAutomation?
    let saved: (WorkspaceAutomation) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var draft: AutomationDraft
    @State private var enabled = true
    @State private var workspaces: [Workspace] = []
    @State private var target: String?
    @State private var busy = false
    @State private var uncertain = false
    @State private var error: String?

    init(endpoint: WorkspaceEndpoint, existing: WorkspaceAutomation?, saved: @escaping (WorkspaceAutomation) -> Void) {
        self.endpoint = endpoint
        self.existing = existing
        self.saved = saved
        _draft = State(initialValue: AutomationDraft(existing: existing))
    }

    var body: some View {
        NavigationStack {
            WorkspaceScroll {
                VStack(alignment: .leading, spacing: 12) {
                    TextField("名称", text: $draft.name)
                    Divider()
                    TextField("Agent（例如 codex 或 claude）", text: $draft.agent)
                    Divider()
                    if existing?.eventsOnly == true {
                        Text("此自动化包含事件触发。请在桌面调整触发规则。").font(.footnote).foregroundStyle(OrcaTheme.muted)
                    } else {
                        TextField("Cron 或 RRULE", text: $draft.schedule).font(.system(.body, design: .monospaced))
                    }
                }.orcaCard()
                VStack(alignment: .leading) {
                    Text("运行指令").font(.subheadline).foregroundStyle(OrcaTheme.muted)
                    TextEditor(text: $draft.prompt).scrollContentBackground(.hidden).frame(minHeight: 120)
                }.orcaCard()
                if existing == nil {
                    VStack(alignment: .leading, spacing: 10) {
                        Picker("运行工作区", selection: $target) {
                            Text("选择工作区").tag(String?.none)
                            ForEach(workspaces) { Text($0.name).tag(Optional($0.id)) }
                        }
                        Toggle("创建后启用", isOn: $enabled)
                    }.orcaCard()
                }
                if let error { Text(error).font(.footnote).foregroundStyle(.orange) }
            }
            .navigationTitle(existing == nil ? "新建自动化" : "编辑自动化")
            .toolbar {
                OrcaCloseItem(title: "关闭", disabled: busy) { dismiss() }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存", systemImage: "checkmark") { Task { await save() } }
                        .disabled(busy || uncertain || (existing == nil && target == nil))
                }
            }
            .task {
                guard existing == nil else { return }
                do {
                    let catalog = try await endpoint.catalog()
                    workspaces = catalog.workspaces.filter { $0.isOn(endpoint.selection) }
                    if workspaces.isEmpty { error = String(localized: "请先在此宿主创建一个工作区。") }
                } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
            }
        }
        .interactiveDismissDisabled(busy)
    }

    private func save() async {
        guard !busy && !uncertain else { return }
        busy = true
        error = nil
        defer { busy = false }
        do {
            let value: WorkspaceAutomation
            if let existing {
                value = try await endpoint.updateAutomation(existing, fields: draft.fields(comparedTo: existing))
            } else if let workspace = workspaces.first(where: { $0.id == target }) {
                value = try await endpoint.createAutomation(draft, workspace: workspace, enabled: enabled)
            } else { return }
            saved(value)
            dismiss()
        } catch OrcaError.deliveryUnknown {
            uncertain = true
            error = String(localized: "宿主可能已保存这次变更。请关闭编辑器，刷新列表后确认结果。")
        } catch { self.error = error.localizedDescription }
    }
}
