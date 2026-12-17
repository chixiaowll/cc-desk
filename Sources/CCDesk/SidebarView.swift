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
        // 侧栏 v2（docs/design/sidebar-v2.html）：需要你 → 机器人 → 会话（滚动）→ 底部一行休眠 → 用量。
        VStack(spacing: 0) {
            SidebarTopBlocks(model: model, bots: model.bots, inbox: model.inbox,
                             waitingRows: layout.awakeRows.filter { if case .waiting = $0.session.status { return true }; return false },
                             theme: theme)
            SessionList(model: model, layout: layout, now: clock.now, theme: theme)
                .equatable()
            InboxPill(inbox: model.inbox, theme: theme)
            SidebarFooter(rows: groups.flatMap(\.rows), usage: model.claudeUsage, now: clock.now, theme: theme,
                          tokens: model.tokenOverview,
                          onOpenUsage: { model.refreshUsageNow(); model.refreshTokens(force: true) })
        }
        .background(theme.side.ignoresSafeArea())
        // 工具栏只留：搜索（历史会话）、新建（会话 / 终端）、更多（收件箱、机器人、技能库、团队）。
        // 收件箱和机器人等你的事已经在「需要你」里，这里只是打开窗口的入口。
        .toolbar {
            ToolbarItem {
                Button { model.showHistoryPalette = true } label: { Image(systemName: "magnifyingglass") }
                    .help(L("toolbar.search.help"))
            }
            ToolbarItem {
                Menu {
                    Button(L("toolbar.new.session")) { model.showNewSession = true }
                    Button(L("toolbar.new.terminal")) { model.newTerminalHere() }
                } label: { Image(systemName: "plus") }
                .menuIndicator(.hidden)
                .help(L("toolbar.new.help"))
            }
            ToolbarItem {
                Menu {
                    Button(L("toolbar.more.history")) { model.showHistoryPalette = true }
                    Divider()
                    Button(L("toolbar.more.inbox")) { model.inbox.showWindow() }
                    Button(L("toolbar.more.bots")) { model.bots.showWindow() }
                    Button(L("toolbar.more.skills")) { model.skills.showWindow() }
                    Button(L("toolbar.more.team")) { model.team.showWindow() }
                } label: { Image(systemName: "ellipsis.circle") }
                .menuIndicator(.hidden)
                .help(L("toolbar.more.help"))
            }
            ToolbarItem { AssistantResultsButton(work: model.work, companion: model.companion) }
        }
    }
}

/// 会话列表（侧栏 v2）：醒着的会话是主列表，从上往下、按目录分组、顺序固定，放不下就滚动；
/// 休眠的会话收成最底下一行「休眠 N ›」，点开在这一行上方展开（单独滚动，最多占侧栏的一半）。
struct SessionList: View, Equatable {
    @ObservedObject var model: AppModel
    let layout: SidebarLayout.Result
    let now: Date
    let theme: Theme

    /// 只比较外部传入的内容（模型的变化由 @ObservedObject 自己触发重绘）。
    static func == (lhs: SessionList, rhs: SessionList) -> Bool {
        lhs.model === rhs.model && lhs.layout == rhs.layout && lhs.now == rhs.now
            && lhs.theme.id == rhs.theme.id && lhs.theme.isDark == rhs.theme.isDark
    }

    var body: some View {
        GeometryReader { proxy in
        VStack(spacing: 0) {
            ScrollView {
                if !layout.awake.isEmpty { awake }
            }
            .scrollBounceBehavior(.basedOnSize)
            if !layout.asleep.isEmpty {
                theme.line.frame(height: 1)
                Button {
                    withAnimation(.easeInOut(duration: 0.15)) { model.asleepExpanded.toggle() }
                } label: {
                    PaneSectionTitle(text: L("sidebar.section.asleep"), count: layout.asleepRows.count,
                                     icon: "moon.fill", tint: theme.fg3, chevron: !model.asleepExpanded, theme: theme)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(L("sidebar.section.asleep.help"))
                .padding(.horizontal, 12)
                .padding(.vertical, 2)
                if model.asleepExpanded {
                    // 标题在上、列表在下，最多占侧栏的三分之一，单独滚动。
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 2) { groupList(layout.asleep, grouped: false) }
                            .padding(.horizontal, 12)
                            .padding(.bottom, 6)
                    }
                    .frame(maxHeight: proxy.size.height / 3)
                    .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        }
        .overlay {
            if layout.orderedRows.isEmpty {
                Text(L("sidebar.empty"))
                    .uiFont(size: 12)
                    .multilineTextAlignment(.center)
                    .foregroundStyle(theme.fg3)
            }
        }
    }

    /// 「会话」一块可以收起（点标题）：收起后 ⌘1–9 照样能切。
    @AppStorage("sidebarSessionsCollapsed") private var sessionsCollapsed = false

    private var awake: some View {
        VStack(alignment: .leading, spacing: 2) {
            Button {
                withAnimation(.easeInOut(duration: 0.15)) { sessionsCollapsed.toggle() }
            } label: {
                PaneSectionTitle(text: L("sidebar.section.awake"), count: layout.awakeRows.count,
                                 icon: "terminal", tint: theme.fg2, trailing: L("sidebar.section.awake.shortcuts"),
                                 chevron: sessionsCollapsed, theme: theme)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if !sessionsCollapsed {
                groupList(layout.awake, grouped: true)
                if !layout.cold.isEmpty { coldList }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
    }

    /// 一串目录：只有一个会话的目录合并成一行（设计 §35），其余照旧「目录行 + 会话行」。
    @ViewBuilder
    /// 「更早」：醒着但空闲 3 天以上的会话，一行一条（标题、项目、时间），按侧栏固定顺序。
    private var coldList: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 5) {
                Text(L("sidebar.cold.title")).uiFont(size: 11.5, weight: .semibold).foregroundStyle(theme.fg3)
                Text(L("sidebar.cold.hint")).uiFont(size: 11).foregroundStyle(theme.fg3.opacity(0.8))
            }
            .padding(.horizontal, 10)
            .frame(height: 24)
            .padding(.top, 8)
            ForEach(layout.cold) { row in
                ColdRowView(row: row, selected: row.id == model.selectedID, now: now, theme: theme)
                    .onTapGesture { model.activate(row) }
                    .contextMenu { RowMenu(model: model, row: row) }
            }
        }
    }

    /// grouped：每个目录都显示目录行（侧栏 v2 醒着的会话）；false 时只有一个会话的目录合并成一行（休眠）。
    private func groupList(_ groups: [SessionGroup], grouped: Bool) -> some View {
        ForEach(Array(groups.enumerated()), id: \.element.id) { index, group in
            if !grouped, group.rows.count == 1, let row = group.rows.first {
                SingleSessionGroupRow(model: model, group: group, row: row, now: now, theme: theme)
                    .padding(.bottom, 2)
            } else {
                // 有在处理、等批准或未读的会话时始终展开，不让折叠把要看的藏起来。
                let collapsed = model.collapsed.contains(group.id) && !group.rows.contains {
                    $0.showsUnread || $0.session.status == .working || $0.session.status.isWaiting
                }
                let previousExpanded = index > 0 && (grouped || groups[index - 1].rows.count > 1) && !model.collapsed.contains(groups[index - 1].id)
                GroupSectionView(model: model, group: group, collapsed: collapsed, now: now, theme: theme)
                    .padding(.top, previousExpanded ? 2 : 0)
                    .padding(.bottom, collapsed ? 0 : 8)
            }
        }
    }
}

/// 栏标题：图标 +「最近活跃 3」「全部会话 18」，右侧可带一句淡色提示（如「⌘1–9」）。
struct PaneSectionTitle: View {
    let text: String
    let count: Int
    let icon: String
    let tint: Color
    var trailing: String? = nil
    /// 可折叠的标题：nil 不显示箭头；true 收起（朝右），false 展开（朝下）。箭头在标题行最右侧。
    var chevron: Bool? = nil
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
            if let chevron {
                Image(systemName: "chevron.right")
                    .uiFont(size: 10, weight: .semibold)
                    .rotationEffect(.degrees(chevron ? 0 : 90))
                    .foregroundStyle(theme.fg3)
                    .frame(width: 12)
            }
        }
        .padding(.horizontal, 10)
        .frame(height: uiScale.metric(28))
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
    /// 「需要你」「处理中」里平铺的行不参与目录排序（拖它只用来放进分屏）。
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
        content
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

    private var content: some View {
        SessionRowView(row: row, selected: row.id == model.selectedID, now: now,
                       appIcon: HostApps.icon(appPath: model.hostAppPaths[row.id], host: row.session.host),
                       theme: theme,
                       onResume: row.session.host.isEmbedded && row.session.status == .ended
                           && !model.isResumingEnded(row) ? { model.resumeEnded(row) } : nil,
                       showAgentLabel: model.showAgentLabel,
                       showModel: showModel,
                       detached: row.session.host.terminalID.map(model.isDetached) ?? false,
                       shortcut: model.commandHeld ? model.shortcutNumber(of: row.id) : nil,
                       tokens: model.tokenTooltip(for: row),
                       projectName: projectName, compact: true)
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
                                       shortcut: model.commandHeld ? model.shortcutNumber(of: row.id) : nil,
                                       tokens: model.tokenTooltip(for: row),
                                       projectName: group.id == SidebarBuilder.terminalsGroupID ? row.groupTitle : nil,
                                       compact: true)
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
                .padding(.leading, 2)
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

/// 「更早」里的一行：小灰点、标题、项目名（小字）、多久前。
struct ColdRowView: View {
    let row: SidebarRow
    let selected: Bool
    let now: Date
    let theme: Theme
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 9) {
            Circle().fill(theme.fg3.opacity(0.5)).frame(width: 6, height: 6).frame(width: 12)
            Text(row.displayName).uiFont(size: 12, weight: .medium).foregroundStyle(theme.fg2)
                .lineLimit(1).truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)
            if row.groupTitle != row.displayName {
                Text(row.groupTitle).uiFont(size: 10.5).foregroundStyle(theme.fg3)
                    .lineLimit(1).truncationMode(.tail).frame(maxWidth: 90, alignment: .trailing)
            }
            Text(RelativeTime.short(from: row.session.statusChangedAt, now: now))
                .uiFont(size: 10.5, monospacedDigit: true).foregroundStyle(theme.fg3)
        }
        .padding(.leading, 8)
        .padding(.trailing, 10)
        .padding(.vertical, 4)
        .background(RoundedRectangle(cornerRadius: 7).fill(selected ? theme.sel : hovering ? theme.hover : .clear))
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .help(row.tooltip)
    }
}
