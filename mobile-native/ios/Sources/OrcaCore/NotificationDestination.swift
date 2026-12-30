import Foundation
import OrcaProtocol
import OrcaTransport

public enum OpenedDestination: Sendable {
    case host
    case chat(Bot, session: String?, provider: AgentProvider?, approval: String?, service: OrcaService)
    case item(Item, service: OrcaService, capabilities: Set<String>)
    case terminal(TerminalRecord, service: TerminalService)
    case terminals(TerminalService, workspace: Workspace?)
}

public enum DestinationReader {
    public static func open(_ route: NotificationRoute, host: SavedHost, link: LogicalRPC) async throws -> OpenedDestination {
        let service = OrcaService(rpc: link)
        let primary = try await service.status()
        let localEndpoint = WorkspaceEndpoint(rpc: link, routing: WorkspaceRouting(capabilities: primary.capabilities, hosts: []))
        let target = route.executionHost == "local" ? nil : route.executionHost
        let endpoint: WorkspaceEndpoint
        let dataService: OrcaService
        if let target {
            let hosts = try await localEndpoint.hosts()
            endpoint = WorkspaceEndpoint(rpc: link, routing: WorkspaceRouting(capabilities: primary.capabilities, hosts: hosts), selection: target)
            _ = try endpoint.routing.target(for: .status, selection: target)
            dataService = OrcaService(rpc: LogicalRPC {
                let generation = try await endpoint.verifiedGeneration(on: target)
                let channel = BorrowedExecutionChannel(link: link, target: target, generation: generation)
                let path = try await link.connect().path
                return DialedHost(channel: channel, path: path, relayEndpoint: nil, transcriptHash: Data())
            })
        } else {
            endpoint = localEndpoint
            dataService = service
        }

        switch route.destination {
        case .host: return .host
        case let .bot(id):
            let bot = try await bot(id, service: dataService)
            return .chat(bot, session: nil, provider: nil, approval: nil, service: dataService)
        case let .item(id, botID):
            if let botID { _ = try await bot(botID, service: dataService) }
            let selector = try await itemSelector(id, bot: botID, service: dataService)
            let item = try await dataService.itemDetail(selector)
            let capabilities = try await dataService.status().capabilities
            return .item(item, service: dataService, capabilities: capabilities)
        case let .session(id, botID, approval):
            let bot = if let botID { try await bot(botID, service: dataService) } else { Bot.sessionDisplay }
            let page = try await dataService.history(session: id)
            guard page["ok"].bool == true, page["page"]["sessionId"].string == id else { throw missing() }
            let provider = AgentProvider(bot.provider ?? page["page"]["agent"].string ?? "codex")
            return .chat(bot, session: id, provider: provider, approval: approval, service: dataService)
        case .terminal, .pane:
            let terminal = TerminalService(endpoint: endpoint, credential: host.credential)
            let workspace = try await findWorkspace(route.workspace, endpoint: endpoint)
            let entries = try await terminal.list(workspace)
            switch route.destination {
            case let .terminal(id):
                guard let record = entries.first(where: { $0.id == id }) else { throw missing() }
                return .terminal(record, service: terminal)
            case let .pane(pane):
                if let record = entries.first(where: { $0.paneKey == pane }) { return .terminal(record, service: terminal) }
                if workspace != nil { return .terminals(terminal, workspace: workspace) }
                throw missing()
            default: throw missing()
            }
        }
    }

    private static func findWorkspace(_ id: String?, endpoint: WorkspaceEndpoint) async throws -> Workspace? {
        guard let id else { return nil }
        let catalog = try await endpoint.catalog()
        guard let result = catalog.workspaces.first(where: { $0.id == id && $0.isOn(endpoint.selection) }) else { throw missing() }
        return result
    }

    private static func bot(_ id: String, service: OrcaService) async throws -> Bot {
        guard let row = try await service.bots().first(where: { $0.id == id }) else { throw missing() }
        return row
    }

    private static func itemSelector(_ value: String, bot: String?, service: OrcaService) async throws -> String {
        guard let bot, let number = Int(value) else { return value }
        let result = try await service.rpc.call("bots.items.owner.show", .object([
            "item": .string(String(number)), "botId": .string(bot), "newest": .bool(true)
        ]))
        guard let uid = result["item"]["uid"].string else { throw missing() }
        return uid
    }

    private static func missing() -> OrcaError {
        .refused(code: "destination_missing", message: "目标已移除，或当前宿主无法访问。")
    }
}

private struct BorrowedExecutionChannel: RPCChannel {
    let link: LogicalRPC
    let target: String
    let generation: UInt64

    func call(_ method: String, _ params: JSON) async throws -> JSON {
        // Writes and reads both preserve the parent generation. The owning logical client interprets delivery.
        try await link.call(method, params, executionHost: target, generation: generation)
    }

    func subscribe(_ method: String, _ params: JSON) async throws -> AsyncThrowingStream<JSON, Error> {
        try await link.subscribe(method, params, executionHost: target, generation: generation).1
    }

    func disconnect() async {}
}
