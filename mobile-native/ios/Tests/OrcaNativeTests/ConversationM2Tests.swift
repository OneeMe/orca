import Foundation
import Testing
@testable import OrcaCore
@testable import OrcaMarkdown
@testable import OrcaProtocol
@testable import OrcaTransport
@testable import OrcaVisuals

@Test func markdownKeepsClosedBlocksAndReplacesOnlyItsTail() {
    var markdown = StreamingMarkdown()
    markdown.update("# Plan\n\nStart", finished: false)
    let first = markdown.stable
    #expect(first.count == 1)
    #expect(first.first?.content == .heading(1, "Plan"))
    #expect(markdown.tail?.content == .prose("Start"))
    let tick = String(repeating: "\u{60}", count: 3)
    markdown.update("# Plan\n\nStart here\n\n\(tick)swift\nlet x", finished: false)
    #expect(Array(markdown.stable.prefix(1)) == first)
    #expect(markdown.stable.last?.content == .prose("Start here"))
    #expect(markdown.tail?.content == .code(language: "swift", source: "let x", closed: false))
    markdown.update("# Plan\n\nStart here\n\n\(tick)swift\nlet x = 1\n\(tick)\n\n| A | B |\n| --- | --- |\n| x | y |", finished: true)
    #expect(markdown.stable.contains { $0.content == .code(language: "swift", source: "let x = 1", closed: true) })
    #expect(markdown.stable.last?.content == .table([["A", "B"], ["x", "y"]]))
    #expect(markdown.tail == nil)
    markdown.update("Replaced", finished: true)
    #expect(markdown.stable.map(\.content) == [.prose("Replaced")])
    markdown.update(String(repeating: "x", count: 17_000), finished: true)
    if case let .truncated(value) = markdown.stable.first?.content { #expect(value.utf8.count == 16_384) }
    else { Issue.record("Expected the oversized block to be truncated.") }
}

@Test func visualPolicyConstrainsMarkupNavigationAndBridge() throws {
    #expect(VisualReference.parse(#"::orca-visual{file="图表.html" title="Usage"}"#)?.title == "Usage")
    #expect(VisualReference.parse(#"::orca-visual{file="../chart.html"}"#) == nil)
    #expect(VisualReference.parse(#"::orca-visual{file="chart.html" file="other.html"}"#) == nil)
    let document = VisualPolicy.document(html: "</iframe><script>render()</script>", scripts: true)
    #expect(document.contains(#"sandbox="allow-scripts""#))
    #expect(document.contains("&lt;/iframe&gt;&lt;script&gt;render()&lt;/script&gt;"))
    #expect(!document.contains("allow-same-origin"))
    #expect(VisualPolicy.csp(scripts: true).contains("connect-src 'none'"))
    #expect(VisualPolicy.csp(scripts: false).contains("script-src 'none'"))
    #expect(VisualPolicy.csp(scripts: true).contains("form-action 'none'"))
    #expect(VisualPolicy.initialNavigation(URL(string: "about:srcdoc"), mainFrame: false, awaitingDocument: true))
    #expect(!VisualPolicy.initialNavigation(URL(string: "about:srcdoc"), mainFrame: false, awaitingDocument: false))
    #expect(!VisualPolicy.initialNavigation(URL(string: "https://example.test"), mainFrame: true, awaitingDocument: true))
    #expect(VisualPolicy.open("orca-visual://open?file=chart.html", allowed: ["chart.html"])?.file == "chart.html")
    #expect(VisualPolicy.open("https://open?file=chart.html", allowed: ["chart.html"]) == nil)
    #expect(VisualPolicy.open("orca-visual://open?file=unknown.html", allowed: ["chart.html"]) == nil)
    #expect(VisualPolicy.open("orca-visual://open?file=chart.html&file=other.html", allowed: ["chart.html"]) == nil)
    #expect(VisualPolicy.height(.infinity) == nil)
    #expect(VisualPolicy.height(9000) == 8000)
    #expect(VisualReader.localImageSources(#"<img src="chart.png"><img src="https://outside/img.png"><img src="../secret.png">"#) == ["chart.png"])
}

@Test func visualReadsReuseOnlyMatchingDeviceHostSessionAndRevision() async throws {
    let fake = VisualPeer()
    let rpc = LogicalRPC {
        DialedHost(channel: fake, path: .direct, relayEndpoint: nil, transcriptHash: Data())
    }
    let reader = VisualReader()
    let reference = try #require(VisualReference(file: "chart.html"))
    let scope = VisualScope(device: "phone", host: "desktop", session: "one")
    let first = try await reader.read(reference, scope: scope, rpc: rpc)
    #expect(first.scripts == false)
    #expect(first.html.contains("data:image/png;base64,AAEC"))
    #expect(try await reader.read(reference, scope: scope, rpc: rpc) == first)
    _ = try await reader.read(reference, scope: VisualScope(device: "phone", host: "desktop", session: "two"), rpc: rpc)
    #expect(await fake.pageRevisions == [nil, "0123456789abcdef", nil])
    #expect(await fake.imageRevisions == [nil, "0123456789abcdef", nil])
}

@Test func projectsFutureProvidersAndSerializesMultiPartAnswers() throws {
    #expect(["codex", "claude", "cursor", "pi", "host-provider"].map { AgentProvider($0).name }
            == ["Codex", "Claude", "Cursor", "Pi", "host-provider"])
    let raw = try JSON.parse(Data(#"{"questions":[{"id":"feature","question":"Features","multiSelect":true,"options":[{"id":"a","label":"A"},{"id":"b","label":"B"}]},{"id":"why","question":"Why?","multiSelect":false,"freeTextQuestionId":"why","options":[]},{"id":"skip","question":"Optional?","multiSelect":false,"skippable":true,"options":[]}]}"#.utf8))
    let questions = DecisionQuestion.agentQuestions(raw)
    let result = try DecisionAnswer.agentWire(questions: questions, answers: [
        "feature": .init(options: ["b", "a"]), "why": .init(words: " yes ")
    ])
    #expect(result == [
        .object(["questionId": .string("feature"), "optionIds": .array([.string("a"), .string("b")])]),
        .object(["questionId": .string("why"), "optionIds": .array([]), "other": .string("yes")]),
        .object(["questionId": .string("skip"), "optionIds": .array([])])
    ])
    #expect(throws: OrcaError.self) {
        try DecisionAnswer.agentWire(questions: questions, answers: ["feature": .init(options: ["x"])])
    }

    let item = try JSON.parse(Data(#"{"decisions":[{"question":"**First**","multi":true,"replies":[{"label":"A"},{"label":"B"}]},{"question":"Second","replies":[]},{"question":"Third","replies":[]}]}"#.utf8))
    let decisions = DecisionQuestion.itemQuestions(item)
    let answer = try DecisionAnswer.itemWire(questions: decisions, answers: [
        "0": .init(options: ["0","1"]), "2": .init(words: "Own words")
    ])
    #expect(answer.text == "First → A, B\nThird → Own words")
    #expect(answer.skipped == [1])
    let onlyThird = try DecisionAnswer.itemWire(questions: decisions, answers: ["2": .init(words: "Later")], openIDs: ["2"])
    #expect(onlyThird.text == "Third → Later")
    #expect(onlyThird.skipped.isEmpty)
}

@Test func terminalReplacementDoesNotDuplicateAppendedRows() {
    var projection = TerminalTranscript()
    let one = JSON.object(["id": .string("one")])
    let two = JSON.object(["id": .string("two")])
    projection.apply(.object(["type": .string("snapshot"), "messages": .array([one])]))
    let batch: JSON = .object(["type": .string("appended"), "messages": .array([one, two])])
    projection.apply(batch)
    projection.apply(batch)
    #expect(projection.rows == [one, two])
    projection.apply(.object(["type": .string("replacement"), "messages": .array([two])]))
    #expect(projection.rows == [two])
}

@Test func conversationOutboxAndTranscriptSurviveAndStayIsolated() async throws {
    let root = URL.cachesDirectory.appending(path: "orca-native-test-\(UUID())")
    defer { try? FileManager.default.removeItem(at: root) }
    let store = ConversationStore(root: root)
    let scope = ConversationScope(device: "one", host: "desktop", session: "chat")
    let siblings = [
        ConversationScope(device: "two", host: "desktop", session: "chat"),
        ConversationScope(device: "one", host: "remote", session: "chat"),
        ConversationScope(device: "one", host: "desktop", session: "another")
    ]
    let entry = PendingMessage(id: "durable", text: "only once")
    try await store.reserve(entry, in: scope)
    try await store.reserve(entry, in: scope)
    try await store.settle(id: "stale-reply", in: scope)
    let restarted = ConversationStore(root: root)
    #expect(try await restarted.pending(scope) == entry)
    await #expect(throws: OrcaError.deliveryUnknown) {
        try await restarted.reserve(PendingMessage(id: "other", text: "second"), in: scope)
    }
    var projection = JournalProjection()
    let page = try JSON.parse(Data(#"{"type":"snapshot","sessionId":"chat","fence":3,"page":{"sessionId":"chat","items":[{"itemId":"m","revision":1,"sequence":2,"body":{"kind":"message"}}],"liveCursor":{"epoch":"one","sequence":2}}}"#.utf8))
    #expect(projection.apply(page, sessionID: "chat") == .applied)
    try await restarted.save(projection, in: scope)
    let restored = try #require(await store.transcript(scope))
    #expect(restored.cursor?.sequence == 2)
    #expect(restored.items.map(\.id) == ["m"])
    for sibling in siblings {
        #expect(try await store.pending(sibling) == nil)
        #expect(try await store.transcript(sibling) == nil)
    }
    try await store.settle(id: entry.id, in: scope)
    #expect(try await restarted.pending(scope) == nil)
}

private actor VisualPeer: RPCChannel {
    private(set) var pageRevisions: [String?] = []
    private(set) var imageRevisions: [String?] = []
    private let revision = JSON.string("0123456789abcdef")

    func call(_ method: String, _ params: JSON) throws -> JSON {
        if method == "agentSession.readVisual" {
            pageRevisions.append(params["knownRevision"].string)
            if params["knownRevision"] == revision { return unchanged }
            return .object(["ok": .bool(true), "revision": revision, "html": .string(#"<img src="chart.png">"#)])
        }
        guard method == "agentSession.readVisualImage", params["sharedCopy"] == .bool(true) else { throw OrcaError.disconnected }
        imageRevisions.append(params["knownRevision"].string)
        if params["knownRevision"] == revision { return unchanged }
        return .object(["ok": .bool(true), "revision": revision, "mimeType": .string("image/png"),
                        "sizeBytes": .integer(3), "offset": .integer(0), "base64": .string("AAEC")])
    }

    private var unchanged: JSON { .object(["ok": .bool(true), "revision": revision, "unchanged": .bool(true)]) }

    func subscribe(_ method: String, _ params: JSON) throws -> AsyncThrowingStream<JSON, Error> {
        throw OrcaError.disconnected
    }

    func disconnect() {}
}

@Test func sidebarKeepsLocalPinsAndSelectionScopedToTheirHost() throws {
    var preferences = SidebarPreferences()
    preferences.host = "desktop"
    preferences.selected["desktop"] = "research"
    preferences.togglePin("research", on: "desktop")
    preferences.togglePin("shared-id", on: "server")
    preferences.togglePin("shared-id", on: "desktop")
    preferences.togglePin("shared-id", on: "desktop")

    let restored = try JSONDecoder().decode(SidebarPreferences.self, from: JSONEncoder().encode(preferences))
    #expect(restored.host == "desktop")
    #expect(restored.selected["desktop"] == "research")
    #expect(restored.selected["server"] == nil)
    #expect(restored.pins(on: "desktop") == ["research"])
    #expect(restored.pins(on: "server") == ["shared-id"])
}

@Test func sidebarSearchRespectsHostActivityAndKeepsDistinctFilters() throws {
    let research = try #require(Bot(.object(["id": .string("1"), "name": .string("Café Research")])))
    let review = try #require(Bot(.object(["id": .string("2"), "name": .string("Release Review")])))
    let activity = BotSidebarActivity(decisions: ["1": 1], unread: ["2": 2])
    let bots = [research, review]

    #expect(activity.matching(bots, query: " cafe ", filter: .decisions).map(\.id) == ["1"])
    #expect(activity.matching(bots, query: "cafe", filter: .unread).isEmpty)
    #expect(activity.matching(bots, query: "", filter: .unread).map(\.id) == ["2"])
}

@Test func closingTheSplitDoesNotChangeTheFoldedDrawerPreference() {
    var layout = SidebarLayout()
    let folded = SidebarLayout.isWide(390)
    let expanded = SidebarLayout.isWide(620, regular: true)
    #expect(!layout.isOpen(wide: folded))
    #expect(layout.isOpen(wide: expanded))
    layout.toggle(wide: folded)
    layout.toggle(wide: expanded)
    #expect(layout.isOpen(wide: folded))
    #expect(!layout.isOpen(wide: expanded))
}
