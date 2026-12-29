import Foundation
import OrcaProtocol

public struct DirectoryEntry: Identifiable, Sendable {
    public let name: String
    public let directory: Bool
    public let symlink: Bool
    public var id: String { name }

    init?(_ row: JSON) {
        guard let name = row["name"].string, Self.validComponent(name),
              let directory = row["isDirectory"].bool else { return nil }
        self.name = name
        self.directory = directory
        symlink = row["isSymlink"].bool == true
    }

    static func validComponent(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.contains("/")
            && !name.contains("\\") && !name.contains("\0")
    }

    var cursor: JSON { .object(["name": .string(name), "isDirectory": .bool(directory)]) }
}

public struct DirectoryPage: Sendable {
    public let entries: [DirectoryEntry]
    public let next: DirectoryEntry?
    public let limited: Bool

    public init(_ reply: JSON) throws {
        let legacy = reply.array != nil
        guard let rows = reply.array ?? reply["entries"].array else {
            throw OrcaError.malformed("宿主返回了无效的目录。")
        }
        entries = rows.prefix(400).compactMap(DirectoryEntry.init)
        limited = rows.count > 400
        next = !legacy && !limited && reply["hasMore"].bool == true
            ? rows.last.flatMap(DirectoryEntry.init) : nil
    }
}

public struct FileText: Sendable {
    public enum State: Sendable, Equatable { case complete, more, limited, binary }
    public static let maximum = 512 * 1024
    public static let pageSize = 48 * 1024
    public private(set) var text = ""
    public private(set) var state: State = .more
    public private(set) var offset = 0
    private var bytes = Data()
    private var snapshot: [JSON]?

    public init() {}

    public init(preview: JSON, legacy: Bool = false) throws {
        if preview["isBinary"].bool == true { state = .binary; return }
        guard legacy || preview["isBinary"].bool == false, let content = preview["content"].string else {
            throw OrcaError.malformed("宿主返回了无效的文件预览。")
        }
        if preview["truncated"].bool == true { return }
        if Self.hasBinaryControls(content.utf8) {
            state = .binary
        } else if content.utf8.count > Self.maximum {
            text = Self.decodePrefix(Data(content.utf8.prefix(Self.maximum))) ?? ""
            state = .limited
        } else {
            text = content
            state = .complete
        }
    }

    public mutating func append(_ reply: JSON) throws {
        guard state == .more, let encoded = reply["contentBase64"].string,
              encoded.utf8.count <= (Self.pageSize + 2) / 3 * 4,
              let page = Data(base64Encoded: encoded), page.count == reply["bytesRead"].int,
              let eof = reply["eof"].bool, eof || !page.isEmpty,
              page.count <= min(Self.pageSize, Self.maximum - offset) else {
            throw OrcaError.malformed("宿主返回了无效的文件分块。")
        }
        let current = [reply["fileIdentity"], reply["size"], reply["mtime"], reply["ctime"]]
        if let snapshot {
            guard current == snapshot, current[1...].allSatisfy({ $0 != .null }) else {
                throw OrcaError.incompatible("文件已变化或宿主无法验证分块版本，请重新打开。")
            }
        }
        let next = offset + page.count
        if let size = reply["size"].int, size < next || eof != (next == size) {
            throw OrcaError.malformed("文件分块与宿主记录的大小不一致。")
        }
        snapshot = current
        offset = next
        bytes.append(page)
        let value = eof ? String(data: bytes, encoding: .utf8) : Self.decodePrefix(bytes)
        if let value, !Self.hasBinaryControls(bytes) {
            text = value
            state = eof ? .complete : (offset == Self.maximum ? .limited : .more)
        } else {
            text = ""
            state = .binary
        }
    }

    private static func hasBinaryControls(_ bytes: some Sequence<UInt8>) -> Bool {
        bytes.contains { $0 < 0x20 && $0 != 9 && $0 != 10 && $0 != 13 && $0 != 12 }
    }

    private static func decodePrefix(_ data: Data) -> String? {
        if let value = String(data: data, encoding: .utf8) { return value }
        for length in 1...min(3, max(1, data.count)) {
            let tail = data.suffix(length)
            guard let first = tail.first else { continue }
            let needed = (0xC2...0xDF).contains(first) ? 2 : (0xE0...0xEF).contains(first) ? 3 : (0xF0...0xF4).contains(first) ? 4 : 0
            if length < needed, tail.dropFirst().allSatisfy({ (0x80...0xBF).contains($0) }),
               let prefix = String(data: data.dropLast(length), encoding: .utf8) { return prefix }
        }
        return nil
    }
}

public extension WorkspaceEndpoint {
    func directory(_ workspace: Workspace, path: [String], after: DirectoryEntry? = nil) async throws -> DirectoryPage {
        var args = try fileArgs(path)
        args["limit"] = .integer(160)
        args["followSymlinks"] = .bool(false)
        if let after { args["after"] = after.cursor }
        return try await DirectoryPage(workspaceCall(.directory, workspace: workspace, args))
    }

    func openFile(_ workspace: Workspace, path: [String]) async throws -> FileText {
        let args = try fileArgs(path)
        do {
            return try await FileText(preview: workspaceCall(.preview, workspace: workspace, args))
        } catch let OrcaError.refused(code, message) {
            if code == "file_too_large" || message == "file_too_large" {
                return try await moreFile(workspace, path: path, current: FileText())
            }
            guard code == "method_not_found" || code == "unknown_method"
                    || (code == "forbidden" && message == "Method 'files.readPreview' is not available to mobile clients") else {
                throw OrcaError.refused(code: code, message: message)
            }
            do {
                let file = try await FileText(preview: workspaceCall(.file, workspace: workspace, args), legacy: true)
                return file.state == .more ? try await moreFile(workspace, path: path, current: file) : file
            } catch let OrcaError.refused(code, message) where code == "binary_file" || message == "binary_file" {
                return try FileText(preview: .object(["isBinary": .bool(true)]))
            }
        }
    }

    func moreFile(_ workspace: Workspace, path: [String], current: FileText) async throws -> FileText {
        guard current.state == .more else { return current }
        var args = try fileArgs(path)
        args["offset"] = .integer(current.offset)
        args["length"] = .integer(min(FileText.pageSize, FileText.maximum - current.offset))
        let page = try await workspaceCall(.chunk, workspace: workspace, args)
        var result = current
        try result.append(page)
        return result
    }

    private func fileArgs(_ path: [String]) throws -> [String: JSON] {
        guard path.allSatisfy(DirectoryEntry.validComponent) else {
            throw OrcaError.malformed("文件路径无效。")
        }
        return ["relativePath": .string(path.joined(separator: "/"))]
    }
}
