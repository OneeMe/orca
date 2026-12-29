import Foundation
import OrcaProtocol

public struct MarkdownBlock: Identifiable, Equatable, Sendable {
    public enum Content: Equatable, Sendable {
        case prose(String), heading(Int, String), list([String]), quote(String)
        case code(language: String, source: String, closed: Bool)
        case table([[String]]), visual(VisualReference), truncated(String)
    }
    public let id: Int
    public let content: Content
}

public struct StreamingMarkdown: Sendable {
    public static let documentLimit = 512 * 1024
    public static let blockLimit = 16 * 1024
    public private(set) var stable: [MarkdownBlock] = []
    public private(set) var tail: MarkdownBlock?
    private var source = ""
    private var committedBytes = 0
    private var settled = false

    public init() {}

    public mutating func update(_ text: String, finished: Bool) {
        let limited = text.utf8.count > Self.documentLimit
        let raw = String(decoding: text.utf8.prefix(Self.documentLimit), as: UTF8.self)
        let current = raw.replacingOccurrences(of: "\r\n", with: "\n")
        guard current != source || finished != settled else { return }
        if !current.utf8.starts(with: source.utf8) || settled {
            stable = []
            committedBytes = 0
        }
        let uncommitted = String(decoding: current.utf8.dropFirst(committedBytes), as: UTF8.self)
        source = current
        settled = finished || limited
        tail = nil
        var pending: [String] = []
        var fence: Fence?
        var bytes = committedBytes
        var blockOffset = bytes
        var endedWithNewline = false
        let lines = uncommitted.split(separator: "\n", omittingEmptySubsequences: false)
        for (index, rawLine) in lines.enumerated() {
            if index == lines.count - 1, rawLine.isEmpty, index > 0 { break }
            let line = String(rawLine)
            if pending.isEmpty { blockOffset = bytes }
            endedWithNewline = index + 1 < lines.count
            bytes += line.utf8.count + (endedWithNewline ? 1 : 0)
            if let open = fence {
                pending.append(line)
                if open.closes(line), endedWithNewline || settled {
                    publish(pending, blockOffset, through: bytes, complete: true)
                    fence = nil
                } else { continue }
            } else if pending.isEmpty, let opening = Fence(line) {
                fence = opening
                pending.append(line)
                continue
            } else if line.trimmingCharacters(in: .whitespaces).isEmpty, endedWithNewline {
                publish(pending, blockOffset, through: bytes, complete: true)
            } else if pending.isEmpty, VisualReference.parse(line) != nil, endedWithNewline || settled {
                publish([line], blockOffset, through: bytes, complete: true)
            } else {
                pending.append(line)
                continue
            }
            pending = []
            if stable.count >= 256 { break }
        }
        if stable.count >= 256 || limited {
            tail = MarkdownBlock(id: bytes + 1, content: .truncated("Message preview limit reached."))
        } else if !pending.isEmpty {
            let block = MarkdownBlock(id: blockOffset, content: Self.parse(pending, complete: settled))
            if settled { stable.append(block); committedBytes = bytes }
            else { tail = block }
        }
    }

    private mutating func publish(_ lines: [String], _ id: Int, through bytes: Int, complete: Bool) {
        committedBytes = bytes
        guard !lines.isEmpty else { return }
        stable.append(MarkdownBlock(id: id, content: Self.parse(lines, complete: complete)))
    }

    private struct Fence {
        let marker: Character
        let length: Int
        let language: String

        init?(_ line: String) {
            let text = line.trimmingCharacters(in: .whitespaces)
            guard let marker = text.first, marker == "\u{60}" || marker == "~" else { return nil }
            let length = text.prefix { $0 == marker }.count
            guard length >= 3 else { return nil }
            self.marker = marker
            self.length = length
            language = String((text.dropFirst(length).split(whereSeparator: \.isWhitespace).first ?? "").prefix(40))
        }

        func closes(_ line: String) -> Bool {
            let value = line.trimmingCharacters(in: .whitespaces)
            return value.count >= length && value.allSatisfy { $0 == marker }
        }
    }

    private static func parse(_ lines: [String], complete: Bool) -> MarkdownBlock.Content {
        let text = lines.joined(separator: "\n")
        guard text.utf8.count <= blockLimit, let first = lines.first else {
            return .truncated(String(decoding: text.utf8.prefix(blockLimit), as: UTF8.self))
        }
        if let fence = Fence(first) {
            let closed = complete && lines.count > 1 && (lines.last.map(fence.closes) ?? false)
            let body = closed ? lines.dropFirst().dropLast() : lines.dropFirst()
            return .code(language: fence.language, source: body.joined(separator: "\n"), closed: closed)
        }
        if lines.count == 1, complete, let reference = VisualReference.parse(first) { return .visual(reference) }
        if let title = first.firstMatch(of: #/^(#{1,6})\s+(.+)/#) {
            let heading = String(title.output.2)
            return .heading(title.output.1.count, ([heading] + lines.dropFirst()).joined(separator: "\n"))
        }
        if lines.count > 1, first.contains("|"), let header = cells(first), let divider = cells(lines[1]),
           header.count == divider.count, divider.allSatisfy({ $0.wholeMatch(of: #/:?-{3,}:?/#) != nil }) {
            let rows = lines.dropFirst(2).compactMap(cells).map { Array(($0 + Array(repeating: "", count: header.count)).prefix(header.count)) }
            return .table([header] + rows)
        }
        if lines.allSatisfy({ $0.firstMatch(of: #/^\s*(?:[-+*]|\d+[.)])\s+/#) != nil }) { return .list(lines) }
        if lines.allSatisfy({ $0.hasPrefix(">") }) {
            return .quote(lines.map { $0.dropFirst().trimmingCharacters(in: .whitespaces) }.joined(separator: "\n"))
        }
        return .prose(text)
    }

    private static func cells(_ row: String) -> [String]? {
        var parts = row.split(separator: "|", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
        if parts.first == "" { parts.removeFirst() }
        if parts.last == "" { parts.removeLast() }
        return (1...16).contains(parts.count) ? parts : nil
    }
}
