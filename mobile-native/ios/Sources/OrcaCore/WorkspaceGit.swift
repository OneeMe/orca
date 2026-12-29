import Foundation
import OrcaProtocol

public struct GitChange: Identifiable, Sendable {
    public let path: String
    public let status: String
    public let area: String?
    public let oldPath: String?
    public var id: [String] { [path, area ?? "", oldPath ?? ""] }

    init?(_ raw: JSON) {
        guard let path = raw["path"].string, let status = raw["status"].string else { return nil }
        self.path = path
        self.status = status
        area = raw["area"].string
        oldPath = raw["oldPath"].string
    }
}

public enum GitComparison: Sendable {
    case workingTree, branch(String), commit(String)
}

public struct GitChanges: Sendable {
    public let files: [GitChange]
    public let notice: String?
    let diffMethod: WorkspaceMethod
    let context: [String: JSON]

    public init(reply: JSON, comparison: GitComparison) throws {
        var note = reply["readError"].string
        let summary = reply["summary"]
        switch comparison {
        case .workingTree:
            diffMethod = .diff
            context = [:]
        case .branch:
            diffMethod = .branchDiff
            if summary["status"] == .string("ready"),
               let head = summary["headOid"].string, let mergeBase = summary["mergeBase"].string {
                var compare: [String: JSON] = ["headOid": .string(head), "mergeBase": .string(mergeBase)]
                for key in ["baseRef", "baseOid"] { if let value = summary[key].string { compare[key] = .string(value) } }
                context = ["compare": .object(compare)]
            } else {
                throw OrcaError.incompatible(summary["errorMessage"].string ?? "宿主无法比较此分支。")
            }
        case .commit:
            diffMethod = .commitDiff
            guard summary["status"] == .string("ready"), let oid = summary["commitOid"].string else {
                throw OrcaError.incompatible(summary["errorMessage"].string ?? "宿主无法比较此提交。")
            }
            context = ["commitOid": .string(oid), "parentOid": summary["parentOid"]]
        }
        var seen = Set<[String]>()
        let rows = try workspaceRows(reply, "entries")
        files = rows.prefix(500).compactMap(GitChange.init).filter { seen.insert($0.id).inserted }
        if rows.count > 500 || reply["didHitLimit"].bool == true { note = "变更列表已达到预览上限。" }
        notice = note
    }

    public func arguments(for file: GitChange) -> [String: JSON] {
        var args = context
        args["filePath"] = .string(file.path)
        if let old = file.oldPath { args["oldPath"] = .string(old) }
        if diffMethod == .diff { args["staged"] = .bool(file.area == "staged") }
        return args
    }
}

public struct GitTextDiff: Sendable {
    public struct Line: Identifiable, Sendable {
        public enum Kind: Sendable, Equatable { case context, addition, deletion }
        public let id: Int
        public let kind: Kind
        public let text: String
    }
    public let lines: [Line]
    public let binary: Bool
    public let limited: Bool

    public init(reply: JSON) throws {
        let diff = reply["symlinkDiff"].object == nil ? reply : reply["symlinkDiff"]
        if diff["kind"] == .string("binary") || diff["originalIsBinary"].bool == true || diff["modifiedIsBinary"].bool == true {
            self.init(limited: diff["tooLarge"].bool == true || diff["tooLargeForConnection"].bool == true,
                      binary: diff["tooLarge"].bool != true && diff["tooLargeForConnection"].bool != true)
            return
        }
        guard let before = diff["originalContent"].string, let after = diff["modifiedContent"].string else {
            throw OrcaError.malformed("宿主返回了无效的文本 Diff。")
        }
        guard diff["largeDiffRenderLimit"] == .null, before.utf8.count + after.utf8.count <= 192 * 1024 else {
            self.init(limited: true)
            return
        }
        let old = Self.split(before), new = Self.split(after)
        guard old.count <= 650, new.count <= 650 else {
            self.init(limited: true)
            return
        }
        let edits = new.difference(from: old)
        let removed = Set(edits.removals.map { change -> Int in if case let .remove(at, _, _) = change { at } else { -1 } })
        let added = Set(edits.insertions.map { change -> Int in if case let .insert(at, _, _) = change { at } else { -1 } })
        var result: [Line] = []
        var i = 0, j = 0
        while i < old.count || j < new.count {
            if i < old.count, removed.contains(i) {
                result.append(Line(id: result.count, kind: .deletion, text: old[i]))
                i += 1
            } else if j < new.count, added.contains(j) {
                result.append(Line(id: result.count, kind: .addition, text: new[j]))
                j += 1
            } else if i < old.count, j < new.count {
                result.append(Line(id: result.count, kind: .context, text: new[j]))
                i += 1
                j += 1
            } else {
                break
            }
        }
        self.init(limited: false, lines: result)
    }

    public init(limited: Bool, binary: Bool = false, lines: [Line] = []) {
        self.limited = limited
        self.binary = binary
        self.lines = lines
    }

    private static func split(_ text: String) -> [String] {
        guard !text.isEmpty else { return [] }
        var lines = text.components(separatedBy: "\n")
        if text.hasSuffix("\n") { lines.removeLast() }
        else { lines[lines.count - 1] += " ⏎缺失" }
        return lines
    }
}

public extension WorkspaceEndpoint {
    func changes(_ workspace: Workspace, host: HostStatus, comparison: GitComparison) async throws -> GitChanges {
        try requireGit(workspace, host)
        let reply: JSON
        switch comparison {
        case .workingTree:
            reply = try await workspaceCall(.gitStatus, workspace: workspace, ["includeIgnored": .bool(false)])
        case let .branch(ref):
            reply = try await workspaceCall(.branchCompare, workspace: workspace, ["baseRef": .string(ref)])
        case let .commit(oid):
            guard oid.range(of: #"^(?:[0-9a-fA-F]{40}|[0-9a-fA-F]{64})$"#, options: .regularExpression) != nil else {
                throw OrcaError.malformed("请输入完整的 40 位或 64 位提交哈希。")
            }
            reply = try await workspaceCall(.commitCompare, workspace: workspace, ["commitId": .string(oid)])
        }
        return try GitChanges(reply: reply, comparison: comparison)
    }

    func diff(_ workspace: Workspace, host: HostStatus, changes: GitChanges, file: GitChange) async throws -> GitTextDiff {
        try requireGit(workspace, host)
        do {
            return try await GitTextDiff(reply: workspaceCall(changes.diffMethod, workspace: workspace, changes.arguments(for: file)))
        } catch let OrcaError.refused(code, message) where code == "diff_too_large" || message == "diff_too_large" {
            return GitTextDiff(limited: true)
        }
    }

    private func requireGit(_ workspace: Workspace, _ host: HostStatus) throws {
        guard WorkspaceRouting.allowsGit(workspace.kind, hostCapabilities: host.capabilities) else {
            throw OrcaError.incompatible("此工作区或执行宿主未提供 Git 视图。")
        }
    }
}
