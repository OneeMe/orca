import SwiftUI
import OrcaCore

#if os(iOS)
import UIKit

public struct InteractiveTerminal: View {
    @Environment(\.scenePhase) private var phase
    @Environment(\.orcaRecovery) private var recovery
    @AppStorage("orca.terminal.renderer") private var engine = TerminalEngine.swiftTerm
    @State private var model: TerminalSessionModel
    @State private var controls = TerminalControls()
    @State private var engineNotice: String?
    private let canvas = Color(red: 13/255, green: 14/255, blue: 16/255)
    private let muted = Color(red: 0.72, green: 0.75, blue: 0.80)

    public init(service: TerminalService, terminal: TerminalRecord) {
        _model = State(initialValue: TerminalSessionModel(terminal: terminal, service: service))
    }

    public var body: some View {
        VStack(spacing: 6) {
            if let notice = model.inputNotice ?? engineNotice ?? model.notice {
                HStack(spacing: 8) {
                    Text(notice).font(.caption).foregroundStyle(muted)
                    Spacer(minLength: 2)
                    if !model.live { Button("重连") { model.restart += 1 }.font(.caption) }
                }.padding(.horizontal, 12).padding(.top, 5)
            }
            if model.projection.truncated {
                Text("宿主已截短历史回滚。").font(.caption2).foregroundStyle(muted)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 12)
            }
            Group {
                switch engine {
                case .swiftTerm:
                    NativeTerminalRenderer(projection: model.projection, controls: controls,
                                           input: { model.enqueue($0, query: $1) }, measure: model.measure)
                case .xterm:
                    WebTerminalRenderer(projection: model.projection, controls: controls,
                                        input: { model.enqueue($0, query: $1) }, measure: model.measure,
                                        failure: {
                                            engineNotice = "xterm.js 无法载入，已切回 SwiftTerm。"
                                            engine = .swiftTerm
                                        })
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity).clipped()
            keys
        }
        .background(canvas)
        .navigationTitle(model.terminal.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Menu("终端设置", systemImage: "ellipsis.circle") {
                    Picker("渲染引擎", selection: $engine) {
                        ForEach(TerminalEngine.allCases, id: \.self) { Text($0.label).tag($0) }
                    }
                    Button("适配手机宽度", systemImage: "arrow.up.left.and.arrow.down.right") {
                        Task { await model.claim() }
                    }.disabled(!model.live)
                    Button("重新连接", systemImage: "arrow.clockwise") { model.restart += 1 }
                }
            }
        }
        .task(id: AttachmentKey(online: phase != .background && recovery.active, restart: model.restart, recovery: recovery.revision)) {
            if phase != .background && recovery.active { await model.stream() }
        }
        .task(id: ResizeKey(grid: model.grid, live: model.live)) { await model.resize() }
    }

    private var keys: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 6) {
                key("Esc", input: .escape)
                key("Tab", input: .tab)
                Button("Ctrl") { model.toggleControl() }
                    .accessibilityAddTraits(model.control ? [.isSelected] : [])
                    .buttonStyle(.plain)
                    .frame(minWidth: 44, minHeight: 38)
                    .background(model.control ? Color.blue.opacity(0.65) : Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
                key("↑", description: "向上", input: .up)
                key("↓", description: "向下", input: .down)
                key("←", description: "向左", input: .left)
                key("→", description: "向右", input: .right)
                Button("粘贴") {
                    if let value = UIPasteboard.general.string { controls.press?(.paste(value)) }
                }
                .buttonStyle(.plain)
                .padding(.horizontal, 10).frame(minHeight: 38)
                .background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
                key("Ctrl+C", description: "中断", input: .interrupt)
                key("键盘", input: .keyboard)
            }
            .fixedSize(horizontal: true, vertical: false)
            .padding(.horizontal, 10)
        }
        .scrollIndicators(.hidden)
        .font(.system(.caption, design: .monospaced).weight(.semibold))
        .padding(.bottom, 3)
        .disabled(!model.live)
    }

    private func key(_ label: String, description: String? = nil, input: TerminalKey) -> some View {
        Button { controls.press?(input) } label: {
            Text(label).padding(.horizontal, 8).frame(minWidth: 38, minHeight: 38)
                .background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
        }.buttonStyle(.plain).accessibilityLabel(description ?? label)
    }

    private struct AttachmentKey: Equatable {
        let online: Bool
        let restart: Int
        let recovery: Int
    }
    private struct ResizeKey: Equatable {
        let grid: TerminalGrid
        let live: Bool
    }
}
#else
public struct InteractiveTerminal: View {
    public init(service: TerminalService, terminal: TerminalRecord) {}
    public var body: some View { Text("交互式终端可在 iOS 使用。") }
}
#endif
