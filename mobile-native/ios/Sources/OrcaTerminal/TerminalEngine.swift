import Foundation
import OrcaCore
import WebKit

public enum TerminalEngine: String, CaseIterable, Sendable {
    case swiftTerm, xterm

    public var label: String { self == .swiftTerm ? "SwiftTerm" : "xterm.js" }
}

public enum TerminalKey {
    case escape, tab, interrupt, up, down, left, right, paste(String), keyboard

    func text(application: Bool, bracketedPaste: Bool) -> String? {
        let cursor = application ? "\u{1b}O" : "\u{1b}["
        switch self {
        case .escape: return "\u{1b}"
        case .tab: return "\t"
        case .interrupt: return "\u{03}"
        case .up: return cursor + "A"
        case .down: return cursor + "B"
        case .right: return cursor + "C"
        case .left: return cursor + "D"
        case let .paste(value):
            let text = value.replacingOccurrences(of: "\r\n", with: "\r").replacingOccurrences(of: "\n", with: "\r")
            return bracketedPaste ? "\u{1b}[200~" + text + "\u{1b}[201~" : text
        case .keyboard: return nil
        }
    }

    var web: [String: String] {
        switch self {
        case .escape: ["text": "\u{1b}"]
        case .tab: ["text": "\t"]
        case .interrupt: ["text": "\u{03}"]
        case .up: ["arrow": "A"]
        case .down: ["arrow": "B"]
        case .right: ["arrow": "C"]
        case .left: ["arrow": "D"]
        case let .paste(value): ["paste": value]
        case .keyboard: ["focus": "true"]
        }
    }
}

@MainActor
final class TerminalControls {
    var press: ((TerminalKey) -> Void)?
}

public enum XtermResources {
    public static var index: URL {
        Bundle.module.url(forResource: "index", withExtension: "html", subdirectory: "WebTerminal")!
    }

    @MainActor public static func install(on controller: WKUserContentController) {
        let sourceURL = index.deletingLastPathComponent().appendingPathComponent("xterm.js.txt")
        guard let source = try? String(contentsOf: sourceURL, encoding: .utf8) else { return }
        controller.addUserScript(WKUserScript(source: source, injectionTime: .atDocumentStart, forMainFrameOnly: true))
    }
}
