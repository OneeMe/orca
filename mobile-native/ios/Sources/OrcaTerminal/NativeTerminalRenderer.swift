#if os(iOS)
import SwiftUI
import SwiftTerm
import OrcaCore

struct NativeTerminalRenderer: UIViewRepresentable {
    let projection: TerminalProjection
    let controls: TerminalControls
    let input: (String, Bool) -> Void
    let measure: (TerminalGrid) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(input: input, measure: measure) }

    func makeUIView(context: Context) -> TerminalView {
        let view = TerminalView(frame: .zero)
        view.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
        view.nativeBackgroundColor = UIColor(red: 13/255, green: 14/255, blue: 16/255, alpha: 1)
        view.nativeForegroundColor = UIColor(red: 239/255, green: 242/255, blue: 247/255, alpha: 1)
        view.terminalDelegate = context.coordinator
        view.accessibilityLabel = "交互式终端"
        controls.press = { [weak view, input] key in
            guard let view else { return }
            if case .keyboard = key {
                _ = view.becomeFirstResponder()
            } else {
                let parser = view.getTerminal()
                if let value = key.text(application: parser.applicationCursor, bracketedPaste: parser.bracketedPasteMode) {
                    input(value, false)
                }
            }
        }
        return view
    }

    func updateUIView(_ view: TerminalView, context: Context) {
        let adapter = context.coordinator
        let reset = adapter.revision != projection.revision || adapter.next > projection.render.count
        adapter.revision = projection.revision
        adapter.applying = true
        adapter.silent = reset
        defer { adapter.applying = false; adapter.silent = false }
        if reset {
            adapter.next = 0
            view.feed(text: "\u{1b}c")
        }
        for event in projection.render.dropFirst(adapter.next) {
            switch event {
            case let .resize(grid): view.resize(cols: grid.cols, rows: grid.rows)
            case let .bytes(bytes): view.feed(byteArray: Array(bytes)[...])
            }
        }
        adapter.next = projection.render.count
    }

    @MainActor
    final class Coordinator: NSObject, @preconcurrency TerminalViewDelegate {
        var revision = -1
        var next = 0
        var applying = false
        var silent = false
        let input: (String, Bool) -> Void
        let measure: (TerminalGrid) -> Void

        init(input: @escaping (String, Bool) -> Void, measure: @escaping (TerminalGrid) -> Void) {
            self.input = input
            self.measure = measure
        }

        func send(source: TerminalView, data: ArraySlice<UInt8>) {
            guard !silent, let text = String(bytes: data, encoding: .utf8) else { return }
            let query = applying
            Task { @MainActor in input(text, query) }
        }

        func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
            guard !applying, newCols > 0, newRows > 0 else { return }
            let grid = TerminalGrid(cols: newCols, rows: newRows)
            Task { @MainActor in measure(grid) }
        }

        func setTerminalTitle(source: TerminalView, title: String) {}
        func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
        func scrolled(source: TerminalView, position: Double) {}
        func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {}
        func clipboardCopy(source: TerminalView, content: Data) {}
        func clipboardRead(source: TerminalView) -> Data? { nil }
        func bell(source: TerminalView) {}
        func iTermContent(source: TerminalView, content: ArraySlice<UInt8>) {}
        func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
    }
}
#endif
