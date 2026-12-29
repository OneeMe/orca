import Foundation
import OrcaProtocol
import OrcaTransport

public struct AttachmentClient: Sendable {
    public static let maxBytes = 50 * 1024 * 1024
    public static let chunkBytes = 384 * 1024

    private let request: @Sendable (String, JSON, Bool) async throws -> JSON

    public init(rpc: LogicalRPC) {
        self.init { method, params, mutating in try await rpc.call(method, params, mutating: mutating) }
    }

    init(request: @escaping @Sendable (String, JSON, Bool) async throws -> JSON) { self.request = request }

    public func upload(session: String, name: String, bytes: Data, image: Bool, pasteID: UUID,
                       progress: @Sendable (Int, Int) async -> Void = { _, _ in }) async throws -> ChatAttachment {
        guard bytes.count <= Self.maxBytes, !name.isEmpty, name.utf16.count <= 1024 else {
            throw OrcaError.malformed("Choose a file no larger than 50 MB.")
        }
        do {
            return try await attempt(session, name, bytes, image, pasteID, progress)
        } catch let error as OrcaError where [.disconnected, .deliveryUnknown, .timedOut].contains(error) {
            try Task.checkCancellation()
            return try await attempt(session, name, bytes, image, pasteID, progress)
        }
    }

    private func attempt(_ session: String, _ name: String, _ bytes: Data, _ image: Bool, _ pasteID: UUID,
                         _ progress: @Sendable (Int, Int) async -> Void) async throws -> ChatAttachment {
        try Task.checkCancellation()
        let start = try await request("agentSessionAttachment.uploadStart", .object([
            "sessionId": .string(session), "pasteId": .string(pasteID.uuidString.lowercased()),
            "name": .string(name), "byteLength": .integer(bytes.count)
        ]), true)
        if start["committed"].object != nil {
            return try committed(start["committed"], count: bytes.count, image: image)
        }
        guard let id = start["uploadId"].string, !id.isEmpty, id.utf16.count <= 128 else {
            throw OrcaError.malformed("The host did not allocate an upload.")
        }
        let slot = JSON.object(["uploadId": .string(id)])
        do {
            var offset = 0
            repeat {
                try Task.checkCancellation()
                let end = min(bytes.count, offset + Self.chunkBytes)
                let start = bytes.index(bytes.startIndex, offsetBy: offset)
                let finish = bytes.index(bytes.startIndex, offsetBy: end)
                _ = try await request("agentSessionAttachment.uploadAppend", .object([
                    "uploadId": .string(id), "offset": .integer(offset),
                    "contentBase64": .string(bytes[start..<finish].base64EncodedString())
                ]), true)
                offset = end
                await progress(offset, bytes.count)
            } while offset < bytes.count
            try Task.checkCancellation()
            return try committed(await request("agentSessionAttachment.uploadCommit", slot, true),
                                 count: bytes.count, image: image)
        } catch {
            // Cleanup must have its own cancellation state when the picker closes.
            await Task { _ = try? await request("agentSessionAttachment.uploadAbort", slot, true) }.value
            throw error
        }
    }

    private func committed(_ value: JSON, count: Int, image: Bool) throws -> ChatAttachment {
        guard let path = value["path"].string, let name = value["name"].string,
              value["byteLength"].int == count, Self.isStoredPath(path) else {
            throw OrcaError.malformed("The upload confirmation did not match the selected file.")
        }
        return .init(path: path, name: name, byteLength: count, image: image)
    }

    public static func isStoredPath(_ path: String) -> Bool {
        let parts = path.split { $0 == "/" || $0 == "\\" }
        guard parts.count >= 3, parts[parts.count - 3] == "agent-session-attachments",
              UUID(uuidString: String(parts[parts.count - 2])) != nil, let leaf = parts.last,
              ![".", "..", ".upload.part"].contains(leaf), path.utf16.count <= 4096 else { return false }
        return !path.unicodeScalars.contains { $0.value < 32 || $0.value == 127 }
    }

    public func image(_ path: String) async throws -> Data {
        guard Self.isStoredPath(path) else { throw OrcaError.malformed("This attachment is unavailable.") }
        let value = try await request("agentSessionAttachment.read", .object(["path": .string(path)]), false)
        guard value["isImage"].bool == true, value["isBinary"].bool == true,
              let mime = value["mimeType"].string, mime.hasPrefix("image/"),
              let base64 = value["content"].string, base64.utf8.count <= 2_800_000,
              let bytes = Data(base64Encoded: base64), bytes.count <= 2 * 1024 * 1024 else {
            throw OrcaError.incompatible("The host image is unavailable or too large to preview.")
        }
        return bytes
    }

    public func text(_ path: String) async throws -> String {
        guard Self.isStoredPath(path) else { throw OrcaError.malformed("This attachment is unavailable.") }
        var bytes = Data()
        var snapshot: String?
        let limit = 256 * 1024
        repeat {
            try Task.checkCancellation()
            var fields: [String: JSON] = ["path": .string(path), "offset": .integer(bytes.count),
                                         "length": .integer(min(64 * 1024, limit - bytes.count))]
            if let snapshot { fields["expectedSnapshot"] = .string(snapshot) }
            let value = try await request("agentSessionAttachment.readTextChunk", .object(fields), false)
            guard let etag = value["snapshot"].string, etag.count == 64,
                  snapshot == nil || etag == snapshot, let end = value["eof"].bool,
                  let encoded = value["contentBase64"].string, encoded.utf8.count <= 90_000,
                  let chunk = Data(base64Encoded: encoded), value["bytesRead"].int == chunk.count,
                  chunk.count <= min(64 * 1024, limit - bytes.count), end || !chunk.isEmpty else {
                throw OrcaError.malformed("The attachment changed while reading it.")
            }
            bytes += chunk
            snapshot = etag
            if end {
                guard let result = String(data: bytes, encoding: .utf8) else {
                    throw OrcaError.incompatible("This file has no text preview.")
                }
                return result
            }
        } while bytes.count < limit
        return String(decoding: bytes, as: UTF8.self) + "\n\n[Preview limited to 256 KB]"
    }
}
