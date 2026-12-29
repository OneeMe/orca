import Foundation
import OrcaProtocol

public enum WorkspaceKind: Sendable, Equatable { case git, folder, unknown }

public struct WorkspaceRepo: Identifiable, Sendable {
    public let id: String
    public let name: String
    public let kind: WorkspaceKind
    let owner: String?

    init?(_ row: JSON) {
        guard let id = row["id"].string, let name = row["displayName"].string else { return nil }
        self.id = id
        self.name = name
        switch row["kind"] {
        case .string("folder"): kind = .folder
        case .string("git"), .null: kind = .git
        default: kind = .unknown
        }
        owner = row["executionHostId"].string ?? row["connectionId"].string.map { "ssh:" + $0 }
    }
}

public struct Workspace: Identifiable, Sendable {
    public let id: String
    public let repoID: String
    public let name: String
    public let branch: String
    public let path: String
    public let kind: WorkspaceKind
    public let owner: String?
    public let activeAgents: Int
    public let activity: String?
    public var catalogID: [String] { [owner ?? "local", id] }
    public var selector: JSON { .string("id:" + id) }

    init?(_ row: JSON, repo: WorkspaceRepo?) {
        guard let id = (row["worktreeId"].string ?? row["id"].string),
              let repoID = row["repoId"].string, let path = row["path"].string else { return nil }
        self.id = id
        self.repoID = repoID
        self.path = path
        name = row["displayName"].string ?? (path as NSString).lastPathComponent
        branch = (row["branch"].string ?? "").replacingOccurrences(of: "^refs/heads/", with: "", options: .regularExpression)
        if row["workspaceKind"] == .string("folder-workspace") || repo?.kind == .folder {
            kind = .folder
        } else if row["workspaceKind"] == .string("git") || (row["workspaceKind"] == .null && repo?.kind == .git) {
            kind = .git
        } else {
            kind = .unknown
        }
        let reportedOwner = row["hostId"].string
        owner = reportedOwner == nil || reportedOwner == "local" ? repo?.owner ?? reportedOwner : reportedOwner
        activeAgents = row["agents"].array?.filter {
            ["working", "waiting", "blocked"].contains($0["state"].string ?? "")
        }.count ?? 0
        activity = row["sidebarStatus"].string ?? row["status"].string ?? row["workspaceStatus"].string
    }

    public func isOn(_ selection: String?) -> Bool {
        switch owner {
        case nil, "local": true
        default: owner == selection
        }
    }
}

public struct WorkspaceCatalog: Sendable {
    public let repos: [WorkspaceRepo]
    public let workspaces: [Workspace]
    public let possiblyLimited: Bool

    public init(repos: JSON, processes: JSON, worktrees: JSON?) throws {
        self.repos = try workspaceRows(repos, "repos").compactMap(WorkspaceRepo.init)
        let repoRows = self.repos
        let active = try workspaceRows(processes, "worktrees")
        let managed = try worktrees.map { try workspaceRows($0, "worktrees") } ?? []
        var seen: Set<[String]> = []
        workspaces = (active + managed).compactMap { row in
            let candidates = repoRows.filter { $0.id == row["repoId"].string }
            let repo = candidates.first { $0.owner == row["hostId"].string }
                ?? (candidates.count == 1 ? candidates.first : nil)
            guard let workspace = Workspace(row, repo: repo),
                  seen.insert(workspace.catalogID).inserted,
                  row["isArchived"].bool != true, row["removing"].bool != true else { return nil }
            return workspace
        }
        possiblyLimited = processes["truncated"].bool == true || worktrees?["truncated"].bool == true
    }
}

public extension WorkspaceEndpoint {
    func catalog() async throws -> WorkspaceCatalog {
        let repos = try await call(.repos, ["deferInlineIcons": .bool(true)])
        let processes = try await call(.processes, ["limit": .integer(250), "supportsWorktreeVisibilitySourceDefaults": .bool(true)])
        let managed = try await call(.worktrees, ["limit": .integer(250)])
        return try WorkspaceCatalog(repos: repos, processes: processes, worktrees: managed)
    }

    func workspaceCall(_ method: WorkspaceMethod, workspace: Workspace, _ fields: [String: JSON] = [:]) async throws -> JSON {
        guard workspace.isOn(selection) else {
            throw OrcaError.incompatible("此工作区属于另一个执行宿主。")
        }
        var params = fields
        params["worktree"] = workspace.selector
        return try await call(method, params)
    }
}

public struct WorkspaceTab: Identifiable, Sendable {
    public let id: String
    public let title: String
    public let type: String
    public let sessionID: String?
    public let agent: String?

    init?(_ row: JSON) {
        guard let id = row["id"].string, let title = row["title"].string,
              let type = row["type"].string, ["agent-session", "terminal"].contains(type) else { return nil }
        self.id = id
        self.title = title
        self.type = type
        sessionID = row["sessionId"].string
        agent = row["agent"].string
    }
}

public extension WorkspaceEndpoint {
    func tabs(_ workspace: Workspace) async throws -> [WorkspaceTab] {
        try await workspaceRows(workspaceCall(.tabs, workspace: workspace), "tabs").compactMap(WorkspaceTab.init)
    }

    func history(_ session: String) async throws -> [JournalRow] {
        let page = try await call(.history, ["sessionId": .string(session), "direction": .string("tail")])
        guard page["sessionId"].string == session else { throw OrcaError.malformed("会话历史与请求不匹配。") }
        let rows = try workspaceRows(page, "items")
        var unique: Set<String> = []
        return rows.suffix(100).reversed().compactMap(JournalRow.init)
            .filter { unique.insert($0.id).inserted }.reversed()
    }
}
