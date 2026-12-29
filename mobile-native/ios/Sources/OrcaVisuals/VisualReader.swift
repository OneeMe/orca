import Foundation
import OrcaProtocol
import OrcaTransport

public struct VisualScope: Hashable, Sendable {
    public let device: String
    public let host: String
    public let session: String

    public init(device: String, host: String, session: String) {
        self.device = device
        self.host = host
        self.session = session
    }
}

public struct VisualDocument: Equatable, Sendable {
    public let html: String
    public let revision: String
    public let scripts: Bool
}

public actor VisualReader {
    public static let shared = VisualReader()
    private struct Key: Hashable { let scope: VisualScope; let name: String }
    private struct Image: Sendable { let revision: String; let mime: String; let bytes: Data }
    private var pages: [Key: VisualDocument] = [:]
    private var images: [Key: Image] = [:]
    private var pageOrder: [Key] = []
    private var imageOrder: [Key] = []

    public init() {}

    public func read(_ reference: VisualReference, scope: VisualScope, rpc: LogicalRPC) async throws -> VisualDocument {
        let key = Key(scope: scope, name: reference.file)
        let previous = pages[key]
        var request: [String: JSON] = ["sessionId": .string(scope.session), "file": .string(reference.file)]
        if let previous { request["knownRevision"] = .string(previous.revision) }
        let reply = try await rpc.call("agentSession.readVisual", .object(request))
        guard reply["ok"].bool == true, let revision = Self.revision(reply) else {
            pages.removeValue(forKey: key)
            throw OrcaError.refused(code: reply["error"].string ?? "visual_unavailable", message: "The host could not open this visual.")
        }
        let page: VisualDocument
        if reply["unchanged"].bool == true, let previous, previous.revision == revision {
            page = previous
        } else {
            guard let html = reply["html"].string, html.utf8.count <= 512 * 1024 else {
                throw OrcaError.malformed("Visual exceeded its preview limit.")
            }
            page = .init(html: html, revision: revision, scripts: true)
            pages[key] = page
            pageOrder.removeAll { $0 == key }
            pageOrder.append(key)
            if pageOrder.count > 12 { pages.removeValue(forKey: pageOrder.removeFirst()) }
        }
        return try await withImages(page, scope: scope, rpc: rpc)
    }

    private func withImages(_ page: VisualDocument, scope: VisualScope, rpc: LogicalRPC) async throws -> VisualDocument {
        var document = page.html
        var remaining = 2 * 1024 * 1024
        var embedded = false
        var replacements: [String: String] = [:]
        for name in Self.localImageSources(page.html).prefix(8) {
            try Task.checkCancellation()
            guard remaining > 0 else { break }
            let image = try? await readImage(name, scope: scope, rpc: rpc, limit: remaining)
            guard let image else { continue }
            remaining -= image.bytes.count
            replacements[name] = "data:\(image.mime);base64,\(image.bytes.base64EncodedString())"
            embedded = true
        }
        try Task.checkCancellation()
        if !replacements.isEmpty, let regex = try? NSRegularExpression(pattern: Self.imagePattern, options: [.caseInsensitive]) {
            let matches = regex.matches(in: document, range: NSRange(document.startIndex..., in: document))
            let source = document as NSString
            let rewritten = NSMutableString(string: document)
            for match in matches.reversed() {
                let range = match.range(at: 2)
                if let value = replacements[source.substring(with: range)] {
                    rewritten.replaceCharacters(in: range, with: value)
                }
            }
            document = rewritten as String
        }
        // As in Orca Mobile, author scripts stay off when the document carries host-resolved image bytes.
        return .init(html: document, revision: page.revision, scripts: !embedded)
    }

    private static let imagePattern = #"<img\b[^<>]{0,2048}?\ssrc\s*=\s*(['"])([^'"<>]{1,512})\1"#

    static func localImageSources(_ html: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: imagePattern, options: [.caseInsensitive]) else { return [] }
        var unique: Set<String> = []
        var values: [String] = []
        regex.enumerateMatches(in: html, range: NSRange(html.startIndex..., in: html)) { match, _, stop in
            guard let range = match.flatMap({ Range($0.range(at: 2), in: html) }) else { return }
            let value = String(html[range])
            guard !value.hasPrefix("/"), !value.contains(".."),
                  value.wholeMatch(of: #/[\p{L}\p{N}_.\/ -]+\.(png|jpe?g|gif|webp|avif|bmp)/#.ignoresCase()) != nil,
                  unique.insert(value).inserted else { return }
            values.append(value)
            if values.count == 8 { stop.pointee = true }
        }
        return values
    }

    private func readImage(_ name: String, scope: VisualScope, rpc: LogicalRPC, limit: Int) async throws -> Image {
        let key = Key(scope: scope, name: name)
        let cached = images[key]
        var data = Data()
        var version: String?
        var mime: String?
        var expectedSize: Int?
        while true {
            var params: [String: JSON] = ["sessionId": .string(scope.session), "sharedCopy": .bool(true),
                                          "src": .string(name), "maxBytes": .integer(limit), "offset": .integer(data.count)]
            if data.isEmpty, let cached, cached.bytes.count <= limit { params["knownRevision"] = .string(cached.revision) }
            let reply = try await rpc.call("agentSession.readVisualImage", .object(params))
            guard reply["ok"].bool == true, let revision = Self.revision(reply) else {
                images.removeValue(forKey: key)
                throw OrcaError.incompatible("The visual image was refused.")
            }
            if reply["unchanged"].bool == true, data.isEmpty, let cached, cached.bytes.count <= limit,
               cached.revision == revision { return cached }
            guard let type = reply["mimeType"].string,
                  ["image/png", "image/jpeg", "image/gif", "image/webp", "image/avif", "image/bmp"].contains(type),
                  mime == nil || mime == type, version == nil || version == revision,
                  let size = reply["sizeBytes"].int, (1...limit).contains(size),
                  expectedSize == nil || expectedSize == size, reply["offset"].int == data.count,
                  let raw = reply["base64"].string, raw.utf8.count <= (limit + 2) / 3 * 4,
                  let chunk = Data(base64Encoded: raw), !chunk.isEmpty, data.count + chunk.count <= size else {
                throw OrcaError.malformed("Invalid visual image page.")
            }
            data += chunk
            if data.count == size {
                let image = Image(revision: revision, mime: type, bytes: data)
                images[key] = image
                imageOrder.removeAll { $0 == key }
                imageOrder.append(key)
                if imageOrder.count > 8 { images.removeValue(forKey: imageOrder.removeFirst()) }
                return image
            }
            guard data.count % 3 == 0 else { throw OrcaError.malformed("Invalid visual image offset.") }
            version = revision
            mime = type
            expectedSize = size
        }
    }

    private static func revision(_ reply: JSON) -> String? {
        reply["revision"].string.flatMap {
            $0.wholeMatch(of: #/[a-f0-9]{16,64}/#) == nil ? nil : $0
        }
    }
}
