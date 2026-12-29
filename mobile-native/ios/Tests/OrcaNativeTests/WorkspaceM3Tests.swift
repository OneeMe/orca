import Foundation
import Testing
@testable import OrcaCore
@testable import OrcaProtocol
@testable import OrcaTransport

private func wire(_ json: String) throws -> JSON { try JSON.parse(Data(json.utf8)) }

@Test func workspaceRoutesKeepDiscoveryOnTheDesktopAndRejectMissingTargets() throws {
    let server = ExecutionHost(id: "runtime:server", label: "Build server", ready: true)
    let stopped = ExecutionHost(id: "runtime:stopped", label: "Stopped server", ready: false)
    let routing = WorkspaceRouting(capabilities: [WorkspaceRouting.relayCapability], hosts: [server, stopped])
    #expect(try routing.target(for: .relayHosts, selection: server.id) == nil)
    #expect(try routing.target(for: .repos, selection: server.id) == server.id)
    #expect(try routing.target(for: .jiraStatus, selection: server.id) == server.id)
    #expect(try routing.target(for: .jiraStatus, selection: nil) == nil)
    #expect(try routing.target(for: .automationUpdate, selection: nil) == nil)
    for unreachable in [stopped.id, "runtime:missing", "ssh:old"] {
        #expect(throws: OrcaError.self) { try routing.target(for: .file, selection: unreachable) }
    }
    let unsupported = WorkspaceRouting(capabilities: [], hosts: [server])
    #expect(throws: OrcaError.self) { try unsupported.target(for: .gitStatus, selection: server.id) }
}

@Test func catalogKeepsHostTwinsAndTrustsFolderRepoOverLegacyGitMarker() throws {
    let catalog = try WorkspaceCatalog(
        repos: wire(#"{"repos":[{"id":"repo","displayName":"Notes","kind":"folder"},{"id":"code","displayName":"Source"}]}"#),
        processes: wire("""
        {"worktrees":[
          {"worktreeId":"same","repoId":"repo","path":"/notes","hostId":"local","workspaceKind":"git","agents":[{"state":"waiting"},{"state":"done"}]},
          {"worktreeId":"same","repoId":"repo","path":"/notes","hostId":"runtime:away","workspaceKind":"folder-workspace"},
          {"worktreeId":"branch","repoId":"code","path":"/git","branch":"refs/heads/topic"}
        ],"truncated":true}
        """),
        worktrees: wire(#"{"worktrees":[{"id":"same","repoId":"repo","path":"/notes","hostId":"local"}]}"#))
    #expect(catalog.workspaces.count == 3)
    #expect(catalog.possiblyLimited)
    #expect(catalog.workspaces.map(\.kind) == [.folder, .folder, .git])
    #expect(catalog.workspaces.first?.activeAgents == 1)
    let remote = catalog.workspaces[1]
    #expect(!remote.isOn(nil))
    #expect(remote.isOn("runtime:away"))
    #expect(catalog.workspaces[2].branch == "topic")
    #expect(!WorkspaceRouting.allowsGit(.folder, hostCapabilities: [WorkspaceRouting.gitCapability]))
    #expect(!WorkspaceRouting.allowsGit(.git, hostCapabilities: []))
    #expect(WorkspaceRouting.allowsGit(.git, hostCapabilities: [WorkspaceRouting.gitCapability]))
}

@Test func gitDiffKeepsRenameAndImmutableComparisonRefs() throws {
    let change = try GitChanges(reply: wire("""
    {"summary":{"status":"ready","baseRef":"main","baseOid":"old","headOid":"tip","mergeBase":"common"},
     "entries":[{"status":"renamed","path":"new.txt","oldPath":"old.txt"}]}
    """), comparison: .branch("main"))
    let args = change.arguments(for: try #require(change.files.first))
    #expect(args["oldPath"] == .string("old.txt"))
    #expect(args["filePath"] == .string("new.txt"))
    #expect(args["compare"]?["mergeBase"] == .string("common"))
    let staged = try GitChanges(reply: wire(#"{"entries":[{"status":"modified","path":"notes","area":"staged"}]}"#), comparison: .workingTree)
    #expect(staged.arguments(for: try #require(staged.files.first))["staged"] == .bool(true))
    let rootCommit = try GitChanges(reply: wire(#"{"summary":{"status":"ready","commitOid":"root","parentOid":null},"entries":[{"status":"added","path":"notes"}]}"#), comparison: .commit("root"))
    #expect(rootCommit.arguments(for: try #require(rootCommit.files.first))["parentOid"] == .null)
}

@Test func gitDiffSeparatesLinesAndBoundsBinaryAndLargeReplies() throws {
    let text = try GitTextDiff(reply: wire(#"{"kind":"text","originalContent":"one\nold\ntwo\n","modifiedContent":"one\nnew\ntwo\n"}"#))
    #expect(text.lines.map(\.kind) == [.context, .deletion, .addition, .context])
    #expect(text.lines.map(\.text) == ["one", "old", "new", "two"])
    let tooLarge = try GitTextDiff(reply: wire(#"{"kind":"binary","tooLarge":true}"#))
    #expect(tooLarge.limited && !tooLarge.binary)
    #expect(try GitTextDiff(reply: wire(#"{"kind":"binary"}"#)).binary)
    #expect(try GitTextDiff(reply: .object([
        "originalContent": .string(String(repeating: "line\n", count: 700)),
        "modifiedContent": .string("")
    ])).limited)
}

@Test func directoryUsesHostCursorAndDropsUnsafePaths() throws {
    let directory = try DirectoryPage(wire(#"{"entries":[{"name":"..","isDirectory":true},{"name":"docs","isDirectory":true,"isSymlink":true},{"name":"z.md","isDirectory":false}],"hasMore":true,"total":8}"#))
    #expect(directory.entries.map(\.name) == ["docs", "z.md"])
    #expect(directory.entries.first?.symlink == true)
    #expect(directory.next?.cursor == .object(["name": .string("z.md"), "isDirectory": .bool(false)]))
    #expect(try DirectoryPage(wire(#"[{"name":"folder","isDirectory":true}]"#)).next == nil)
    #expect(!DirectoryEntry.validComponent("nested/file"))
    #expect(!DirectoryEntry.validComponent("C:\\private"))
}

private func fileChunk(_ bytes: [UInt8], size: Int, mtime: Int = 3, eof: Bool) -> JSON {
    .object([
        "contentBase64": .string(Data(bytes).base64EncodedString()), "bytesRead": .integer(bytes.count),
        "size": .integer(size), "eof": .bool(eof), "fileIdentity": .string("device:inode"),
        "mtime": .integer(mtime), "ctime": .integer(4)
    ])
}

@Test func fileChunksKeepSplitUtf8AndStopOnChangedSnapshotsOrBinary() throws {
    let bytes = Array("甲乙".utf8)
    var preview = FileText()
    try preview.append(fileChunk(Array(bytes.prefix(4)), size: 6, eof: false))
    #expect(preview.text == "甲" && preview.offset == 4)
    #expect(throws: OrcaError.self) { try preview.append(fileChunk(Array(bytes.suffix(2)), size: 6, mtime: 999, eof: true)) }
    #expect(preview.text == "甲")
    try preview.append(fileChunk(Array(bytes.suffix(2)), size: 6, eof: true))
    #expect(preview.text == "甲乙" && preview.state == .complete)
    var binary = FileText()
    try binary.append(fileChunk([0x00, 0xFF], size: 2, eof: true))
    #expect(binary.state == .binary && binary.text.isEmpty)
    #expect(try FileText(preview: wire(#"{"isBinary":true,"content":"AAAA"}"#)).state == .binary)
    #expect(try FileText(preview: .object(["isBinary": .bool(false),
                                         "content": .string(String(repeating: "a", count: FileText.maximum + 10))])).state == .limited)
    var stuck = FileText()
    #expect(throws: OrcaError.self) { try stuck.append(fileChunk([], size: 10, eof: false)) }
}

@Test func automationEditKeepsUnchangedAndEventFieldsAndEncodesOwnerFence() throws {
    let owner = JSON.object(["selector": .object(["kind": .string("self")])])
    let original = try #require(WorkspaceAutomation(wire("""
    {"id":"auto","name":"Daily","prompt":"Review","agentId":"codex","rrule":"0 9 * * 1-5","enabled":true,
     "timezone":"Asia/Shanghai","nextRunAt":1780000000000,"on":{"github":[]}}
    """), owner: owner))
    var draft = AutomationDraft(existing: original, creationKey: "stable")
    draft.name = "  Daily check  "
    draft.schedule = "0 12 * * *"
    #expect(try draft.fields(comparedTo: original) == ["name": .string("Daily check")])
    #expect(try original.parameters() == ["id": .string("auto"), "expectedOwner": owner])
    #expect(original.nextRun != nil)
}

@Test func forbiddenAutomationActionsNeverReachTheChannel() async throws {
    let peer = WorkspaceTestChannel()
    let link = testWorkspaceLink(peer)
    let endpoint = WorkspaceEndpoint(rpc: link, routing: WorkspaceRouting(capabilities: [], hosts: []))
    for method in [WorkspaceMethod.rerun, .cancelRun] {
        await #expect(throws: OrcaError.self) { try await endpoint.call(method) }
    }
    #expect(await peer.methods.isEmpty)
}

@Test func executionHostIsRenegotiatedBeforeForwardingAcrossConnections() async throws {
    let server = ExecutionHost(id: "runtime:test", label: "Synthetic", ready: true)
    let routing = WorkspaceRouting(capabilities: [WorkspaceRouting.relayCapability], hosts: [server])
    let rejecting = WorkspaceTestChannel()
    let stale = testWorkspaceLink(rejecting)
    let endpoint = WorkspaceEndpoint(rpc: stale, routing: routing, selection: server.id)
    await #expect(throws: OrcaError.self) { try await endpoint.call(.repos) }
    #expect(await rejecting.methods == ["status.get"])

    let relay = WorkspaceTestChannel(forwards: true)
    let link = testWorkspaceLink(relay)
    let scoped = WorkspaceEndpoint(rpc: link, routing: routing, selection: server.id)
    _ = try await scoped.call(.repos, ["deferInlineIcons": .bool(true)])
    _ = try await scoped.call(.relayHosts)
    #expect(await relay.methods == ["status.get", "runtime:test/repo.list", "mobileRelay.hosts.list"])
    let old = try await link.connect().generation
    await link.disconnect()
    await #expect(throws: OrcaError.disconnected) { try await link.call("repo.list", executionHost: server.id, generation: old) }
    #expect(await relay.methods.count == 3)
}

private actor WorkspaceTestChannel: RPCChannel {
    private(set) var methods: [String] = []
    var forwards = false

    init(forwards: Bool = false) { self.forwards = forwards }

    func call(_ method: String, _ params: JSON) throws -> JSON {
        methods.append(method)
        return .object(["runtimeId": .string("fixture"), "capabilities": .array(forwards ? [.string(WorkspaceRouting.relayCapability)] : [])])
    }

    func call(_ method: String, _ params: JSON, executionHost: String) throws -> JSON {
        methods.append(executionHost + "/" + method)
        return .object([:])
    }

    func subscribe(_ method: String, _ params: JSON) throws -> AsyncThrowingStream<JSON, Error> {
        throw OrcaError.disconnected
    }

    func disconnect() {}
}

private func testWorkspaceLink(_ peer: WorkspaceTestChannel) -> LogicalRPC {
    LogicalRPC { DialedHost(channel: peer, path: .direct, relayEndpoint: nil, transcriptHash: Data()) }
}
