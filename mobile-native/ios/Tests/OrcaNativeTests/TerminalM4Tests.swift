import Foundation
import Testing
import SwiftTerm
import WebKit
@testable import OrcaCore
import OrcaProtocol
import OrcaTerminal

private func terminalFrame(_ opcode: UInt8, stream: UInt8 = 7, _ payload: Data = Data()) throws -> PTYWireEvent {
    let header = Data([0x74, 1, opcode, 0, stream, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0])
    return .frame(try PTYFrame(header + payload))
}

private func json(_ text: String) throws -> JSON { try JSON.parse(Data(text.utf8)) }

@Test func terminalSnapshotResumeCountsUTF16AndIgnoresAnExpiredSocket() throws {
    var view = TerminalProjection()
    view.begin(generation: 10)
    let start = try json(#"{"type":"subscribed","streamId":7,"outputAck":true,"streamToken":"old"}"#)
    _ = try view.apply(.rpc(start), generation: 10)
    _ = try view.apply(terminalFrame(2, Data(#"{"cols":88,"rows":30}"#.utf8)), generation: 10)
    _ = try view.apply(terminalFrame(3, Data("snapshot".utf8)), generation: 10)
    #expect(try view.apply(terminalFrame(4), generation: 10) == .ready)
    _ = try view.apply(terminalFrame(1, Data("中😀".utf8)), generation: 10)
    #expect(view.resume == TerminalResume(token: "old", units: 3))
    let revision = view.revision

    view.begin(generation: 11)
    #expect(try view.apply(terminalFrame(1, Data("STALE".utf8)), generation: 10) == .ignored)
    let resumed = try json(#"{"type":"subscribed","streamId":8,"outputAck":true,"streamToken":"new","resumed":true}"#)
    #expect(try view.apply(.rpc(resumed), generation: 11) == .ready)
    #expect(view.revision == revision)
    _ = try view.apply(terminalFrame(1, stream: 8, Data("gap".utf8)), generation: 11)
    #expect(view.resume == TerminalResume(token: "new", units: 3))
    #expect(view.render.suffix(2) == [.bytes(Data("中😀".utf8)), .bytes(Data("gap".utf8))])
}

@Test func terminalDeclinedResumeReplacesInsteadOfAppendingAndRejectsOrphanChunks() throws {
    var view = TerminalProjection()
    view.begin(generation: 1)
    let first = try json(#"{"type":"scrollback","serialized":"discard","cols":80,"rows":24}"#)
    #expect(try view.apply(.rpc(first), generation: 1) == .ready)
    view.begin(generation: 2)
    _ = try view.apply(.rpc(json(#"{"type":"subscribed","streamId":7}"#)), generation: 2)
    #expect(try view.apply(terminalFrame(3, Data("orphan".utf8)), generation: 2) == .refresh)
    _ = try view.apply(terminalFrame(2, Data(#"{"cols":82,"rows":31,"truncatedByByteBudget":true}"#.utf8)), generation: 2)
    _ = try view.apply(terminalFrame(3, Data("fresh".utf8)), generation: 2)
    #expect(try view.apply(terminalFrame(4), generation: 2) == .ready)
    #expect(view.render == [.resize(TerminalGrid(cols: 82, rows: 31)), .bytes(Data("fresh".utf8))])
    #expect(view.truncated)
}

@Test func terminalWireRejectsBadFramesAndUsesLittleEndianStreamID() throws {
    let wire = Data([0x74, 1, 1, 0, 0x04, 0x03, 0x02, 0x01, 0, 0, 0, 0, 0, 0, 0, 0, 0x0D])
    let frame = try PTYFrame(wire)
    #expect(frame.streamID == 0x01020304)
    #expect(frame.payload == Data([0x0D]))
    #expect(throws: OrcaError.self) { try PTYFrame(Data(wire.prefix(15))) }
    var wrong = wire
    wrong[2] = 0xFF
    #expect(throws: OrcaError.self) { try PTYFrame(wrong) }
}

private enum ReplayStep {
    case viewport(Int, Int)
    case bytes(Data)
    case inspect(String)
}

private func replayText(_ text: String) -> ReplayStep { .bytes(Data(text.utf8)) }

// Captured from macOS Vim with -Nu NONE -U NONE -i NONE -n -X at 42×12.
private let vimOpen = """
G1s/MTA0OWgbWz40OzJtG1s/MWgbPRtbPzIwMDRoG1s/MTAwNGgbWzE7MTJyG1s/MTJoG1s/MTJsG1syMjsydBtb
MjI7MXQbWzI3bRtbMjNtG1syOW0bW20bW0gbWzJKG1s/MjVsG1sxMjsxSCJzYW1wbGUudHh0IiAyTCwgMjZCG1sy
OzFI4pa9G1s2bhtbMjsxSCAgG1szOzFIG1B6ehtcG1swJW0bWzZuG1szOzFIICAgICAgICAgICAbWzE7MUgbWz5j
G1sxOzFITTQgc2FtcGxlIHRleHQNClNlY29uZCByb3cbWzI7MTFIG1tLG1szOzFIG1s5NG1+ICAgICAgICAgICAg
ICAgICAgICAgICAgICAgICAgICAgICAgICAgICAbWzQ7MUh+ICAgICAgICAgICAgICAgICAgICAgICAgICAgICAg
ICAgICAgICAgICAbWzU7MUh+ICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAbWzY7MUh+
ICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAbWzc7MUh+ICAgICAgICAgICAgICAgICAg
ICAgICAgICAgICAgICAgICAgICAgICAbWzg7MUh+ICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAg
ICAgICAbWzk7MUh+ICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAbWzEwOzFIfiAgICAg
ICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgG1sxMTsxSH4gICAgICAgICAgICAgICAgICAgICAg
ICAgICAgICAgICAgICAgICAgIBtbMTsxSBtbPzI1aBtbPzRt
"""
private let vimClose = """
BxtbPzI1bBtbbRtbMTI7MUgbW0sbWzEyOzFIOnEhDRtbPzIwMDRsG1s+NDttG1syMzsydBtbMjM7MXQbWzEyOzFI
G1tLG1sxMjsxSBtbPzEwMDRsG1s/MjAwNGwbWz8xbBs+G1s/MTA0OWwbWz8yNWgbWz40O20=
"""

private let replayFixture: [ReplayStep] = [
    .viewport(32, 8), replayText("\u{1b}[38;5;196mR\u{1b}[0m"),
    .bytes(Data([0xE4, 0xB8])), .bytes(Data([0xAD, 0xE6, 0x96, 0x87, 0x5A])),
    .inspect("coloredWide"),
    replayText("\u{1b}[?1049h\u{1b}[2J\u{1b}[H TUI PANEL\r\n\u{1b}[7m SELECTED \u{1b}[0m"),
    .inspect("alternate"),
    replayText("\u{1b}[?1049l"), .inspect("restored"),
    replayText("\r\n" + (0..<180).map { "scroll-\($0)" }.joined(separator: "\r\n")),
    .viewport(42, 12), .inspect("resizedScroll"),
    .bytes(Data(base64Encoded: vimOpen, options: .ignoreUnknownCharacters)!),
    .inspect("vim"),
    .bytes(Data(base64Encoded: vimClose, options: .ignoreUnknownCharacters)!),
    .inspect("vimClosed")
]

private final class ReplayDelegate: TerminalDelegate {
    func send(source: Terminal, data: ArraySlice<UInt8>) {}
}

@Test(.timeLimit(.minutes(1))) @MainActor
func swiftTermAndBundledXtermReplayTheSameByteStream() async throws {
    let delegate = ReplayDelegate()
    let native = Terminal(delegate: delegate)
    let web = ReplayWebKit()
    try await web.load()
    for step in replayFixture {
        switch step {
        case let .viewport(cols, rows):
            native.resize(cols: cols, rows: rows)
            try await web.apply(["grid": [cols, rows]])
        case let .bytes(data):
            native.feed(byteArray: Array(data))
            try await web.apply(["bytes": data.base64EncodedString()])
        case let .inspect(check):
            let js: String
            switch check {
            case "coloredWide":
                #expect(native.getCharData(col: 0, row: 0)?.attribute.fg == .ansi256(code: 196))
                #expect(native.getCharacter(col: 1, row: 0) == "中")
                #expect(native.getCharacter(col: 3, row: 0) == "文")
                #expect(native.getCharacter(col: 5, row: 0) == "Z")
                js = """
                const row = terminal.buffer.active.getLine(0)
                return row.getCell(0).getFgColor() === 196 && row.getCell(1).getChars() === '中'
                  && row.getCell(1).getWidth() === 2 && row.getCell(3).getChars() === '文' && row.getCell(5).getChars() === 'Z'
                """
            case "alternate":
                #expect(native.isCurrentBufferAlternate)
                #expect(String(decoding: native.getBufferAsData(), as: UTF8.self).contains("TUI PANEL"))
                js = "return terminal.buffer.active.type === 'alternate' && terminal.buffer.active.getLine(0).translateToString().includes('TUI PANEL')"
            case "restored":
                #expect(!native.isCurrentBufferAlternate)
                #expect(native.getCharacter(col: 5, row: 0) == "Z")
                js = "return terminal.buffer.active.type === 'normal' && terminal.buffer.active.getLine(0).getCell(5).getChars() === 'Z'"
            case "resizedScroll":
                let history = String(decoding: native.getBufferAsData(), as: UTF8.self)
                #expect(native.cols == 42 && native.rows == 12)
                #expect(history.contains("scroll-15") && history.contains("scroll-179"))
                js = """
                let lines = []
                for (let index = 0; index < terminal.buffer.active.length; index++) lines.push(terminal.buffer.active.getLine(index).translateToString(true))
                return terminal.cols === 42 && terminal.rows === 12 && lines.includes('scroll-15') && lines.includes('scroll-179')
                """
            case "vim":
                #expect(native.isCurrentBufferAlternate)
                #expect(String(decoding: native.getBufferAsData(), as: UTF8.self).contains("M4 sample text"))
                js = """
                return terminal.buffer.active.type === 'alternate' &&
                  terminal.buffer.active.getLine(0).translateToString().includes('M4 sample text')
                """
            case "vimClosed":
                #expect(!native.isCurrentBufferAlternate)
                #expect(String(decoding: native.getBufferAsData(), as: UTF8.self).contains("scroll-179"))
                js = """
                const buffer = terminal.buffer.active
                return buffer.type === 'normal' &&
                  Array.from({length: buffer.length}, (_, index) => buffer.getLine(index).translateToString(true)).includes('scroll-179')
                """
            default: throw OrcaError.malformed("Unknown replay checkpoint.")
            }
            let result = try await web.evaluate(js)
            #expect(result as? Bool == true, "xterm checkpoint: \(check)")
        }
    }
    withExtendedLifetime(delegate) {}
}

@MainActor
private final class ReplayWebKit: NSObject, WKNavigationDelegate {
    let view: WKWebView
    var navigation: CheckedContinuation<Void, any Error>?

    override init() {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        XtermResources.install(on: config.userContentController)
        view = WKWebView(frame: CGRect(x: 0, y: 0, width: 500, height: 400), configuration: config)
        super.init()
        view.navigationDelegate = self
    }

    func load() async throws {
        try await withCheckedThrowingContinuation { continuation in
            navigation = continuation
            let file = XtermResources.index
            view.loadFileURL(file, allowingReadAccessTo: file.deletingLastPathComponent())
        }
    }

    func evaluate(_ script: String, arguments: [String: Any] = [:]) async throws -> Any? {
        try await view.callAsyncJavaScript(script, arguments: arguments, in: nil, contentWorld: .page)
    }

    func apply(_ payload: [String: Any]) async throws {
        _ = try await evaluate("await window.orcaTerminalApply([event], false, true)", arguments: ["event": payload])
    }

    func webView(_ webView: WKWebView, didFinish _: WKNavigation!) {
        navigation?.resume()
        navigation = nil
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation _: WKNavigation!, withError error: any Error) {
        navigation?.resume(throwing: error)
        navigation = nil
    }
}
