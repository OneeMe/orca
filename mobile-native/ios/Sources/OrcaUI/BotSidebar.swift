import SwiftUI
import OrcaCore
import OrcaTransport

struct BotSidebar: View {
    let bots: [Bot]
    let selected: String?
    let activity: BotSidebarActivity
    let pins: Set<String>
    let host: SavedHost
    let hostCount: Int
    let status: LocalizedStringKey
    let connected: Bool
    let section: WorkspaceSection
    let chooseSection: (WorkspaceSection) -> Void
    let showHosts: () -> Void
    let pair: () -> Void
    let showConversations: () -> Void
    let choose: (Bot) -> Void
    let pin: (Bot) -> Void
    @State private var search = false
    @State private var query = ""
    @State private var filter: SidebarFilter = .all
    @FocusState private var searchFocused: Bool
    @Environment(\.verticalSizeClass) private var verticalSize

    private var compactSearch: Bool { verticalSize == .compact && searchFocused }
    private var visible: [Bot] { activity.matching(bots, query: query, filter: filter) }
    private var decisionCount: Int { bots.filter { activity.decisions[$0.id, default: 0] > 0 }.count }
    private var unreadCount: Int { bots.filter { activity.unread[$0.id, default: 0] > 0 }.count }

    var body: some View {
        OrcaColumn {
            if !compactSearch { sections }
            if search {
                HStack {
                    Image(systemName: "magnifyingglass").foregroundStyle(OrcaTheme.muted)
                    TextField("搜索 Bot", text: $query)
                        .focused($searchFocused)
                    if !query.isEmpty {
                        Button("清除搜索", systemImage: "xmark.circle.fill") { query = "" }
                            .labelStyle(.iconOnly)
                            .buttonStyle(.plain)
                    }
                }
                .font(.subheadline)
                .padding(11)
                .orcaGlass(RoundedRectangle(cornerRadius: 13))
                .padding(.horizontal, 16)
                .padding(.bottom, 12)
            }

            if filter != .all {
                Button {
                    filter = .all
                } label: {
                    Label(label(filter), systemImage: "xmark.circle")
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .orcaGlass(Capsule())
                }
                .buttonStyle(.plain)
                .padding(.horizontal, 16)
                .padding(.bottom, 8)
            }

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 5) {
                    let pinned = visible.filter { pins.contains($0.id) }
                    let other = visible.filter { !pins.contains($0.id) }
                    if !pinned.isEmpty {
                        heading("已置顶")
                        ForEach(pinned) { row($0) }
                        if !other.isEmpty {
                            Divider().overlay(OrcaTheme.border).padding(.vertical, 10)
                        }
                    }
                    if !other.isEmpty {
                        heading("全部 Bot")
                        ForEach(other) { row($0) }
                    }
                    if visible.isEmpty {
                        Text(query.isEmpty && filter == .all ? "没有 Bot" : "没有匹配的 Bot")
                            .font(.subheadline)
                            .foregroundStyle(OrcaTheme.muted)
                            .padding(.vertical, 16)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 10)
            }
            .scrollDismissesKeyboard(.interactively)
            .clipped()
        } controls: {
            if filter == .all && (decisionCount > 0 || unreadCount > 0) {
                Button {
                    filter = decisionCount > 0 ? .decisions : .unread
                } label: {
                    Label(decisionCount > 0 ? "\(decisionCount) 个待决定" : "\(unreadCount) 个未读",
                          systemImage: "chevron.down")
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 9)
                        .foregroundStyle(OrcaTheme.canvas)
                        .background(OrcaTheme.blue, in: Capsule())
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .frame(maxWidth: .infinity)
            }
            if !compactSearch { footer }
        }
        .frame(maxHeight: .infinity)
        .background(OrcaTheme.sidebar)
        .toolbar { tools }
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .accessibilityIdentifier("bot-sidebar")
    }

    private var sections: some View {
        HStack(spacing: 5) {
            ForEach(WorkspaceSection.allCases) { item in
                Button { chooseSection(item) } label: {
                    VStack(spacing: 4) {
                        Image(systemName: item.icon)
                        Text(item.label).lineLimit(1).minimumScaleFactor(0.7)
                    }
                    .font(.caption.weight(.medium))
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .background(section == item ? OrcaTheme.selected : .clear, in: RoundedRectangle(cornerRadius: 12))
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(section == item ? [.isSelected] : [])
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }

    @ToolbarContentBuilder private var tools: some ToolbarContent {
        ToolbarItem(placement: .primaryAction) {
            Button(search ? "收起搜索" : "搜索 Bot", systemImage: search ? "xmark" : "magnifyingglass") {
                search.toggle()
                searchFocused = search
                if !search { query = "" }
            }
        }
        ToolbarItem(placement: .primaryAction) {
            Menu("筛选 Bot", systemImage: "line.3.horizontal.decrease") {
                Picker("筛选 Bot", selection: $filter) {
                    ForEach(SidebarFilter.allCases, id: \.self) { option in
                        Text(label(option)).tag(option)
                    }
                }
            }
        }
        ToolbarItem(placement: .primaryAction) {
            Menu("添加", systemImage: "plus") {
                if selected != nil {
                    Button("新建或切换会话", systemImage: "bubble.left.and.bubble.right", action: showConversations)
                }
                Button("配对新宿主", systemImage: "desktopcomputer", action: pair)
            }
        }
    }

    private func heading(_ title: LocalizedStringKey) -> some View {
        Text(title).font(.caption.weight(.semibold))
            .foregroundStyle(OrcaTheme.muted)
            .padding(.leading, 9)
            .padding(.bottom, 4)
            .accessibilityAddTraits(.isHeader)
    }

    private func row(_ bot: Bot) -> some View {
        let unread = activity.unread[bot.id, default: 0]
        let decisions = activity.decisions[bot.id, default: 0]
        return Button {
            choose(bot)
        } label: {
            HStack(spacing: 11) {
                OrcaAvatar(name: bot.name, size: 32)
                Text(bot.name).font(.subheadline.weight(.semibold)).lineLimit(2)
                Spacer(minLength: 4)
                if unread > 0 || decisions > 0 {
                    Circle()
                        .fill(OrcaTheme.blue)
                        .frame(width: decisions > 0 ? 9 : 7, height: decisions > 0 ? 9 : 7)
                        .accessibilityLabel(decisions > 0 ? "待决定" : "未读")
                }
            }
            .frame(minHeight: 48)
            .padding(.horizontal, 9)
            .background(bot.id == selected ? OrcaTheme.selected : Color.clear,
                        in: RoundedRectangle(cornerRadius: 14))
            .contentShape(Rectangle())
        }
        .foregroundStyle(OrcaTheme.ink)
        .buttonStyle(.plain)
        .accessibilityAddTraits(bot.id == selected ? .isSelected : [])
        .contextMenu {
            Button(pins.contains(bot.id) ? "取消置顶" : "置顶",
                   systemImage: pins.contains(bot.id) ? "pin.slash" : "pin") { pin(bot) }
        }
    }

    private var footer: some View {
        HStack(spacing: 8) {
            Button(action: showHosts) {
                HStack(spacing: 8) {
                    OrcaAvatar(name: host.name, size: 31, host: true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(host.name).font(.caption.weight(.semibold)).lineLimit(1)
                        HStack(spacing: 4) {
                            Circle().fill(connected ? Color.mint : OrcaTheme.muted).frame(width: 5, height: 5)
                            Text(status).font(.caption2).foregroundStyle(OrcaTheme.muted)
                        }
                    }
                    Spacer(minLength: 0)
                }
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("宿主与连接")
            HStack(spacing: 0) {
                Button(action: showHosts) {
                    Label("\(hostCount)", systemImage: "desktopcomputer")
                        .font(.caption.weight(.semibold))
                        .padding(.leading, 10)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("\(hostCount) 台已配对宿主")
                Button(action: pair) {
                    Image(systemName: "plus").font(.system(size: 13, weight: .semibold))
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("配对宿主")
            }
            .buttonStyle(.plain)
            .orcaGlass(Capsule())
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private func label(_ filter: SidebarFilter) -> LocalizedStringKey {
        switch filter {
        case .all: "全部"
        case .decisions: "待决定"
        case .unread: "未读"
        }
    }
}
