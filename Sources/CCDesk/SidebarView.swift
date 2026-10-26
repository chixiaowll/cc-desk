import SwiftUI
import AppKit
import CCDeskCore

/// 侧栏：自绘的目录分组 + 会话行（ScrollView + LazyVStack，以便精确控制间距与悬停），底部汇总。
struct SidebarView: View {
    @ObservedObject var model: AppModel
    /// 每秒走一次的时钟（会话行的相对时间）；只有侧栏观察它。
    @ObservedObject private var clock: AppClock
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject private var themes = ThemeStore.shared

    init(model: AppModel) {
        self.model = model
        _clock = ObservedObject(wrappedValue: model.clock)
    }

    var body: some View {
        let theme = themes.theme(for: colorScheme)
        let groups = model.groups
        let layout = SidebarLayout.build(groups, now: clock.now)
        VStack(spacing: 0) {
            // 上面是稳定的全部会话列表，底部是最近活跃快捷栏（离鼠标近，⌘1–9、⌘[ / ⌘] 只在这里切换；设计 §37）。
            SidebarSplit(showsBottom: !groups.isEmpty, theme: theme) {
                OthersPane(model: model, layout: layout, isEmpty: groups.isEmpty, now: clock.now, theme: theme)
                    .equatable()
            } bottom: {
                RecentDock(model: model, rows: layout.recent, now: clock.now, theme: theme)
                    .equatable()
            }
            SidebarFooter(rows: groups.flatMap(\.rows), usage: model.claudeUsage, now: clock.now, theme: theme,
                          tokens: model.tokenOverview,
                          onOpenUsage: { model.refreshUsageNow(); model.refreshTokens(force: true) })
        }
        .background(theme.side.ignoresSafeArea())
        .toolbar {
            ToolbarItem {
                Button { model.showNewSession = true } label: { Image(systemName: "plus") }
                    .help(L("toolbar.newSession.help"))
            }
            ToolbarItem {
                Button { model.newTerminalHere() } label: { Image(systemName: "terminal") }
                    .help(L("toolbar.newTerminal.help"))
            }
            ToolbarItem {
                Button { model.showHistoryPalette = true } label: { Image(systemName: "clock") }
                    .help(L("toolbar.history.help"))
            }
            ToolbarItem {
                Button { model.skills.showWindow() } label: { Image(systemName: "books.vertical") }
                    .help(L("toolbar.skills.help"))
            }
            ToolbarItem { AssistantResultsButton(work: model.work, companion: model.companion) }
        }
    }
}

/// 侧栏主体（设计 §37）：上面「全部会话」列表铺满，底部「最近活跃」快捷栏按内容自适应高度——最多占到拖分割线
/// 设定的比例（默认一半，20%–80%），会话少时自动变矮、把高度还给上面的列表。拖动中的比例放在 @State，松手才写进
/// UserDefaults；两部分内容是 Equatable 视图，高度变化不会让每一行重新计算，拖起来不卡。
struct SidebarSplit<Top: View, Bottom: View>: View {
    let showsBottom: Bool
    let theme: Theme
    let top: Top
    let bottom: Bottom

    @AppStorage("sidebarRecentRatio") private var storedRatio: Double = 0.5
    @State private var dragRatio: Double?
    @State private var dragStart: Double?
    /// 快捷栏内容需要的高度（由 RecentDock 量出来报上来）。
    @State private var bottomIdeal: CGFloat?
    @Environment(\.uiScale) private var uiScale

    init(showsBottom: Bool, theme: Theme, @ViewBuilder top: () -> Top, @ViewBuilder bottom: () -> Bottom) {
        self.showsBottom = showsBottom
        self.theme = theme
        self.top = top()
        self.bottom = bottom()
    }

    var body: some View {
        GeometryReader { proxy in
            let total = max(0, proxy.size.height - SidebarSplitHandle.height)
            let limit = total * (dragRatio ?? storedRatio)
            let height = max(min(limit, bottomIdeal ?? limit), min(uiScale.metric(64), total))
            VStack(spacing: 0) {
                top.frame(maxHeight: .infinity)
                if showsBottom {
                    SidebarSplitHandle(theme: theme, onDrag: { dy in
                        guard total > 0 else { return }
                        // 从当前实际高度开始算（内容少时快捷栏比设定的比例矮）；往上拖（dy 为负）变高。
                        let base = dragStart ?? Double(height / total)
                        if dragStart == nil { dragStart = base }
                        dragRatio = min(max(base - Double(dy) / total, 0.2), 0.8)
                    }, onEnd: {
                        if let dragRatio { storedRatio = dragRatio }
                        dragRatio = nil
                        dragStart = nil
                    }, onDoubleClick: { storedRatio = 0.5 })
                    bottom.frame(height: height)
                }
            }
        }
        .onPreferenceChange(RecentDockHeightKey.self) { bottomIdeal = $0 }
    }
}

/// 快捷栏把内容需要的高度报给 SidebarSplit。
struct RecentDockHeightKey: PreferenceKey {
    static let defaultValue: CGFloat? = nil
    static func reduce(value: inout CGFloat?, nextValue: () -> CGFloat?) { value = nextValue() ?? value }
}

/// 上面「全部会话」：所有会话按目录分组（单会话目录合并成一行），超过 24 小时没动的收进「不活跃」。
/// 会话不会因为变活跃而挪走，位置稳定。
struct OthersPane: View, Equatable {
    @ObservedObject var model: AppModel
    let layout: SidebarLayout.Result
    let isEmpty: Bool
    let now: Date
    let theme: Theme

    /// 只比较外部传入的内容（模型的变化由 @ObservedObject 自己触发重绘）。
    static func == (lhs: OthersPane, rhs: OthersPane) -> Bool {
        lhs.model === rhs.model && lhs.layout == rhs.layout && lhs.isEmpty == rhs.isEmpty && lhs.now == rhs.now
            && lhs.theme.id == rhs.theme.id && lhs.theme.isDark == rhs.theme.isDark
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 2) {
                if !isEmpty {
                    PaneSectionTitle(text: L("sidebar.others"), count: layout.others.reduce(0) { $0 + $1.rows.count }
                                         + layout.inactive.reduce(0) { $0 + $1.rows.count },
                                     icon: "folder", tint: theme.fg3, theme: theme)
                }
                groupList(layout.others)
                if !layout.inactive.isEmpty {
                    InactiveSectionHeader(count: layout.inactive.reduce(0) { $0 + $1.rows.count },
                                          expanded: model.inactiveExpanded, theme: theme) {
                        withAnimation(.easeInOut(duration: 0.15)) { model.inactiveExpanded.toggle() }
                    }
                    .padding(.top, layout.others.isEmpty ? 0 : 6)
                    if model.inactiveExpanded { groupList(layout.inactive) }
                }
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 12)
        }
        .overlay {
            if isEmpty {
                Text(L("sidebar.empty"))
                    .uiFont(size: 12)
                    .multilineTextAlignment(.center)
                    .foregroundStyle(theme.fg3)
            }
        }
    }

    /// 一串目录：只有一个会话的目录合并成一行（设计 §35），其余照旧「目录行 + 会话行」。
    @ViewBuilder
    private func groupList(_ groups: [SessionGroup]) -> some View {
        ForEach(Array(groups.enumerated()), id: \.element.id) { index, group in
            if group.rows.count == 1, let row = group.rows.first {
                SingleSessionGroupRow(model: model, group: group, row: row, now: now, theme: theme)
                    .padding(.bottom, 2)
            } else {
                let collapsed = model.collapsed.contains(group.id)
                let previousExpanded = index > 0 && groups[index - 1].rows.count > 1 && !model.collapsed.contains(groups[index - 1].id)
                GroupSectionView(model: model, group: group, collapsed: collapsed, now: now, theme: theme)
                    .padding(.top, previousExpanded ? 2 : 0)
                    .padding(.bottom, collapsed ? 0 : 8)
            }
        }
    }
}

/// 底部「最近活跃」快捷栏（设计 §37）：一行一个会话（状态点 + 名字 + 项目，右侧状态或时间），和上面两行的会话卡片
/// 形状不同，一眼分得开；底色与详情区、标题栏的会话标签一致。⌘1–9 按这里从上到下编号，⌘[ / ⌘] 也只在这里循环。
struct RecentDock: View, Equatable {
    @ObservedObject var model: AppModel
    let rows: [SidebarRow]
    let now: Date
    let theme: Theme
    @Environment(\.uiScale) private var uiScale

    static func == (lhs: RecentDock, rhs: RecentDock) -> Bool {
        lhs.model === rhs.model && lhs.rows == rhs.rows && lhs.now == rhs.now
            && lhs.theme.id == rhs.theme.id && lhs.theme.isDark == rhs.theme.isDark
    }

    var body: some View {
        let header = uiScale.metric(28)
        VStack(alignment: .leading, spacing: 0) {
            PaneSectionTitle(text: L("sidebar.recent"), count: rows.count, icon: "bolt.fill", tint: theme.accent,
                             trailing: rows.isEmpty ? nil : L("sidebar.recent.shortcuts"), theme: theme)
                .padding(.horizontal, 12)
                .frame(height: header)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 1) {
                    ForEach(rows) { row in
                        RecentDockRow(model: model, row: row, now: now, theme: theme)
                    }
                    if rows.isEmpty {
                        Text(L("sidebar.recent.empty"))
                            .uiFont(size: 11.5)
                            .foregroundStyle(theme.fg3)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 8)
                .background(GeometryReader { proxy in
                    Color.clear.preference(key: RecentDockHeightKey.self, value: proxy.size.height + header)
                })
            }
        }
        .background(theme.main)
    }
}

/// 快捷栏里的一行（30pt）：状态点、会话名、项目名；右侧在处理 / 等批准时显示彩色状态，否则显示时间；
/// 按住 ⌘ 时换成编号。点一下切过去，右键菜单与侧栏行相同，也可以拖进分屏。
struct RecentDockRow: View {
    @ObservedObject var model: AppModel
    let row: SidebarRow
    let now: Date
    let theme: Theme
    @State private var hovering = false
    @Environment(\.uiScale) private var uiScale

    var body: some View {
        let selected = row.id == model.selectedID
        let status = row.session.status
        HStack(spacing: 8) {
            PaneStatusDot(row: row, theme: theme)
            Text(row.displayName)
                .uiFont(size: 12.5, weight: selected || row.showsUnread ? .semibold : .medium)
                .foregroundStyle(theme.fg1)
                .lineLimit(1)
                .truncationMode(.tail)
                .layoutPriority(1)
            Text(row.groupTitle)
                .uiFont(size: 11)
                .foregroundStyle(theme.fg3)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 4)
            if model.commandHeld, let number = model.shortcutNumber(of: row.id) {
                Text("⌘\(number)")
                    .uiFont(size: 10.5, weight: .semibold, monospacedDigit: true)
                    .foregroundStyle(theme.chipWorkFg)
                    .padding(.horizontal, 5)
                    .frame(height: uiScale.metric(16))
                    .background(Capsule().fill(theme.accent))
            } else if status.isWaiting {
                Text(row.statusLabel).uiFont(size: 10.5, weight: .semibold).foregroundStyle(theme.pillWaitBg)
            } else if status == .working {
                Text(row.statusLabel).uiFont(size: 10.5, weight: .semibold).foregroundStyle(theme.dot)
            } else if row.showsUnread {
                Text(L("status.done")).uiFont(size: 10.5, weight: .semibold).foregroundStyle(theme.unread)
            } else {
                Text(RelativeTime.short(from: row.session.statusChangedAt, now: now))
                    .uiFont(size: 10.5, monospacedDigit: true)
                    .foregroundStyle(theme.fg3)
            }
        }
        .padding(.horizontal, 10)
        .frame(height: uiScale.metric(30))
        .background(RoundedRectangle(cornerRadius: 7).fill(selected ? theme.sel : hovering ? theme.hover : Color.clear))
        .overlay { if selected { RoundedRectangle(cornerRadius: 7).strokeBorder(theme.selLine, lineWidth: 1) } }
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .onTapGesture { model.activate(row) }
        .contextMenu { RowMenu(model: model, row: row) }
        .draggable("row:\(row.id)")
        .help(row.tooltip)
    }
}

/// 列表和快捷栏之间的分界（快捷栏的上沿）：一道细线 + 中间的小把手（主题强调色）；上下拖动调整快捷栏最多占的
/// 高度（20%–80%，默认 50%；往上拖变高），双击回到一半。
struct SidebarSplitHandle: View {
    static let height: CGFloat = 9

    let theme: Theme
    /// 相对按下时的位移（向下为正）。
    let onDrag: (CGFloat) -> Void
    let onEnd: () -> Void
    let onDoubleClick: () -> Void

    var body: some View {
        ZStack(alignment: .top) {
            theme.main
            theme.line.frame(height: 1)
            Capsule().fill(theme.accent.opacity(0.75)).frame(width: 30, height: 4).padding(.top, 3)
            ResizeHandle(vertical: true, onDrag: onDrag, onEnd: { _ in onEnd() }, onDoubleClick: onDoubleClick)
        }
        .frame(height: Self.height)
        .help(L("sidebar.split.help"))
    }
}

/// 栏标题：图标 +「最近活跃 3」「全部会话 18」，右侧可带一句淡色提示（如「⌘1–9」）。
struct PaneSectionTitle: View {
    let text: String
    let count: Int
    let icon: String
    let tint: Color
    var trailing: String? = nil
    let theme: Theme
    @Environment(\.uiScale) private var uiScale

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: icon).uiFont(size: 10.5, weight: .semibold).foregroundStyle(tint)
            Text(text).uiFont(size: 12, weight: .semibold).foregroundStyle(theme.fg2)
            if count > 0 {
                Text("\(count)").uiFont(size: 10.5, weight: .semibold, monospacedDigit: true).foregroundStyle(theme.fg3)
                    .padding(.horizontal, 5)
                    .background(Capsule().fill(theme.chip))
            }
            Spacer()
            if let trailing {
                Text(trailing).uiFont(size: 10.5, monospacedDigit: true).foregroundStyle(theme.fg3)
            }
        }
        .padding(.horizontal, 10)
        .frame(height: uiScale.metric(28))
    }
}

/// 「不活跃 · N」分区标题：整行点击展开 / 收起。
struct InactiveSectionHeader: View {
    let count: Int
    let expanded: Bool
    let theme: Theme
    let toggle: () -> Void
    @State private var hovering = false
    @Environment(\.uiScale) private var uiScale

    var body: some View {
        Button(action: toggle) {
            HStack(spacing: 6) {
                Image(systemName: "chevron.right")
                    .uiFont(size: 9, weight: .semibold)
                    .rotationEffect(.degrees(expanded ? 90 : 0))
                    .foregroundStyle(theme.fg3)
                    .frame(width: 12)
                Text(L("sidebar.inactive", count))
                    .uiFont(size: 11.5, weight: .semibold)
                    .foregroundStyle(theme.fg3)
                Spacer()
            }
            .padding(.horizontal, 10)
            .frame(height: uiScale.metric(26))
            .background(RoundedRectangle(cornerRadius: 7).fill(hovering ? theme.hover : Color.clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(L("sidebar.inactive.help"))
    }
}

/// 只有一个会话的目录：不单独占目录行，直接一行会话（第二行开头带项目名）。目录行上的操作（在此目录新建、
/// 历史、上下移动）放进右键菜单；拖拽这一行到别的目录行 / 会话行上即移动整个目录。
struct SingleSessionGroupRow: View {
    @ObservedObject var model: AppModel
    let group: SessionGroup
    let row: SidebarRow
    let now: Date
    let theme: Theme
    /// 上栏里的行不参与目录排序（拖它只用来放进分屏）。
    var reorderable = true
    @AppStorage(SidebarModelPreference.defaultsKey) private var showModel = true
    @State private var dropTargeted = false

    private var isTerminals: Bool { group.id == SidebarBuilder.terminalsGroupID }

    /// 第二行开头的名字：项目名（worktree 带分支）；终端组里的终端显示它所在的目录名。
    private var projectName: String {
        if isTerminals { return row.groupTitle }
        return group.branch.map { "\(group.title) (\($0))" } ?? group.title
    }

    var body: some View {
        SessionRowView(row: row, selected: row.id == model.selectedID, now: now,
                       appIcon: HostApps.icon(appPath: model.hostAppPaths[row.id], host: row.session.host),
                       theme: theme,
                       onResume: row.session.host.isEmbedded && row.session.status == .ended
                           && !model.isResumingEnded(row) ? { model.resumeEnded(row) } : nil,
                       showAgentLabel: model.showAgentLabel,
                       showModel: showModel,
                       detached: row.session.host.terminalID.map(model.isDetached) ?? false,
                       tokens: model.tokenTooltip(for: row),
                       projectName: projectName)
            .onTapGesture { model.activate(row) }
            .contextMenu {
                RowMenu(model: model, row: row)
                Divider()
                if isTerminals {
                    Button(L("newTerminal.title")) { model.newSession(cwd: row.session.cwd, kind: .other) }
                } else {
                    Menu(L("sidebar.newInProject", group.title)) { AgentLaunchMenu(model: model, cwd: group.id) }
                    Button(L("sidebar.history.help")) { model.showHistoryPalette = true }
                }
                if reorderable { MoveMenu { model.moveGroup(group.id, $0) } }
            }
            .draggable("row:\(row.id)")
            .dropDestination(for: String.self) { items, _ in
                reorderable ? (items.first.map { model.dropForReorder($0, ontoGroup: group.id, ontoRow: nil) } ?? false) : false
            } isTargeted: { dropTargeted = reorderable && $0 }
            .overlay(alignment: .top) { DropMarker(visible: dropTargeted, theme: theme) }
            .help((isTerminals ? row.session.cwd : group.id).replacingOccurrences(of: NSHomeDirectory(), with: "~"))
    }
}

/// 一个目录分组：28pt 目录行 + （展开时）缩进 16pt 的会话行。
struct GroupSectionView: View {
    @ObservedObject var model: AppModel
    let group: SessionGroup
    let collapsed: Bool
    let now: Date
    let theme: Theme
    @AppStorage(SidebarModelPreference.defaultsKey) private var showModel = true
    /// 拖动中悬停的会话行（顶部显示插入标记）。
    @State private var dropTarget: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            GroupHeaderView(model: model, group: group, collapsed: collapsed, theme: theme)
            if !collapsed {
                let showAgentLabel = model.showAgentLabel
                VStack(alignment: .leading, spacing: 1) {
                    ForEach(group.rows) { row in
                        SessionRowView(row: row, selected: row.id == model.selectedID, now: now,
                                       appIcon: HostApps.icon(appPath: model.hostAppPaths[row.id], host: row.session.host),
                                       theme: theme,
                                       onResume: row.session.host.isEmbedded && row.session.status == .ended
                                           && !model.isResumingEnded(row) ? { model.resumeEnded(row) } : nil,
                                       showAgentLabel: showAgentLabel,
                                       showModel: showModel,
                                       detached: row.session.host.terminalID.map(model.isDetached) ?? false,
                                                       tokens: model.tokenTooltip(for: row),
                                       projectName: group.id == SidebarBuilder.terminalsGroupID ? row.groupTitle : nil)
                            .onTapGesture { model.activate(row) }
                            .contextMenu {
                                RowMenu(model: model, row: row)
                                if group.rows.count > 1 {
                                    Divider()
                                    MoveMenu { model.moveRow(row, $0) }
                                }
                            }
                            .draggable("row:\(row.id)")
                            .dropDestination(for: String.self) { items, _ in
                                items.first.map { model.dropForReorder($0, ontoGroup: nil, ontoRow: row.id) } ?? false
                            } isTargeted: { on in
                                if on { dropTarget = row.id } else if dropTarget == row.id { dropTarget = nil }
                            }
                            .overlay(alignment: .top) { DropMarker(visible: dropTarget == row.id, theme: theme) }
                    }
                }
                .padding(.leading, 16)
            }
        }
    }
}

/// 右键菜单「移动」：移到最上 / 上移 / 下移 / 移到最下（也可以直接拖拽）。
struct MoveMenu: View {
    let action: (SidebarOrder.Move) -> Void

    var body: some View {
        Menu(L("sidebar.move")) {
            Button(L("sidebar.move.top")) { action(.top) }
            Button(L("sidebar.move.up")) { action(.up) }
            Button(L("sidebar.move.down")) { action(.down) }
            Button(L("sidebar.move.bottom")) { action(.bottom) }
        }
    }
}

/// 目录行：整行点击切换折叠；悬停时历史 / 新建按钮浮在计数位置上（不重排、不挤压名字）。
struct GroupHeaderView: View {
    @ObservedObject var model: AppModel
    let group: SessionGroup
    let collapsed: Bool
    let theme: Theme
    @State private var hovering = false
    @State private var showHistory = false
    @State private var dropTargeted = false
    @Environment(\.uiScale) private var uiScale

    private var allMissing: Bool {
        group.rows.allSatisfy {
            if case .missing = $0.session.host { return true }
            return false
        }
    }

    private var showActions: Bool { hovering || showHistory }

    var body: some View {
        GroupHeaderLabel(group: group, collapsed: collapsed, countsHidden: showActions, theme: theme)
        .background(RoundedRectangle(cornerRadius: 8).fill(showActions ? theme.hover : Color.clear))
        .overlay(alignment: .trailing) {
            if showActions {
                actions.padding(.trailing, uiScale.metric(22))
            }
        }
        .contentShape(Rectangle())
        .onTapGesture { toggle() }
        .onHover { hovering = $0 }
        .help(group.id == SidebarBuilder.terminalsGroupID ? L("group.terminals.help") : group.id.replacingOccurrences(of: NSHomeDirectory(), with: "~"))
        .contextMenu {
            MoveMenu { model.moveGroup(group.id, $0) }
        }
        .draggable("group:\(group.id)")
        .dropDestination(for: String.self) { items, _ in
            items.first.map { model.dropForReorder($0, ontoGroup: group.id, ontoRow: nil) } ?? false
        } isTargeted: { dropTargeted = $0 }
        .overlay(alignment: .top) { DropMarker(visible: dropTargeted, theme: theme) }
    }

    private var actions: some View {
        HStack(spacing: 2) {
            if !model.history(forRoot: group.id).isEmpty {
                SidebarIconButton(systemName: "clock", help: L("sidebar.history.help"), on: showHistory, theme: theme) {
                    if !showHistory { model.refreshHistory() }
                    showHistory.toggle()
                }
                .popover(isPresented: $showHistory, arrowEdge: .trailing) {
                    HistoryPopover(
                        model: model, root: group.id, title: group.title,
                        onSearchAll: {
                            showHistory = false
                            model.showHistoryPalette = true
                        },
                        onResume: { item in
                            showHistory = false
                            model.resumeHistory(item)
                        })
                    .uiScaleRoot()
                }
            }
            if group.id == SidebarBuilder.terminalsGroupID {
                SidebarIconButton(systemName: "plus", help: L("toolbar.newTerminal.help"), theme: theme) {
                    model.newTerminalHere()
                }
            } else if !allMissing {
                SidebarIconButton(systemName: "plus",
                                  help: L("sidebar.newInGroup.help", group.title, model.lastAgent.displayName),
                                  theme: theme) {
                    model.newSession(cwd: group.id)
                }
                .contextMenu { AgentLaunchMenu(model: model, cwd: group.id) }
                .onAppear { model.probeAgents() }
            }
        }
        .padding(.leading, 18)
        .padding(.trailing, 4)
        .frame(maxHeight: .infinity)
        .background(
            HStack(spacing: 0) {
                LinearGradient(colors: [theme.hover.opacity(0), theme.hover], startPoint: .leading, endPoint: .trailing)
                    .frame(width: 16)
                theme.hover
            })
    }

    private func toggle() {
        if collapsed { model.collapsed.remove(group.id) } else { model.collapsed.insert(group.id) }
    }
}

/// 22pt 图标按钮（目录行上的历史 / 新建）；`on` 表示对应的弹出层已打开。
struct SidebarIconButton: View {
    let systemName: String
    let help: String
    var on: Bool = false
    let theme: Theme
    let action: () -> Void
    @State private var hovering = false
    @Environment(\.uiScale) private var uiScale

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .uiFont(size: 12)
                .foregroundStyle(on ? theme.fg1 : theme.fg2)
                .frame(width: uiScale.metric(22), height: uiScale.metric(22))
                .background(RoundedRectangle(cornerRadius: 6).fill(
                    on ? theme.fg1.opacity(0.08) : (hovering ? theme.chip : Color.clear)))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(help)
    }
}

/// 底部汇总：（有 Claude 用量缓存时）上方一行用量，下方「N 个会话 | ●N 处理中 | ●N 待处理 | ●N 未读」，0 时省略对应段。
struct SidebarFooter: View {
    let rows: [SidebarRow]
    let usage: ClaudeUsage?
    let now: Date
    let theme: Theme
    var tokens: TokenOverview? = nil
    var onOpenUsage: () -> Void = {}
    @Environment(\.uiScale) private var uiScale

    var body: some View {
        VStack(spacing: 0) {
            if let usage, !usage.footerLimits.isEmpty {
                UsageFooterLine(usage: usage, now: now, theme: theme, tokens: tokens, onOpen: onOpenUsage)
                    .padding(.horizontal, 18)
                    .padding(.top, 9)
                    .frame(height: uiScale.metric(26))
            } else if let tokens, !tokens.isEmpty {
                // 没有 Claude 订阅用量（只用 Codex / pi 等）时，底部只显示 token 汇总。
                TokenFooterLine(tokens: tokens, theme: theme, onOpen: onOpenUsage)
                    .padding(.horizontal, 18)
                    .padding(.top, 9)
                    .frame(height: uiScale.metric(26))
            }
            counts
        }
        .overlay(alignment: .top) { theme.line.frame(height: 1) }
    }

    private var hasUsage: Bool { !(usage?.footerLimits.isEmpty ?? true) }

    private var counts: some View {
        let working = rows.filter { $0.session.status == .working }.count
        let waiting = rows.filter { $0.session.status.isWaiting }.count
        let unread = rows.filter(\.showsUnread).count
        return HStack(spacing: 6) {
            Text(LN("footer.sessions", rows.count))
            if working > 0 {
                separator
                Circle().fill(theme.dot).frame(width: 6, height: 6)
                Text(L("footer.working", working))
            }
            if waiting > 0 {
                separator
                Circle().fill(theme.pillWaitBg).frame(width: 6, height: 6)
                Text(L("footer.waiting", waiting)).fontWeight(.semibold).foregroundStyle(theme.accent)
            }
            if unread > 0 {
                separator
                Circle().fill(theme.unread).frame(width: 6, height: 6)
                Text(L("footer.unread", unread)).fontWeight(.medium).foregroundStyle(theme.unread)
            }
        }
        .uiFont(size: 11.5)
        .foregroundStyle(theme.fg2)
        .padding(.horizontal, 18)
        .frame(maxWidth: .infinity, minHeight: uiScale.metric(hasUsage ? 32 : 40),
               maxHeight: uiScale.metric(hasUsage ? 32 : 40), alignment: .leading)
    }

    private var separator: some View {
        theme.line.frame(width: 1, height: 10).padding(.horizontal, 4)
    }
}

/// 拖拽排序的插入标记：放下后被拖的目录 / 会话会占据这里。
struct DropMarker: View {
    let visible: Bool
    let theme: Theme

    var body: some View {
        if visible {
            Capsule().fill(theme.accent).frame(height: 2).padding(.horizontal, 6).allowsHitTesting(false)
        }
    }
}
