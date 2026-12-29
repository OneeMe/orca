import Foundation
import OrcaProtocol

public struct TerminalResume: Equatable, Sendable {
    public let token: String
    public let units: Int
}

public enum TerminalRenderEvent: Equatable, Sendable {
    case resize(TerminalGrid)
    case bytes(Data)
}

public struct TerminalProjection: Sendable {
    public enum Outcome: Equatable { case ignored, changed, ready, ended, refresh }
    public private(set) var render: [TerminalRenderEvent] = []
    public private(set) var revision = 0
    public private(set) var ready = false
    public private(set) var resumed = false
    public private(set) var truncated = false
    public private(set) var appliedUnits = 0
    public private(set) var token: String?
    private var generation: UInt64 = 0
    private var binaryID: UInt32?
    private var snapshot: (meta: JSON, bytes: Data)?
    private var retainedBytes = 0

    public init() {}

    public var resume: TerminalResume? {
        guard let token, ready, snapshot == nil else { return nil }
        return TerminalResume(token: token, units: appliedUnits)
    }

    public mutating func begin(generation: UInt64) {
        self.generation = generation
        ready = false
        resumed = false
        snapshot = nil
        binaryID = nil
        token = nil
        appliedUnits = 0
    }

    public mutating func apply(_ event: PTYWireEvent, generation: UInt64) throws -> Outcome {
        guard self.generation == generation else { return .ignored }
        switch event {
        case let .rpc(reply):
            switch reply["type"].string {
            case "subscribed":
                binaryID = reply["streamId"].int.flatMap(UInt32.init(exactly:))
                token = reply["outputAck"].bool == true ? reply["streamToken"].string : nil
                if reply["resumed"].bool == true {
                    guard !render.isEmpty, token != nil else { return .refresh }
                    resized(reply)
                    ready = true
                    resumed = true
                    return .ready
                }
                if binaryID == nil {
                    if let lines = reply["lines"].array, !lines.isEmpty { return replace(reply, with: history(lines)) }
                    if reply["truncated"].bool == true { return replace(reply, with: Data()) }
                }
                return .ignored
            case "scrollback":
                let data = reply["serialized"].string.map { Data($0.utf8) } ?? history(reply["lines"].array ?? [])
                return replace(reply, with: data)
            case "data":
                guard let chunk = reply["chunk"].string else { return .refresh }
                return append(Data(chunk.utf8))
            case "resized", "fit-override-changed":
                resized(reply)
                return .changed
            case "end": return .ended
            case "error":
                throw OrcaError.refused(code: "terminal_stream", message: reply["message"].string ?? "终端流已结束。")
            default: return .ignored
            }
        case let .frame(frame):
            guard frame.streamID == binaryID else { return .ignored }
            switch frame.opcode {
            case .snapshotStart:
                guard snapshot == nil else { return .refresh }
                snapshot = (try JSON.parse(frame.payload), Data())
                return .ignored
            case .snapshotChunk:
                guard var building = snapshot, building.bytes.count + frame.payload.count <= 768 * 1024 else { return .refresh }
                snapshot = nil
                building.bytes.append(frame.payload)
                snapshot = building
                return .ignored
            case .snapshotEnd:
                guard let snapshot else { return .refresh }
                self.snapshot = nil
                return replace(snapshot.meta, with: snapshot.bytes)
            case .output: return append(frame.payload)
            case .outputSpan:
                let payload = try JSON.parse(frame.payload)
                guard let text = payload["data"].string else { return .refresh }
                return append(Data(text.utf8))
            case .resized:
                resized(try JSON.parse(frame.payload))
                return .changed
            case .metadata: return .ignored
            case .error:
                throw OrcaError.refused(code: "terminal_stream", message: String(decoding: frame.payload, as: UTF8.self))
            }
        }
    }

    private mutating func append(_ data: Data) -> Outcome {
        guard ready, snapshot == nil, render.count < 8192, retainedBytes + data.count <= 2 * 1024 * 1024 else {
            return .refresh
        }
        if !data.isEmpty {
            retainedBytes += data.count
            if token != nil { appliedUnits += String(decoding: data, as: UTF8.self).utf16.count }
            render.append(.bytes(data))
        }
        return .changed
    }

    private mutating func replace(_ meta: JSON, with data: Data) -> Outcome {
        guard data.count <= 768 * 1024 else { return .refresh }
        revision += 1
        render = []
        resized(meta)
        render.append(.bytes(data))
        retainedBytes = data.count
        let wasReady = ready
        ready = true
        truncated = meta["truncated"].bool == true || meta["truncatedByByteBudget"].bool == true
        return wasReady ? .changed : .ready
    }

    private mutating func resized(_ meta: JSON) {
        guard let grid = TerminalGrid(meta) else { return }
        if render.last != .resize(grid) { render.append(.resize(grid)) }
    }

    private func history(_ lines: [JSON]) -> Data {
        Data(lines.compactMap(\.string).joined(separator: "\r\n").utf8)
    }
}
