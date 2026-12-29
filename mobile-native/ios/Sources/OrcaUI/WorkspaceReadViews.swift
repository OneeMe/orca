import SwiftUI
import OrcaCore

struct WorkspaceFileBrowser: View {
    let endpoint: WorkspaceEndpoint
    let workspace: Workspace
    @State private var path: [String] = []
    @State private var entries: [DirectoryEntry] = []
    @State private var next: DirectoryEntry?
    @State private var loaded = false
    @State private var limited = false
    @State private var busy = false
    @State private var error: String?
    @State private var revision = 0

    var body: some View {
        WorkspaceScroll {
            ScrollView(.horizontal) {
                HStack {
                    Button(workspace.name, systemImage: "house") { navigate([]) }
                    ForEach(path.indices, id: \.self) { index in
                        Image(systemName: "chevron.right").font(.caption2).foregroundStyle(OrcaTheme.muted)
                        Button(path[index]) { navigate(Array(path.prefix(index + 1))) }
                    }
                }
                .font(.caption.weight(.medium))
            }.scrollIndicators(.hidden)
            if let error { WorkspaceLoadState(error: error) { reload() } }
            if busy && !loaded { ProgressView().frame(maxWidth: .infinity) }
            if loaded && entries.isEmpty && error == nil { Text("空目录").foregroundStyle(OrcaTheme.muted) }
            ForEach(entries) { item in
                if item.symlink {
                    WorkspaceRow(title: item.name, subtitle: String(localized: "符号链接"), icon: "link")
                } else if item.directory {
                    Button { navigate(path + [item.name]) } label: {
                        WorkspaceRow(title: item.name, icon: "folder")
                    }.buttonStyle(.plain)
                } else {
                    NavigationLink {
                        WorkspaceFilePreview(endpoint: endpoint, workspace: workspace, path: path + [item.name])
                    } label: { WorkspaceRow(title: item.name, icon: "doc.text") }.buttonStyle(.plain)
                }
            }
            if limited { Text("目录预览已达到上限。").foregroundStyle(OrcaTheme.muted) }
            if let next { Button("加载更多") { Task { await load(after: next) } }.disabled(busy) }
        }
        .navigationTitle("文件")
        .task(id: revision) { await load(after: nil) }
    }

    private func reload() { navigate(path) }

    private func navigate(_ selection: [String]) {
        path = selection
        entries = []
        next = nil
        loaded = false
        limited = false
        busy = false
        error = nil
        revision += 1
    }

    private func load(after: DirectoryEntry?) async {
        guard !busy else { return }
        let stamp = revision
        busy = true
        defer { if stamp == revision { busy = false } }
        do {
            let result = try await endpoint.directory(workspace, path: path, after: after)
            guard !Task.isCancelled, stamp == revision else { return }
            var seen = Set(entries.map(\.id))
            entries += result.entries.filter { seen.insert($0.id).inserted }
            next = result.next?.id == after?.id ? nil : result.next
            limited = result.limited
            loaded = true
            error = nil
        } catch {
            if !Task.isCancelled && stamp == revision { self.error = error.localizedDescription }
        }
    }
}

private struct WorkspaceFilePreview: View {
    let endpoint: WorkspaceEndpoint
    let workspace: Workspace
    let path: [String]
    @State private var preview: FileText?
    @State private var error: String?
    @State private var busy = false
    @State private var retry = 0

    var body: some View {
        WorkspaceScroll {
            if let preview {
                switch preview.state {
                case .binary: Text("此文件为二进制或不是 UTF-8 文本。").orcaCard()
                case .complete, .limited, .more:
                    Text(preview.text.isEmpty ? String(localized: "空文件") : preview.text)
                        .font(.system(.callout, design: .monospaced))
                        .textSelection(.enabled)
                        .orcaCard()
                    if preview.state == .limited { Text("已显示预览上限内的文本。").foregroundStyle(OrcaTheme.muted) }
                    if preview.state == .more && error == nil {
                        Button("读取下一块") { Task { await load(current: preview) } }.buttonStyle(.bordered).disabled(busy)
                    }
                }
            }
            if preview == nil || error != nil { WorkspaceLoadState(error: error) { retry += 1 } }
        }
        .navigationTitle(path.last ?? "")
        .task(id: retry) { await load(current: nil) }
    }

    private func load(current: FileText?) async {
        guard !busy else { return }
        busy = true
        error = nil
        defer { busy = false }
        do {
            let value: FileText
            if let current { value = try await endpoint.moreFile(workspace, path: path, current: current) }
            else { value = try await endpoint.openFile(workspace, path: path) }
            if !Task.isCancelled { preview = value }
        } catch {
            if !Task.isCancelled { self.error = error.localizedDescription }
        }
    }
}

struct WorkspaceGitBrowser: View {
    private enum Mode: String, CaseIterable, Identifiable {
        case working, branch, commit
        var id: Self { self }
        var label: LocalizedStringKey {
            switch self { case .working: "工作区"; case .branch: "分支"; case .commit: "提交" }
        }
    }

    let endpoint: WorkspaceEndpoint
    let workspace: Workspace
    let host: HostStatus
    @State private var mode = Mode.working
    @State private var reference = ""
    @State private var comparison = GitComparison.workingTree
    @State private var revision = 0
    @State private var changes: GitChanges?
    @State private var error: String?
    @State private var waitingForRef = false

    var body: some View {
        WorkspaceScroll {
            Picker("比较范围", selection: $mode) {
                ForEach(Mode.allCases) { entry in Text(entry.label).tag(entry) }
            }.pickerStyle(.segmented)
            .onChange(of: mode) { _, value in
                reference = ""
                if value == .working { request(.workingTree) }
                else { waitingForRef = true; changes = nil; error = nil }
            }
            if mode != .working {
                HStack {
                    TextField(mode == .branch ? "基准分支，例如 origin/main" : "完整提交哈希", text: $reference).font(.callout.monospaced())
                    Button("比较") {
                        let ref = reference.trimmingCharacters(in: .whitespacesAndNewlines)
                        request(mode == .branch ? .branch(ref) : .commit(ref))
                    }.buttonStyle(.borderedProminent).disabled(reference.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }.orcaCard()
            }
            if !waitingForRef {
                if let changes {
                    if let notice = changes.notice { Text(notice).foregroundStyle(OrcaTheme.muted) }
                    if changes.files.isEmpty { Text("没有变更").foregroundStyle(OrcaTheme.muted) }
                    ForEach(changes.files) { file in
                        DisclosureGroup {
                            WorkspaceDiffPreview(endpoint: endpoint, workspace: workspace, host: host, changes: changes, file: file)
                        } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(file.path).fontWeight(.medium)
                                Text([file.status, file.area, file.oldPath].compactMap { $0 }.joined(separator: " · "))
                                    .font(.caption).foregroundStyle(OrcaTheme.muted)
                            }
                        }.orcaCard()
                    }
                    .id(revision)
                } else { WorkspaceLoadState(error: error) { request(comparison) } }
            }
        }
        .navigationTitle("Git 变更")
        .task(id: revision) {
            do {
                let loaded = try await endpoint.changes(workspace, host: host, comparison: comparison)
                if !Task.isCancelled && !waitingForRef { changes = loaded }
            } catch {
                if !Task.isCancelled && !waitingForRef { self.error = error.localizedDescription }
            }
        }
    }

    private func request(_ input: GitComparison) {
        comparison = input
        waitingForRef = false
        error = nil
        changes = nil
        revision += 1
    }
}

private struct WorkspaceDiffPreview: View {
    let endpoint: WorkspaceEndpoint
    let workspace: Workspace
    let host: HostStatus
    let changes: GitChanges
    let file: GitChange
    @State private var diff: GitTextDiff?
    @State private var error: String?
    @State private var retry = 0

    var body: some View {
        Group {
            if let diff {
                if diff.limited { Text("Diff 超出安全预览上限，请在桌面查看完整内容。").foregroundStyle(OrcaTheme.muted) }
                else if diff.binary { Text("二进制文件变更").foregroundStyle(OrcaTheme.muted) }
                else if !diff.lines.contains(where: { $0.kind != .context }) {
                    Text("文件文本无变化。").foregroundStyle(OrcaTheme.muted)
                } else {
                    ScrollView(.horizontal) {
                        VStack(alignment: .leading, spacing: 0) {
                            ForEach(diff.lines) { line in
                                Text((line.kind == .addition ? "+" : line.kind == .deletion ? "−" : " ") + " " + line.text)
                                    .font(.system(.caption, design: .monospaced))
                                    .foregroundStyle(line.kind == .addition ? Color.green : line.kind == .deletion ? Color.red : OrcaTheme.ink)
                                    .padding(.vertical, 2)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .background(line.kind == .addition ? Color.green.opacity(0.10) : line.kind == .deletion ? Color.red.opacity(0.10) : .clear)
                            }
                        }.fixedSize(horizontal: true, vertical: false).textSelection(.enabled)
                    }
                }
            } else { WorkspaceLoadState(error: error) { retry += 1 } }
        }
        .padding(.top, 9)
        .task(id: retry) {
            guard diff == nil else { return }
            error = nil
            do { diff = try await endpoint.diff(workspace, host: host, changes: changes, file: file) }
            catch { if !Task.isCancelled { self.error = error.localizedDescription } }
        }
    }
}
