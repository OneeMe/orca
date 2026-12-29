import Foundation
import OrcaProtocol
import OrcaTransport

public enum WorkspaceMethod: String, Sendable, CaseIterable {
    case relayHosts = "mobileRelay.hosts.list"
    case status = "status.get"
    case repos = "repo.list"
    case processes = "worktree.ps"
    case worktrees = "worktree.list"
    case tabs = "session.tabs.list", history = "agentSession.history"
    case terminalList = "terminal.list", terminalCreate = "terminal.create"
    case terminalSubscribe = "terminal.subscribe", terminalSend = "terminal.send"
    case terminalInputSession = "terminal.openInputSession", terminalViewport = "terminal.updateViewport"
    case terminalAck = "terminal.ackOutput", terminalClose = "terminal.close", terminalDisplay = "terminal.setDisplayMode"
    case jiraStatus = "jira.status"
    case gitStatus = "git.status", diff = "git.diff"
    case branchCompare = "git.branchCompare", branchDiff = "git.branchDiff"
    case commitCompare = "git.commitCompare", commitDiff = "git.commitDiff"
    case directory = "files.readDir", file = "files.read", preview = "files.readPreview", chunk = "files.readChunk"
    case automationList = "automation.list", automationShow = "automation.show"
    case automationCreate = "automation.create", automationUpdate = "automation.update"
    case automationDelete = "automation.delete", automationRunNow = "automation.runNow", automationRuns = "automation.runs"
    case rerun = "automation.rerun", cancelRun = "automation.cancelRun"

    public enum Policy: Sendable { case pairedDesktop, executionHost, defaultScopeHost, refused }
    public var policy: Policy {
        switch self {
        case .relayHosts: .pairedDesktop
        case .jiraStatus: .defaultScopeHost
        case .rerun, .cancelRun: .refused
        default: .executionHost
        }
    }

    var mutating: Bool {
        switch self {
        case .automationCreate, .automationUpdate, .automationDelete, .automationRunNow,
             .terminalCreate, .terminalSend, .terminalClose: true
        default: false
        }
    }
}

public struct ExecutionHost: Identifiable, Hashable, Sendable {
    public let id: String
    public let label: String
    public let ready: Bool

    public init(id: String, label: String, ready: Bool) {
        self.id = id
        self.label = label
        self.ready = ready
    }

    public init?(_ row: JSON) {
        guard let id = row["hostId"].string, id.hasPrefix("runtime:"), id.count > 8,
              let label = row["label"].string else { return nil }
        self.init(id: id, label: label, ready: row["relay"].string == "ready")
    }
}

public struct WorkspaceRouting: Sendable {
    public static let relayCapability = "mobile.desktop-relay.v1"
    public static let gitCapability = "git.history-refs.v1"
    public let capabilities: Set<String>
    public let hosts: [ExecutionHost]

    public init(capabilities: Set<String>, hosts: [ExecutionHost]) {
        self.capabilities = capabilities
        self.hosts = hosts
    }

    public func target(for method: WorkspaceMethod, selection: String?) throws -> String? {
        switch method.policy {
        case .refused:
            throw OrcaError.incompatible("请在 Orca Desktop 重跑或取消这次运行。")
        case .pairedDesktop:
            guard capabilities.contains(Self.relayCapability) else {
                throw OrcaError.incompatible("此宿主未提供执行宿主转发。")
            }
            return nil
        case .executionHost, .defaultScopeHost:
            guard let selection, selection != "local" else { return nil }
            guard capabilities.contains(Self.relayCapability),
                  hosts.contains(where: { $0.id == selection && $0.ready }) else {
                throw OrcaError.incompatible("执行宿主当前无法从手机访问。")
            }
            return selection
        }
    }

    public static func allowsGit(_ kind: WorkspaceKind, hostCapabilities: Set<String>) -> Bool {
        kind == .git && hostCapabilities.contains(gitCapability)
    }
}

public struct WorkspaceEndpoint: Sendable {
    public let rpc: LogicalRPC
    public let routing: WorkspaceRouting
    public let selection: String?

    public init(rpc: LogicalRPC, routing: WorkspaceRouting, selection: String? = nil) {
        self.rpc = rpc
        self.routing = routing
        self.selection = selection
    }

    public func call(_ method: WorkspaceMethod, _ fields: [String: JSON] = [:]) async throws -> JSON {
        let host = try routing.target(for: method, selection: selection)
        let params: JSON = method == .relayHosts ? .null : .object(fields)
        guard let host else { return try await rpc.call(method.rawValue, params, mutating: method.mutating) }
        let generation = try await verifiedGeneration(on: host)
        return try await rpc.call(method.rawValue, params, mutating: method.mutating,
                                  executionHost: host, generation: generation)
    }

    func verifiedGeneration(on executionHost: String?) async throws -> UInt64 {
        let generation = try await rpc.connect().generation
        if executionHost != nil {
            let status = try await HostStatus(rpc.call("status.get", generation: generation))
            guard status.capabilities.contains(WorkspaceRouting.relayCapability) else {
                throw OrcaError.incompatible("此连接未声明执行宿主转发。")
            }
        }
        return generation
    }

    public func hosts() async throws -> [ExecutionHost] {
        guard routing.capabilities.contains(WorkspaceRouting.relayCapability) else { return [] }
        return try workspaceRows(try await call(.relayHosts), "hosts").compactMap(ExecutionHost.init)
    }
}

func workspaceRows(_ reply: JSON, _ key: String) throws -> [JSON] {
    guard let rows = reply[key].array else {
        throw OrcaError.malformed("宿主缺少 \(key) 列表。")
    }
    return rows
}
