#if os(iOS)
import WebKit
import SwiftUI
import OrcaProtocol

public struct SandboxWebView: UIViewRepresentable {
    public let document: VisualDocument
    public let allowedFiles: Set<String>
    public var onHeight: (Double) -> Void
    public var onOpen: (VisualReference) -> Void
    public var onFailure: (String) -> Void

    public init(document: VisualDocument, allowedFiles: Set<String>,
                onHeight: @escaping (Double) -> Void, onOpen: @escaping (VisualReference) -> Void,
                onFailure: @escaping (String) -> Void) {
        self.document = document
        self.allowedFiles = allowedFiles
        self.onHeight = onHeight
        self.onOpen = onOpen
        self.onFailure = onFailure
    }

    public func makeCoordinator() -> Coordinator { Coordinator(self) }

    public func makeUIView(context: Context) -> WKWebView {
        let controller = WKUserContentController()
        let coordinator = context.coordinator
        controller.add(coordinator, contentWorld: Coordinator.world, name: "orcaVisual")
        controller.addUserScript(WKUserScript(source: Coordinator.sizing, injectionTime: .atDocumentEnd,
                                              forMainFrameOnly: false, in: Coordinator.world))
        controller.addUserScript(WKUserScript(source: Coordinator.blockRealtime,
                                              injectionTime: .atDocumentStart, forMainFrameOnly: false))
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        config.userContentController = controller
        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = coordinator
        webView.uiDelegate = coordinator
        coordinator.load(in: webView)
        return webView
    }

    public func updateUIView(_ view: WKWebView, context: Context) { context.coordinator.parent = self }

    public static func dismantleUIView(_ webView: WKWebView, coordinator: Coordinator) {
        coordinator.loading?.cancel()
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
        webView.configuration.userContentController.removeScriptMessageHandler(forName: "orcaVisual", contentWorld: Coordinator.world)
        webView.configuration.userContentController.removeAllUserScripts()
    }

    public final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler {
        fileprivate static let world = WKContentWorld.world(name: "dev.onee.orca-native.visual")
        fileprivate var parent: SandboxWebView
        fileprivate var loading: Task<Void, Never>?
        private var mainPending = true
        private var framePending = true

        fileprivate init(_ parent: SandboxWebView) { self.parent = parent }

        fileprivate func load(in view: WKWebView) {
            loading = Task { [weak self, weak view] in
                do {
                    let rules = try await WKContentRuleListStore.default().compileContentRuleList(
                        forIdentifier: "dev.onee.orca-native.visual.local-only.v1",
                        encodedContentRuleList: VisualPolicy.networkBlockRules
                    )
                    guard !Task.isCancelled, let view, let self else { return }
                    guard let rules else {
                        parent.onFailure("The visual network policy could not be installed.")
                        return
                    }
                    view.configuration.userContentController.add(rules)
                    view.loadHTMLString(VisualPolicy.document(html: parent.document.html, scripts: parent.document.scripts),
                                        baseURL: nil)
                } catch {
                    if !Task.isCancelled { self?.parent.onFailure("The visual sandbox could not start.") }
                }
            }
        }

        public func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
            guard let target = action.targetFrame else { return .cancel }
            let main = target.isMainFrame
            if action.navigationType == .other, VisualPolicy.initialNavigation(action.request.url, mainFrame: main,
                                                                               awaitingDocument: main ? mainPending : framePending) {
                if main { mainPending = false } else { framePending = false }
                return .allow
            }
            if !main, action.navigationType == .linkActivated, action.sourceFrame.request.url?.absoluteString == "about:srcdoc",
               let raw = action.request.url?.absoluteString, let value = VisualPolicy.open(raw, allowed: parent.allowedFiles) {
                parent.onOpen(value)
            }
            return .cancel
        }

        public func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            parent.onFailure("The visual process stopped. Reload to open it again.")
        }

        public func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) {
            if (error as NSError).code != NSURLErrorCancelled { parent.onFailure("The visual could not be displayed.") }
        }

        public func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            guard message.name == "orcaVisual", !message.frameInfo.isMainFrame,
                  message.frameInfo.request.url?.absoluteString == "about:srcdoc",
                  let fields = message.body as? [String: Any], fields.count == 1,
                  let height = fields["height"] as? Double, let safe = VisualPolicy.height(height) else { return }
            parent.onHeight(safe)
        }

        fileprivate static let sizing = """
        if (location.href === 'about:srcdoc' && document.body) {
          let prior = 0;
          const measure = () => {
            const height = Math.ceil(document.body.getBoundingClientRect().height);
            if (height !== prior) {
              prior = height;
              webkit.messageHandlers.orcaVisual.postMessage({height});
            }
          };
          new ResizeObserver(measure).observe(document.body);
          measure();
        }
        """

        // CSP covers fetch and subresources. Also remove page-world realtime constructors before author scripts.
        fileprivate static let blockRealtime = """
        for (const name of ['RTCPeerConnection', 'webkitRTCPeerConnection', 'RTCDataChannel', 'WebTransport']) {
          Object.defineProperty(window, name, { value: undefined, writable: false, configurable: false });
        }
        """
    }
}
#endif
