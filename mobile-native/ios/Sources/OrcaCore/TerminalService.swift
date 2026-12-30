import Foundation
import OrcaProtocol
import OrcaTransport

public struct TerminalGrid: Equatable, Sendable {
    public let cols: Int
    public let rows: Int

    public init(cols: Int, rows: Int) {
        self.cols = min(500, max(20, cols))
        self.rows = min(300, max(8, rows))
    }

    init?(_ raw: JSON) {
        guard let cols = raw["cols"].int, let rows = raw["rows"].int,
              (1...1000).contains(cols), (1...500).contains(rows) else { return nil }
        self.cols = cols
        self.rows = rows
    }

    var wire: JSON { .object(["cols": .integer(cols), "rows": .integer(rows)]) }
}

public struct TerminalRecord: Identifiable, Hashable, Sendable {
    public let id: String
    public let title: String
    public let workspaceID: String
    public let workspacePath: String
    public let executionHost: String?
    public let writable: Bool
    public let paneKey: String?

    init?(_ raw: JSON) {
        guard let handle = raw["handle"].string, !handle.isEmpty,
              let workspace = raw["worktreeId"].string else { return nil }
        id = handle
        workspaceID = workspace
        title = raw["paneTitle"].string ?? raw["title"].string ?? "Terminal"
        workspacePath = raw["worktreePath"].string ?? ""
        executionHost = raw["executionHostId"].string
        if let tab = raw["tabId"].string, let leaf = raw["leafId"].string { paneKey = tab + ":" + leaf }
        else { paneKey = raw["recordedPaneKey"].string }
        writable = raw["writable"].bool ?? (raw["ptyId"].string != nil)
    }
}

public struct TerminalService: Sendable {
    public let endpoint: WorkspaceEndpoint
    let clientID: String
    let supportsOrderedInput: Bool

    public init(endpoint: WorkspaceEndpoint, credential: DeviceCredential) {
        self.endpoint = endpoint
        switch credential {
        case let .key(deviceId, _):
            clientID = deviceId
            supportsOrderedInput = true
        case .token:
            clientID = UUID().uuidString.lowercased()
            supportsOrderedInput = false
        }
    }

    public func list(_ workspace: Workspace? = nil) async throws -> [TerminalRecord] {
        let fields: [String: JSON] = ["limit": .integer(100), "includeVisualLayouts": .bool(false), "includePreview": .bool(false)]
        let reply = if let workspace {
            try await endpoint.workspaceCall(.terminalList, workspace: workspace, fields)
        } else {
            try await endpoint.call(.terminalList, fields)
        }
        return try workspaceRows(reply, "terminals").compactMap(TerminalRecord.init)
            .filter { owns($0) }
    }

    public func create(_ workspace: Workspace, requestID: String, reconcile: Bool = false) async throws -> TerminalRecord {
        let result = try await endpoint.workspaceCall(.terminalCreate, workspace: workspace, [
            "clientMutationId": .string(requestID), "reconcileExisting": .bool(reconcile), "keepOpen": .bool(true), "presentation": .string("background")
        ])
        guard let terminal = TerminalRecord(result["terminal"]), owns(terminal) else {
            throw OrcaError.malformed("宿主没有返回对应的终端。")
        }
        return terminal
    }

    public func subscribe(_ terminal: TerminalRecord, grid: TerminalGrid, resume: TerminalResume?, userOpen: Bool)
        async throws -> TerminalSubscription {
        guard owns(terminal) else { throw OrcaError.incompatible("终端属于其他执行宿主。") }
        let route = try endpoint.routing.target(for: .terminalSubscribe, selection: endpoint.selection)
        let generation = try await endpoint.verifiedGeneration(on: route)
        var params: [String: JSON] = [
            "terminal": .string(terminal.id), "client": client, "viewport": grid.wire,
            "capabilities": .object(["terminalBinaryStream": .integer(1), "outputAck": .integer(1)]),
            "snapshotByteBudget": .integer(384 * 1024)
        ]
        if let resume {
            params["resume"] = .object(["streamToken": .string(resume.token), "units": .integer(resume.units)])
        }
        if userOpen { params["intent"] = .string("user") }
        let (_, stream) = try await endpoint.rpc.terminalStream(.object(params), executionHost: route, generation: generation)
        return TerminalSubscription(events: stream, terminal: terminal.id, client: client, generation: generation,
                                    executionHost: route, rpc: endpoint.rpc, ordered: supportsOrderedInput)
    }

    private var client: JSON { .object(["id": .string(clientID), "type": .string("mobile")]) }

    private func owns(_ record: TerminalRecord) -> Bool {
        guard let owner = record.executionHost, owner != "local" else { return true }
        return owner == endpoint.selection
    }
}

public struct TerminalSubscription: Sendable {
    public let events: AsyncThrowingStream<PTYWireEvent, Error>
    public let generation: UInt64
    private let terminal: String
    private let client: JSON
    private let executionHost: String?
    private let rpc: LogicalRPC
    private let ordered: Bool

    init(events: AsyncThrowingStream<PTYWireEvent, Error>, terminal: String, client: JSON, generation: UInt64,
         executionHost: String?, rpc: LogicalRPC, ordered: Bool) {
        self.events = events
        self.terminal = terminal
        self.client = client
        self.generation = generation
        self.executionHost = executionHost
        self.rpc = rpc
        self.ordered = ordered
    }

    public func openInputSession() async throws -> String? {
        guard ordered else { return nil }
        do {
            let reply = try await call(.terminalInputSession)
            return reply["inputSessionId"].string
        } catch let OrcaError.refused(code, message)
            where code == "method_not_found" || (code == "forbidden" && message == "Method 'terminal.openInputSession' is not available to mobile clients") {
            return nil
        }
    }

    public func send(_ text: String, session: String?, sequence: Int, queryReply: Bool = false) async throws {
        guard !text.isEmpty, text.utf8.count <= 16 * 1024 else {
            throw OrcaError.malformed("终端输入超过单次 16 KiB 上限。")
        }
        var fields: [String: JSON] = ["text": .string(text), "requireWriteSettlement": .bool(true)]
        if queryReply { fields["inputKind"] = .string("query-reply") }
        else if let session {
            fields["inputSequence"] = .object(["sessionId": .string(session), "seq": .integer(sequence)])
        }
        let receipt = try await call(.terminalSend, fields)["send"]
        if receipt["writeSettlement"]["outcome"] == .string("unverifiable") { throw OrcaError.deliveryUnknown }
        guard receipt["accepted"].bool == true else {
            throw OrcaError.refused(code: "terminal_input_refused", message: "宿主拒绝了终端输入，请检查当前输入控制权。")
        }
    }

    public func resize(_ grid: TerminalGrid, claim: Bool = false) async throws -> Bool {
        if claim {
            let mode = try await call(.terminalDisplay, ["mode": .string("auto"), "viewport": grid.wire])
            return mode["mode"].string == "auto"
        }
        let result = try await call(.terminalViewport, ["viewport": grid.wire])
        return result["applied"].bool ?? (result["updated"].bool == true)
    }

    public func acknowledge(_ token: String, units: Int) async throws {
        guard units > 0 else { return }
        _ = try await rpc.call(WorkspaceMethod.terminalAck.rawValue,
                               .object(["streamToken": .string(token), "units": .integer(units)]),
                               executionHost: executionHost, generation: generation)
    }

    public func invalidate() async { await rpc.invalidate(generation) }

    private func call(_ method: WorkspaceMethod, _ fields: [String: JSON] = [:]) async throws -> JSON {
        var params = fields
        params["terminal"] = .string(terminal)
        params["client"] = client
        return try await rpc.call(method.rawValue, .object(params), mutating: method.mutating,
                                  executionHost: executionHost, generation: generation)
    }
}
