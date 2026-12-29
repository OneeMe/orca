import Foundation
import OrcaProtocol

public enum VisualPolicy {
    public static let networkBlockRules = #"[{"trigger":{"url-filter":"^http"},"action":{"type":"block"}},{"trigger":{"url-filter":"^ws"},"action":{"type":"block"}},{"trigger":{"url-filter":"^ftp:"},"action":{"type":"block"}},{"trigger":{"url-filter":"^file:"},"action":{"type":"block"}}]"#

    public static func csp(scripts: Bool, container: Bool = false) -> String {
        let script = scripts ? "'unsafe-inline'" : "'none'"
        let frame = container ? "about:" : "'none'"
        return [
            "default-src 'none'", "script-src \(script)", "style-src 'unsafe-inline'",
            "img-src data:", "font-src 'none'", "connect-src 'none'", "frame-src \(frame)",
            "child-src \(frame)", "worker-src 'none'", "object-src 'none'", "media-src 'none'",
            "manifest-src 'none'", "form-action 'none'", "base-uri 'none'"
        ].joined(separator: "; ")
    }

    public static func document(html: String, scripts: Bool) -> String {
        let inner = "<!doctype html><meta charset=\"utf-8\"><meta http-equiv=\"Content-Security-Policy\" content=\"\(csp(scripts: scripts))\">" + html
        let sandbox = scripts ? "allow-scripts" : ""
        return """
        <!doctype html><html><head><meta charset="utf-8">
        <meta http-equiv="Content-Security-Policy" content="\(csp(scripts: scripts, container: true))">
        <meta name="viewport" content="width=device-width,initial-scale=1">
        <style>html,body{margin:0}iframe{display:block;border:0;width:100%;height:100vh}</style></head>
        <body><iframe title="Visual" sandbox="\(sandbox)" srcdoc="\(escape(inner))"></iframe></body></html>
        """
    }

    public static func initialNavigation(_ url: URL?, mainFrame: Bool, awaitingDocument: Bool) -> Bool {
        awaitingDocument && url?.absoluteString == (mainFrame ? "about:blank" : "about:srcdoc")
    }

    public static func open(_ value: String, allowed: Set<String>) -> VisualReference? {
        guard value.utf8.count <= 2048, let parts = URLComponents(string: value),
              parts.scheme == "orca-visual", parts.host == "open", parts.path.isEmpty,
              parts.user == nil, parts.password == nil, parts.port == nil, parts.fragment == nil,
              let items = parts.queryItems, items.count == 1, items[0].name == "file",
              let file = items[0].value, allowed.contains(file) else { return nil }
        return VisualReference(file: file)
    }

    public static func height(_ number: Double) -> Double? {
        guard number.isFinite, (0...100_000).contains(number) else { return nil }
        return min(8000, max(160, number.rounded(.up)))
    }

    static func escape(_ value: String) -> String {
        value.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }
}
