#if os(iOS)
import SwiftUI
import WebKit
import OrcaCore

struct WebTerminalRenderer: UIViewRepresentable {
    let projection: TerminalProjection
    let controls: TerminalControls
    let input: (String, Bool) -> Void
    let measure: (TerminalGrid) -> Void
    let failure: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(input: input, measure: measure, failure: failure) }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.defaultWebpagePreferences.allowsContentJavaScript = true
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        XtermResources.install(on: config.userContentController)
        config.userContentController.add(context.coordinator, name: "orcaTerminal")
        let view = WKWebView(frame: .zero, configuration: config)
        view.navigationDelegate = context.coordinator
        view.isOpaque = false
        view.backgroundColor = UIColor(red: 13/255, green: 14/255, blue: 16/255, alpha: 1)
        view.scrollView.isScrollEnabled = false
        view.allowsLinkPreview = false
        context.coordinator.view = view
        view.loadFileURL(XtermResources.index, allowingReadAccessTo: XtermResources.index.deletingLastPathComponent())
        controls.press = { [weak coordinator = context.coordinator] key in coordinator?.press(key) }
        return view
    }

    func updateUIView(_ view: WKWebView, context: Context) {
        context.coordinator.projection = projection
        context.coordinator.flush()
    }

    static func dismantleUIView(_ view: WKWebView, coordinator: Coordinator) {
        view.configuration.userContentController.removeScriptMessageHandler(forName: "orcaTerminal")
        view.navigationDelegate = nil
        view.stopLoading()
        coordinator.view = nil
    }

    @MainActor
    final class Coordinator: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
        weak var view: WKWebView?
        var projection = TerminalProjection()
        var ready = false
        var writing = false
        var revision = -1
        var next = 0
        let input: (String, Bool) -> Void
        let measure: (TerminalGrid) -> Void
        let failure: () -> Void

        init(input: @escaping (String, Bool) -> Void, measure: @escaping (TerminalGrid) -> Void, failure: @escaping () -> Void) {
            self.input = input
            self.measure = measure
            self.failure = failure
        }

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
            action.targetFrame?.isMainFrame == true && action.request.url == XtermResources.index && !ready ? .allow : .cancel
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            ready = true
            flush()
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            ready = false
            failure()
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) {
            failure()
        }

        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            guard message.frameInfo.isMainFrame, message.frameInfo.request.url == XtermResources.index,
                  let fields = message.body as? [String: Any], let kind = fields["kind"] as? String else { return }
            switch kind {
            case "input", "query":
                guard let value = fields["text"] as? String, value.utf8.count <= 16 * 1024 else { return }
                input(value, kind == "query")
            case "grid":
                guard let cols = fields["cols"] as? Int, let rows = fields["rows"] as? Int,
                      (1...1024).contains(cols), (1...500).contains(rows) else { return }
                measure(TerminalGrid(cols: cols, rows: rows))
            default: break
            }
        }

        func press(_ command: TerminalKey) {
            guard ready else { return }
            Task { [weak self] in
                _ = try? await self?.view?.callAsyncJavaScript("window.orcaTerminalKey(command)", arguments: ["command": command.web],
                                                               in: nil, contentWorld: .page)
            }
        }

        func flush() {
            guard ready, !writing, let view else { return }
            let reset = revision != projection.revision || next > projection.render.count
            if reset { next = 0; revision = projection.revision }
            let limit = min(projection.render.count, next + 96)
            guard reset || next < limit else { return }
            let events: [[String: Any]] = projection.render[next..<limit].map {
                switch $0 {
                case let .resize(grid): ["grid": [grid.cols, grid.rows]]
                case let .bytes(data): ["bytes": data.base64EncodedString()]
                }
            }
            next = limit
            writing = true
            let silent = reset || limit < projection.render.count
            Task { [weak self, weak view] in
                guard let self, let view else { return }
                do {
                    _ = try await view.callAsyncJavaScript("await window.orcaTerminalApply(events, reset, silent)",
                                                          arguments: ["events": events, "reset": reset, "silent": silent],
                                                          in: nil, contentWorld: .page)
                    self.writing = false
                    self.flush()
                } catch {
                    self.writing = false
                    self.ready = false
                    if self.view != nil { self.failure() }
                }
            }
        }
    }
}
#endif
