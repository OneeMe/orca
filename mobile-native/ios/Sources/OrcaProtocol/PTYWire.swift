import Foundation

public enum PTYWireEvent: Sendable {
    case rpc(JSON)
    case frame(PTYFrame)
}

public struct PTYFrame: Sendable, Equatable {
    public enum Opcode: UInt8, Sendable {
        case output = 1, snapshotStart = 2, snapshotChunk = 3, snapshotEnd = 4
        case resized = 5, error = 6, metadata = 12, outputSpan = 15
    }

    public let streamID: UInt32
    public let opcode: Opcode
    public let payload: Data

    public static func streamID(_ data: Data) -> UInt32? {
        guard data.count >= 16, data[data.startIndex] == 0x74, data[data.startIndex + 1] == 1 else { return nil }
        return data.dropFirst(4).prefix(4).enumerated().reduce(UInt32(0)) {
            $0 | UInt32($1.element) << ($1.offset * 8)
        }
    }

    public init(_ data: Data) throws {
        guard let streamID = Self.streamID(data), streamID != 0,
              let opcode = Opcode(rawValue: data[data.startIndex + 2]), data.count <= 1024 * 1024 + 16 else {
            throw OrcaError.malformed("Invalid PTY stream frame.")
        }
        self.streamID = streamID
        self.opcode = opcode
        payload = Data(data.dropFirst(16))
    }
}
