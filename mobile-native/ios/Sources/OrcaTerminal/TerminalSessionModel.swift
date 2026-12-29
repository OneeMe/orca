import Foundation
import Observation
import OrcaCore
import OrcaProtocol

@MainActor @Observable
final class TerminalSessionModel {
    private struct Packet {
        let text: String
        let query: Bool
    }

    let terminal: TerminalRecord
    let service: TerminalService
    private(set) var projection = TerminalProjection()
    private(set) var grid = TerminalGrid(cols: 80, rows: 24)
    private(set) var notice: String?
    private(set) var inputNotice: String?
    private(set) var live = false
    private(set) var control = false
    var restart = 0
    private var subscription: TerminalSubscription?
    private var attempt = UUID()
    private var inputSession: String?
    private var sequence = 1
    private var packets: [Packet] = []
    private var sender: Task<Void, Never>?
    private var userOpen = true
    private var reconnect = false
    private var resumeCandidate: TerminalResume?

    init(terminal: TerminalRecord, service: TerminalService) {
        self.terminal = terminal
        self.service = service
    }

    func stream() async {
        let nonce = UUID()
        attempt = nonce
        live = false
        defer {
            if attempt == nonce {
                live = false
                sender?.cancel()
                sender = nil
                packets.removeAll()
                subscription = nil
            }
        }

        var delay = 1
        while !Task.isCancelled && attempt == nonce {
            var link: TerminalSubscription?
            var refresh = false
            do {
                let offered = resumeCandidate
                let stream = try await service.subscribe(terminal, grid: grid, resume: offered, userOpen: userOpen)
                link = stream
                guard !Task.isCancelled, attempt == nonce else { return }
                resumeCandidate = nil
                subscription = stream
                projection.begin(generation: stream.generation)
                var acknowledged = 0
                for try await message in stream.events {
                    guard !Task.isCancelled && attempt == nonce else { return }
                    let outcome = try projection.apply(message, generation: stream.generation)
                    if outcome == .ended {
                        notice = "终端已退出。"
                        return
                    }
                    if outcome == .refresh {
                        refresh = true
                        break
                    }
                    if outcome == .ready {
                        userOpen = false
                        resumeCandidate = projection.resume
                        let session = try await stream.openInputSession()
                        guard !Task.isCancelled && attempt == nonce else { return }
                        inputSession = session
                        sequence = 1
                        live = true
                        notice = nil
                        delay = 1
                        reconnect = false
                    }
                    if outcome == .changed || outcome == .ready {
                        resumeCandidate = projection.resume
                    }
                    let units = projection.appliedUnits
                    if let token = projection.token, units - acknowledged >= 4096 {
                        try await stream.acknowledge(token, units: units - acknowledged)
                        acknowledged = units
                    }
                }
                if !refresh, !reconnect {
                    notice = "终端流已关闭。"
                    return
                }
            } catch is CancellationError {
                return
            } catch let OrcaError.refused(code, message) {
                if ["no_connected_pty", "terminal_not_found", "forbidden", "terminal_stream"].contains(code) {
                    notice = message
                    return
                }
                notice = message
            } catch {
                if !Task.isCancelled { notice = error.localizedDescription }
            }

            guard attempt == nonce && !Task.isCancelled else { return }
            live = false
            sender?.cancel()
            sender = nil
            packets.removeAll()
            subscription = nil
            if refresh { resumeCandidate = nil }
            if !refresh && !reconnect { await link?.invalidate() }
            reconnect = false
            if notice == nil { notice = refresh ? "正在刷新终端画面…" : "正在重新连接…" }
            try? await Task.sleep(for: .seconds(delay))
            delay = min(8, delay * 2)
        }
    }

    func measure(_ value: TerminalGrid) {
        guard value != grid else { return }
        grid = value
    }

    func resize() async {
        let requested = grid
        guard live, let subscription else { return }
        do {
            try await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled, live, requested == grid else { return }
            _ = try await subscription.resize(requested)
        } catch {
            if !Task.isCancelled { inputNotice = error.localizedDescription }
        }
    }

    func claim() async {
        guard let subscription, live else { return }
        do {
            guard try await subscription.resize(grid, claim: true) else {
                inputNotice = "宿主保留了当前的桌面显示尺寸。"
                return
            }
            inputNotice = nil
        } catch { inputNotice = error.localizedDescription }
    }

    func enqueue(_ text: String, query: Bool = false) {
        guard live, let subscription, !text.isEmpty else { return }
        guard packets.count < 64, text.utf8.count <= 16 * 1024 else {
            inputNotice = "输入缓冲已满或单次输入超过 16 KiB。"
            return
        }
        let input: String
        if control && !query {
            control = false
            input = Self.controlSequence(text)
        } else {
            input = text
        }
        packets.append(Packet(text: input, query: query))
        guard sender == nil else { return }
        let nonce = attempt
        sender = Task { await transmit(subscription, attempt: nonce) }
    }

    func toggleControl() { control.toggle() }

    private func transmit(_ subscription: TerminalSubscription, attempt nonce: UUID) async {
        defer { if nonce == attempt { sender = nil } }
        while live && !Task.isCancelled && nonce == attempt && !packets.isEmpty {
            let packet = packets.removeFirst()
            do {
                try await subscription.send(packet.text, session: inputSession, sequence: sequence, queryReply: packet.query)
                guard nonce == attempt, !Task.isCancelled else { return }
                if !packet.query { sequence += 1; inputNotice = nil }
            } catch {
                guard !Task.isCancelled, nonce == attempt else { return }
                if packet.query { continue }
                inputNotice = error.localizedDescription
                packets.removeAll()
                reconnect = true
                restart += 1
                return
            }
        }
    }

    private static func controlSequence(_ input: String) -> String {
        guard input.utf8.count == 1, let code = input.utf8.first else { return input }
        switch code {
        case 0x20, 0x40...0x5F, 0x61...0x7A:
            return String(UnicodeScalar(code & 0x1F))
        case 0x3F: return "\u{7F}"
        default: return input
        }
    }
}
