import Foundation

public enum JSON: Codable, Equatable, Sendable {
    case null, bool(Bool), integer(Int), number(Double), string(String), array([JSON]), object([String: JSON])

    public init(from decoder: any Decoder) throws {
        let value = try decoder.singleValueContainer()
        if value.decodeNil() { self = .null }
        else if let boolean = try? value.decode(Bool.self) { self = .bool(boolean) }
        else if let integer = try? value.decode(Int.self) { self = .integer(integer) }
        else if let number = try? value.decode(Double.self) { self = .number(number) }
        else if let string = try? value.decode(String.self) { self = .string(string) }
        else if let array = try? value.decode([JSON].self) { self = .array(array) }
        else { self = .object(try value.decode([String: JSON].self)) }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case let .bool(value): try container.encode(value)
        case let .integer(value): try container.encode(value)
        case let .number(value): try container.encode(value)
        case let .string(value): try container.encode(value)
        case let .array(value): try container.encode(value)
        case let .object(value): try container.encode(value)
        }
    }

    public subscript(key: String) -> JSON {
        object?[key] ?? .null
    }

    public var string: String? { if case let .string(value) = self { value } else { nil } }
    public var int: Int? { if case let .integer(value) = self { value } else { nil } }
    public var bool: Bool? { if case let .bool(value) = self { value } else { nil } }
    public var array: [JSON]? { if case let .array(value) = self { value } else { nil } }
    public var object: [String: JSON]? { if case let .object(value) = self { value } else { nil } }

    public func data() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        return try encoder.encode(self)
    }

    public static func parse(_ data: Data) throws -> JSON {
        try JSONDecoder().decode(JSON.self, from: data)
    }
}

public enum OrcaError: LocalizedError, Equatable, Sendable {
    case malformed(String)
    case incompatible(String)
    case refused(code: String, message: String)
    case disconnected
    case deliveryUnknown
    case timedOut

    public var errorDescription: String? {
        switch self {
        case let .malformed(description), let .incompatible(description): description
        case let .refused(_, message): message
        case .disconnected: "The host connection is closed."
        case .deliveryUnknown: "The host may have received this change. Check its current state before retrying."
        case .timedOut: "The host did not respond in time."
        }
    }
}
