import Foundation
import OrcaProtocol

public struct WorkspaceAutomation: Identifiable, Sendable {
    public let id: String
    public let name: String
    public let prompt: String
    public let agent: String
    public let schedule: String
    public let timezone: String
    public let enabled: Bool
    public let nextRun: Date?
    public let owner: JSON?
    public let eventsOnly: Bool

    init?(_ row: JSON, owner: JSON? = nil) {
        guard let id = row["id"].string, let name = row["name"].string,
              let prompt = row["prompt"].string, let agent = row["agentId"].string,
              let enabled = row["enabled"].bool, let schedule = row["rrule"].string else { return nil }
        self.id = id
        self.name = name
        self.prompt = prompt
        self.agent = agent
        self.enabled = enabled
        self.schedule = schedule
        self.owner = owner
        timezone = row["timezone"].string ?? ""
        nextRun = row["nextRunAt"].int.flatMap { $0 > 0 ? Date(timeIntervalSince1970: Double($0) / 1000) : nil }
        eventsOnly = row["on"] != .null || row["once"] != .null
    }

    public var canManage: Bool { owner == nil || owner?["selector"]["kind"].string == "self" }

    func parameters() throws -> [String: JSON] {
        guard canManage else { throw OrcaError.incompatible("请在自动化所属的宿主上管理此条目。") }
        var params: [String: JSON] = ["id": .string(id)]
        if let owner { params["expectedOwner"] = owner }
        return params
    }
}

public struct AutomationDraft: Sendable {
    public var name: String
    public var prompt: String
    public var schedule: String
    public var agent: String
    public let creationKey: String

    public init(existing: WorkspaceAutomation? = nil, creationKey: String = UUID().uuidString.lowercased()) {
        name = existing?.name ?? ""
        prompt = existing?.prompt ?? ""
        schedule = existing?.schedule ?? "0 9 * * 1-5"
        agent = existing?.agent ?? "codex"
        self.creationKey = creationKey
    }

    public func fields(comparedTo original: WorkspaceAutomation? = nil) throws -> [String: JSON] {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !schedule.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !agent.isEmpty else {
            throw OrcaError.malformed("请填写名称、指令、运行计划和 Agent。")
        }
        var fields: [String: JSON] = [:]
        if trimmed != original?.name { fields["name"] = .string(trimmed) }
        if prompt != original?.prompt { fields["prompt"] = .string(prompt) }
        if schedule != original?.schedule && original?.eventsOnly != true { fields["rrule"] = .string(schedule) }
        if agent != original?.agent { fields["agentId"] = .string(agent) }
        return fields
    }
}

public struct AutomationRun: Identifiable, Sendable {
    public let id: String
    public let title: String
    public let status: String
    public let trigger: String
    public let time: Date?
    public let error: String?
    public let output: String?
    public let limited: Bool

    init?(_ row: JSON) {
        guard let id = row["id"].string, let title = row["title"].string,
              let status = row["status"].string else { return nil }
        self.id = id
        self.title = title
        self.status = status
        trigger = row["trigger"].string ?? ""
        time = (row["startedAt"].int ?? row["scheduledFor"].int).map { Date(timeIntervalSince1970: Double($0) / 1000) }
        error = row["error"].string
        let content = row["outputSnapshot"]["content"].string
        output = content.map { String($0.prefix(24_000)) }
        limited = row["outputSnapshot"]["truncated"].bool == true || (content?.count ?? 0) > 24_000
    }
}

public extension WorkspaceEndpoint {
    func automations() async throws -> [WorkspaceAutomation] {
        let reply = try await call(.automationList, ["selector": .object(["kind": .string("self")])])
        let owners = Dictionary(grouping: reply["items"].array ?? [], by: { $0["automationId"].string ?? "" })
        return try workspaceRows(reply, "automations").compactMap { row in
            let candidates = owners[row["id"].string ?? ""] ?? []
            guard reply["items"].array == nil || candidates.count == 1 else { return nil }
            let owner = candidates.first.map { JSON.object(["selector": $0["selector"]]) }
            return WorkspaceAutomation(row, owner: owner)
        }
    }

    func automation(_ id: String) async throws -> WorkspaceAutomation {
        let reply = try await call(.automationShow, ["id": .string(id)])
        return try decodeAutomation(reply, owner: reply["owner"] == .null ? nil : reply["owner"])
    }

    func createAutomation(_ draft: AutomationDraft, workspace: Workspace, enabled: Bool, now: Date = Date()) async throws -> WorkspaceAutomation {
        guard workspace.isOn(selection) else { throw OrcaError.incompatible("请选择此宿主的工作区。") }
        var fields = try draft.fields()
        fields["creationKey"] = .string(draft.creationKey)
        fields["repo"] = .string("id:" + workspace.repoID)
        fields["workspace"] = workspace.selector
        fields["workspaceMode"] = .string("existing")
        fields["dtstart"] = .integer(Int(now.timeIntervalSince1970 * 1000))
        fields["timezone"] = .string(TimeZone.current.identifier)
        fields["enabled"] = .bool(enabled)
        fields["destination"] = .object(["selector": .object(["kind": .string("self")])])
        return try await decodeAutomation(call(.automationCreate, fields))
    }

    func updateAutomation(_ original: WorkspaceAutomation, fields: [String: JSON]) async throws -> WorkspaceAutomation {
        guard !fields.isEmpty else { return original }
        var args = try original.parameters()
        args["updates"] = .object(fields)
        return try await decodeAutomation(call(.automationUpdate, args), owner: original.owner)
    }

    func deleteAutomation(_ automation: WorkspaceAutomation) async throws {
        _ = try await call(.automationDelete, automation.parameters())
    }

    func runAutomation(_ automation: WorkspaceAutomation) async throws -> AutomationRun {
        var args = try automation.parameters()
        args["clientWriteId"] = .string(UUID().uuidString.lowercased())
        let reply = try await call(.automationRunNow, args)
        guard let run = AutomationRun(reply["run"]) else { throw OrcaError.malformed("宿主没有返回运行记录。") }
        return run
    }

    func automationRuns(_ automation: WorkspaceAutomation, cursor: String? = nil) async throws -> ([AutomationRun], String?) {
        var args: [String: JSON] = ["automationId": .string(automation.id), "limit": .integer(25), "preview": .bool(true)]
        if let owner = automation.owner, automation.canManage { args["expectedOwner"] = owner }
        if let cursor { args["cursor"] = .string(cursor) }
        let reply = try await call(.automationRuns, args)
        return (try workspaceRows(reply, "runs").compactMap(AutomationRun.init), reply["nextCursor"].string)
    }

    private func decodeAutomation(_ reply: JSON, owner: JSON? = nil) throws -> WorkspaceAutomation {
        guard let result = WorkspaceAutomation(reply["automation"], owner: owner) else {
            throw OrcaError.malformed("宿主返回了无效的自动化。")
        }
        return result
    }
}
