import Foundation

public struct VisualReference: Equatable, Hashable, Sendable, Identifiable {
    public let file: String
    public let title: String?
    public var id: String { file }

    public init?(file: String, title: String? = nil) {
        guard Self.validFile(file) else { return nil }
        self.file = file
        self.title = title.map { String($0.prefix(120)) }
    }

    public static func parse(_ line: String) -> Self? {
        guard line.utf16.count <= 512, line.prefix(while: { $0 == " " }).count <= 3 else { return nil }
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix("::orca-visual{"), trimmed.hasSuffix("}") else { return nil }
        let body = String(trimmed.dropFirst("::orca-visual{".count).dropLast())
        let regex = #/^\s*([a-z]+)="([^"\\\x00-\x1F\x7F]*)"(?=\s|$)/#
        var tail = body[...]
        var values: [String: String] = [:]
        while !tail.trimmingCharacters(in: .whitespaces).isEmpty {
            guard let match = tail.prefixMatch(of: regex) else { return nil }
            let key = String(match.output.1)
            guard values[key] == nil else { return nil }
            values[key] = String(match.output.2)
            tail = tail[match.range.upperBound...]
        }
        guard let file = values["file"] else { return nil }
        return Self(file: file, title: values["title"])
    }

    static func validFile(_ name: String) -> Bool {
        guard name.utf16.count <= 128, !name.contains(".."),
              name.wholeMatch(of: #/[\p{L}\p{N}][\p{L}\p{M}\p{N}._-]*\.html/#) != nil,
              let base = name.split(separator: ".").first else { return false }
        return base.lowercased().wholeMatch(of: #/con|prn|aux|nul|com[0-9¹²³]|lpt[0-9¹²³]/#) == nil
    }
}
