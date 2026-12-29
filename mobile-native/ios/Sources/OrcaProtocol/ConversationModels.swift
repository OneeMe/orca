import Foundation

public struct AgentProvider: Hashable, Codable, Sendable, Identifiable {
    public let id: String
    public init(_ id: String) { self.id = id }
    public var name: String {
        switch id {
        case "codex": "Codex"
        case "claude": "Claude"
        case "cursor": "Cursor"
        case "pi": "Pi"
        case "opencode": "OpenCode"
        case "gemini": "Gemini"
        default: id
        }
    }
}

public struct ChatAttachment: Codable, Equatable, Sendable, Identifiable {
    public let path: String
    public let name: String
    public let byteLength: Int
    public let image: Bool
    public var id: String { path }

    public init(path: String, name: String, byteLength: Int, image: Bool) {
        self.path = path
        self.name = name
        self.byteLength = byteLength
        self.image = image
    }
}

public struct DecisionChoice: Identifiable, Equatable, Sendable {
    public let id: String
    public let label: String
    public let detail: String?

    public init(id: String, label: String, detail: String? = nil) {
        self.id = id
        self.label = label
        self.detail = detail
    }
}

public struct DecisionQuestion: Identifiable, Equatable, Sendable {
    public let id: String
    public let title: String
    public let multi: Bool
    public let allowsText: Bool
    public let skippable: Bool
    public let choices: [DecisionChoice]

    public static func agentQuestions(_ body: JSON) -> [Self] {
        let questions = body["questions"].array ?? []
        if questions.isEmpty, let id = body["freeTextQuestionId"].string {
            return [.init(id: id, title: body["question"].string ?? "Question",
                          multi: false, allowsText: true, skippable: false, choices: [])]
        }
        return questions.compactMap { question in
            guard let id = question["id"].string, let title = question["question"].string else { return nil }
            return Self(id: id, title: title, multi: question["multiSelect"].bool == true,
                        allowsText: question["freeTextQuestionId"].string != nil, skippable: question["skippable"].bool == true,
                        choices: agentChoices(question["options"]))
        }
    }

    public static func agentChoices(_ raw: JSON) -> [DecisionChoice] {
        (raw.array ?? []).compactMap {
            guard let id = $0["id"].string, let label = $0["label"].string else { return nil }
            return DecisionChoice(id: id, label: label, detail: $0["description"].string)
        }
    }

    public static func itemQuestions(_ question: JSON) -> [Self] {
        (question["decisions"].array ?? []).enumerated().compactMap { index, raw in
            guard let title = raw["question"].string else { return nil }
            return Self(id: String(index), title: title, multi: raw["multi"].bool == true,
                        allowsText: true, skippable: true, choices: (raw["replies"].array ?? []).enumerated().compactMap {
                guard let label = $0.element["label"].string else { return nil }
                return DecisionChoice(id: String($0.offset), label: label, detail: $0.element["detail"].string)
            })
        }
    }
}

public struct DecisionAnswer: Equatable, Sendable {
    public var options: [String] = []
    public var words: String = ""

    public init(options: [String] = [], words: String = "") {
        self.options = options
        self.words = words
    }

    func checkedOptions(for question: DecisionQuestion) throws -> [DecisionChoice] {
        let selected = question.choices.filter { options.contains($0.id) }
        guard Set(options).count == options.count, selected.count == options.count,
              question.multi || selected.count <= 1, words.utf8.count <= 16_384 else {
            throw OrcaError.malformed("A selection no longer matches the question.")
        }
        return selected
    }

    public static func agentWire(questions: [DecisionQuestion], answers: [String: Self]) throws -> [JSON] {
        var fields: [JSON] = []
        for question in questions {
            let answer = answers[question.id] ?? Self()
            let selected = try answer.checkedOptions(for: question)
            let words = answer.words.trimmingCharacters(in: .whitespacesAndNewlines)
            guard words.isEmpty || question.allowsText,
                  question.multi || selected.count + (words.isEmpty ? 0 : 1) <= 1,
                  question.skippable || !selected.isEmpty || !words.isEmpty else {
                throw OrcaError.malformed("Answer each required question using its available choices.")
            }
            var field: [String: JSON] = ["questionId": .string(question.id),
                                         "optionIds": .array(selected.map { .string($0.id) })]
            if !words.isEmpty { field["other"] = .string(words) }
            fields.append(.object(field))
        }
        guard fields.contains(where: { $0["other"].string != nil || $0["optionIds"].array?.isEmpty == false }) else {
            throw OrcaError.malformed("Enter at least one answer.")
        }
        return fields
    }

    public static func itemWire(questions: [DecisionQuestion], answers: [String: Self],
                                openIDs: Set<String>? = nil) throws -> (text: String, skipped: [Int]) {
        let leads = questions.map { question in
            let line = question.title.split(whereSeparator: \.isNewline).map(String.init)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.first { !$0.isEmpty } ?? ""
            return line.replacingOccurrences(of: #"^(#{1,6}|>|[-*+]|\d+[.)])\s+"#, with: "", options: .regularExpression)
                .replacingOccurrences(of: #"!?\[([^\]]*)\]\([^)]*\)"#, with: "$1", options: .regularExpression)
                .replacingOccurrences(of: #"(\*\*|__)(.+?)\1"#, with: "$2", options: .regularExpression)
        }
        let words = try questions.map { question in
            if let openIDs, !openIDs.contains(question.id) { return "" }
            let answer = answers[question.id] ?? Self()
            let picks = try answer.checkedOptions(for: question).map(\.label)
            return (picks + [answer.words.trimmingCharacters(in: .whitespacesAndNewlines)])
                .filter { !$0.isEmpty }.joined(separator: ", ")
        }
        guard words.contains(where: { !$0.isEmpty }) else { throw OrcaError.malformed("Enter at least one answer.") }
        if words.count == 1 { return (words[0], []) }
        let lines = words.indices.compactMap { index -> String? in
            if words[index].isEmpty {
                return words.indices.contains { $0 > index && leads[$0] == leads[index] && !words[$0].isEmpty }
                    ? "\(leads[index]) →" : nil
            }
            return "\(leads[index]) → \(words[index].replacingOccurrences(of: "\n", with: "\n  "))"
        }
        return (lines.joined(separator: "\n"), words.indices.filter { index in
            words[index].isEmpty && (openIDs?.contains(questions[index].id) ?? true)
        })
    }
}

public struct TerminalTranscript: Sendable {
    public private(set) var rows: [JSON] = []
    public private(set) var notice: String?
    public private(set) var beforeOffset: Int?

    public init() {}

    public mutating func apply(_ frame: JSON) {
        if let message = frame["error"].string ?? frame["message"].string { notice = message }
        guard let messages = frame["messages"].array else { return }
        let append = frame["type"].string == "appended"
        if !append {
            rows = []
            beforeOffset = frame["beforeOffset"].int
        }
        var indices: [String: Int] = [:]
        for (index, row) in rows.enumerated() { if let id = row["id"].string { indices[id] = index } }
        for message in messages {
            guard let id = message["id"].string else { continue }
            if let index = indices[id] { rows[index] = message }
            else { indices[id] = rows.count; rows.append(message) }
        }
        if rows.count > 1000 {
            rows.removeFirst(rows.count - 1000)
            beforeOffset = nil
        }
    }
}
