import Foundation

public struct SidebarRow: Identifiable, Equatable, Sendable {
    public let session: AgentSession
    public let displayName: String
    /// 所属分组的标题（可能带去重用的父目录前缀），用于通知文案。
    public let groupTitle: String
    public let subtitle: String?
    public let sourceLabel: String?
    /// agent 名（如 "Claude"）；普通 shell 为 nil。
    public let agentLabel: String?
    /// 会话当前使用的模型（取自会话记录；还没有回复时为 nil）。
    public let model: AgentModelInfo?
    /// 悬停提示：完整标题 + agent + （若有）模型 + 运行位置 + （若有）最近一条 prompt。
    public let tooltip: String
    /// Claude 完成一轮（working → idle）时用户没在看它：「已完成·未读」。仅内存中保存，由 App 层维护。
    public var unread: Bool
    public var id: String { session.id }

    public init(session: AgentSession, displayName: String, groupTitle: String, subtitle: String?,
                sourceLabel: String?, agentLabel: String? = nil, model: AgentModelInfo? = nil, tooltip: String = "",
                unread: Bool = false) {
        self.session = session
        self.displayName = displayName
        self.groupTitle = groupTitle
        self.subtitle = subtitle
        self.sourceLabel = sourceLabel
        self.agentLabel = agentLabel
        self.model = model
        self.tooltip = tooltip
        self.unread = unread
    }

    /// 是否按「已完成·未读」显示：等批准始终优先于未读。
    public var showsUnread: Bool { unread && !session.status.isWaiting }

    /// 排序用：等批准 > 已完成·未读 > 处理中 > 空闲 > 已结束 > 未知；数值越小越靠前。
    public var rank: Int {
        if showsUnread { return 1 }
        switch session.status {
        case .waiting: return 0
        case .working: return 2
        case .idle: return 3
        case .ended: return 4
        case .unknown: return 5
        }
    }

    /// 状态文字：内嵌终端里没有运行 agent 的普通 shell 显示「终端」，其余取状态本身的文字。
    public var statusLabel: String {
        if showsUnread { return L("status.done") }
        if session.status == .unknown, session.host.isEmbedded, !session.kind.isAgent { return L("status.terminal") }
        if session.showsBackgroundWork { return L("status.workingBackground") }
        return session.status.label
    }

    /// 模型短名（如 "Fable 5.1"）；普通 shell 或还没有模型信息时为 nil。
    public var modelName: String? {
        guard agentLabel != nil else { return nil }
        return model?.shortName
    }

    /// 「Claude · Fable 5.1」：agent 名 + 模型短名（没有模型时只有 agent 名）；普通 shell 为 nil。
    public var agentModelLabel: String? {
        guard let agent = agentLabel else { return nil }
        return modelName.map { "\(agent) · \($0)" } ?? agent
    }

    /// 通知标题用的名字。标题已取自 transcript（不再有 "#xx" 缩写），直接使用 displayName。
    public var notificationName: String { displayName }
}

/// 会话行 / 历史行上是否显示 agent 名（「处理中 · Claude」）的唯一开关。
/// 目前始终显示；接入 Codex / pi 后可改为「本机同时出现两种及以上 agent 时才显示」（见设计 §11）。
public enum AgentLabelPolicy {
    public static let showAgentLabel = true

    /// `kinds` 为当前出现的 agent 种类；目前忽略，始终返回 `showAgentLabel`。
    public static func shows(presentKinds kinds: Set<AgentKind>) -> Bool {
        showAgentLabel
    }
}

public struct SessionGroup: Identifiable, Equatable, Sendable {
    /// 项目根路径。
    public let id: String
    public let title: String
    /// 该组是 git worktree 时的分支名（组标题后灰字显示）。
    public let branch: String?
    public let rows: [SidebarRow]
    public let waitingCount: Int
    public let workingCount: Int
    public let idleCount: Int
    /// 已完成·未读且不在等批准的行数。
    public let unreadCount: Int
    /// 组内最需要处理的状态（行按固定顺序排列，不一定在第一行）。
    public var topStatus: AgentStatus { rows.min(by: { $0.rank < $1.rank })?.session.status ?? .unknown }
    /// 组内最靠前一行的排序值（见 `SidebarRow.rank`），用于组间排序。
    public var topRank: Int { rows.map(\.rank).min() ?? 5 }

    public init(id: String, title: String, rows: [SidebarRow], branch: String? = nil) {
        self.id = id
        self.title = title
        self.branch = branch
        self.rows = rows
        self.waitingCount = rows.filter { $0.session.status.isWaiting }.count
        self.workingCount = rows.filter { $0.session.status == .working }.count
        self.idleCount = rows.filter { $0.session.status == .idle }.count
        self.unreadCount = rows.filter(\.showsUnread).count
    }
}

public enum SidebarBuilder {
    /// 普通终端（内嵌、没在跑 agent）统一放在这一组里，不混进各项目（设计 §35.2）；行里显示各自所在的目录。
    public static let terminalsGroupID = "ccdesk:terminals"

    public static func isPlainTerminal(_ s: AgentSession) -> Bool {
        guard s.kind == .other else { return false }
        if case .missing = s.host { return false }
        return true
    }

    public static func build(sessions: [AgentSession], project: (String) -> ProjectRef,
                             titles: (AgentSession) -> TranscriptMeta? = { _ in nil },
                             unread: (AgentSession) -> Bool = { _ in false }) -> [SessionGroup] {
        var buckets: [String: [AgentSession]] = [:]
        var refs: [String: ProjectRef] = [:]
        var roots: Set<String> = []
        for session in sessions {
            let ref = project(session.cwd)
            refs[session.cwd] = ref
            roots.insert(ref.root)
            buckets[isPlainTerminal(session) ? terminalsGroupID : ref.root, default: []].append(session)
        }

        var titleByRoot: [String: String] = [:]
        for root in roots { titleByRoot[root] = groupTitle(root) }
        var titleCounts: [String: Int] = [:]
        for title in titleByRoot.values { titleCounts[title, default: 0] += 1 }
        for (root, title) in titleByRoot where (titleCounts[title] ?? 0) > 1 {
            let parent = URL(fileURLWithPath: root).deletingLastPathComponent().lastPathComponent
            if !parent.isEmpty { titleByRoot[root] = "\(parent)/\(title)" }
        }

        let built = buckets.map { root, members -> SessionGroup in
            if root == terminalsGroupID {
                // 终端组：行的 groupTitle 是各自所在的项目名（行里显示它，分得清是哪个目录的终端）。
                let rows = members.map { s -> SidebarRow in
                    let ref = refs[s.cwd] ?? ProjectRef(root: s.cwd, branch: nil, cwd: s.cwd)
                    return row(for: s, ref: ref, groupTitle: titleByRoot[ref.root] ?? groupTitle(ref.root),
                               meta: titles(s), unread: unread(s))
                }.sorted(by: rowOrder)
                return SessionGroup(id: root, title: L("group.terminals"), rows: rows)
            }
            let title = titleByRoot[root] ?? groupTitle(root)
            let rows = members
                .map { row(for: $0, ref: refs[$0.cwd] ?? ProjectRef(root: root, branch: nil, cwd: root),
                          groupTitle: title, meta: titles($0), unread: unread($0)) }
                .sorted(by: rowOrder)
            let branch = members.lazy.compactMap { refs[$0.cwd]?.branch }.first
            return SessionGroup(id: root, title: title, rows: rows, branch: branch)
        }
        let groups = dropCopySuffixes(built)

        return groups.sorted { a, b in
            let ra = a.topRank, rb = b.topRank
            if ra != rb { return ra < rb }
            let ta = a.rows.map(\.session.statusChangedAt).max() ?? .distantPast
            let tb = b.rows.map(\.session.statusChangedAt).max() ?? .distantPast
            if ta != tb { return ta > tb }
            return a.id < b.id
        }
    }

    /// Claude 把会话转到后台时，若原名还被前台会话占着，会给后台任务起名「原名 (2)」。侧栏里没有别的会话叫「原名」时
    /// 去掉这个「 (N)」后缀（N ≥ 2）；真有同名会话同时在，或去掉后会和别的行撞名，就保留后缀以便区分。
    static func dropCopySuffixes(_ groups: [SessionGroup]) -> [SessionGroup] {
        let rows = groups.flatMap(\.rows)
        let names = Set(rows.map(\.displayName))
        let candidates = rows.compactMap { row in copySuffixBase(row.displayName).map { (row.id, $0) } }
        var baseCounts: [String: Int] = [:]
        for (_, base) in candidates { baseCounts[base, default: 0] += 1 }
        var renamed: [String: String] = [:]
        for (id, base) in candidates where !names.contains(base) && baseCounts[base] == 1 {
            renamed[id] = base
        }
        guard !renamed.isEmpty else { return groups }
        return groups.map { group in
            SessionGroup(id: group.id, title: group.title, rows: group.rows.map { row in
                guard let name = renamed[row.id] else { return row }
                let tooltip = row.tooltip.hasPrefix(row.displayName)
                    ? name + row.tooltip.dropFirst(row.displayName.count) : row.tooltip
                return SidebarRow(session: row.session, displayName: name, groupTitle: row.groupTitle,
                                  subtitle: row.subtitle, sourceLabel: row.sourceLabel, agentLabel: row.agentLabel,
                                  model: row.model, tooltip: tooltip, unread: row.unread)
            }, branch: group.branch)
        }
    }

    /// 「名字 (N)」（N ≥ 2）里的「名字」；不是这种形式时为 nil。
    static func copySuffixBase(_ name: String) -> String? {
        guard name.hasSuffix(")"), let open = name.range(of: " (", options: .backwards) else { return nil }
        let digits = name[open.upperBound..<name.index(before: name.endIndex)]
        guard !digits.isEmpty, digits.allSatisfy(\.isASCII), digits.allSatisfy(\.isNumber),
              let n = Int(digits), n >= 2 else { return nil }
        let base = String(name[..<open.lowerBound]).trimmingCharacters(in: .whitespaces)
        return base.isEmpty ? nil : base
    }

    static func rowOrder(_ a: SidebarRow, _ b: SidebarRow) -> Bool {
        if a.rank != b.rank { return a.rank < b.rank }
        if a.session.statusChangedAt != b.session.statusChangedAt { return a.session.statusChangedAt > b.session.statusChangedAt }
        return a.id < b.id
    }

    static func groupTitle(_ root: String) -> String {
        if root == NSHomeDirectory() { return "~" }
        let name = URL(fileURLWithPath: root).lastPathComponent
        return name.isEmpty ? root : name
    }

    static func row(for s: AgentSession, ref: ProjectRef, groupTitle: String, meta: TranscriptMeta?,
                    unread: Bool = false) -> SidebarRow {
        let name = displayName(s, meta: meta)
        return SidebarRow(session: s,
                          displayName: name,
                          groupTitle: groupTitle,
                          subtitle: subtitle(s, ref: ref),
                          sourceLabel: sourceLabel(s.host),
                          agentLabel: agentLabel(s),
                          model: s.kind.isAgent ? meta?.model : nil,
                          tooltip: tooltip(s, displayName: name, meta: meta),
                          unread: unread)
    }

    /// 标题规则：customTitle → aiTitle → lastPrompt 前 20 字 → 非派生的会话名 → "新会话"。不再有 "#NN" 缩写。
    static func displayName(_ s: AgentSession, meta: TranscriptMeta?) -> String {
        (meta ?? TranscriptMeta()).displayTitle(fallbackName: s.name.isEmpty ? nil : s.name, fallbackIsDerived: s.nameIsDerived)
    }

    /// agent 会话取 kind 的显示名；普通 shell 与目录缺失的占位为 nil。
    static func agentLabel(_ s: AgentSession) -> String? {
        if case .missing = s.host { return nil }
        return s.kind.isAgent ? s.kind.displayName : nil
    }

    /// "<完整标题>\n[Agent：<名>\n][模型：<完整 id · effort · provider>\n]<运行位置>"，
    /// 若有 lastPrompt 再加一行 "最近：…"（单行化，最长 80 字）。
    static func tooltip(_ s: AgentSession, displayName: String, meta: TranscriptMeta?) -> String {
        var text = displayName
        if let agent = agentLabel(s) {
            text += "\n" + L("tooltip.agent", agent)
            if let model = meta?.model { text += "\n" + L("tooltip.model", model.detail) }
        }
        text += "\n\(whereText(s))"
        if let prompt = meta?.lastPrompt {
            let collapsed = singleLine(prompt, maxLength: 80)
            if !collapsed.isEmpty { text += "\n" + L("tooltip.recent", collapsed) }
        }
        return text
    }

    static func whereText(_ s: AgentSession) -> String {
        switch s.host {
        case .embedded: return L("where.embedded")
        case .terminalApp: return L("where.terminalApp")
        case .vscode: return L("where.vscode")
        case .other: return L("where.other")
        case .missing: return L("where.missing", s.cwd)
        case .background: return L("where.background")
        }
    }

    static func singleLine(_ text: String, maxLength: Int) -> String {
        let collapsed = text
            .components(separatedBy: .newlines)
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard collapsed.count > maxLength else { return collapsed }
        return String(collapsed.prefix(maxLength)) + "…"
    }

    static func subtitle(_ s: AgentSession, ref: ProjectRef) -> String? {
        if case .waiting(let reason) = s.status { return reason ?? L("status.waitingForInput") }
        if case .missing = s.host { return s.cwd }
        if let branch = ref.branch { return branch }
        if ref.cwd != ref.root, ref.cwd.hasPrefix(ref.root + "/") {
            return String(ref.cwd.dropFirst(ref.root.count + 1))
        }
        return nil
    }

    static func sourceLabel(_ host: SessionHost) -> String? {
        switch host {
        case .embedded: return nil
        case .terminalApp: return "Terminal"
        case .vscode: return "VS Code"
        case .other: return L("source.external")
        case .missing: return L("source.missing")
        case .background: return L("source.background")
        }
    }
}

public enum RelativeTime {
    public static func short(from date: Date, now: Date) -> String {
        if date == .distantPast { return "" }
        let seconds = max(0, now.timeIntervalSince(date))
        if seconds < 60 { return L("time.now") }
        if seconds < 3600 { return L("time.minutes", Int(seconds / 60)) }
        if seconds < 86400 { return L("time.hours", Int(seconds / 3600)) }
        if seconds < 7 * 86400 { return L("time.days", Int(seconds / 86400)) }
        return L("time.weeks", Int(seconds / (7 * 86400)))
    }

    /// 超过 24 小时没有状态变化。
    public static func isStale(_ date: Date, now: Date) -> Bool {
        date != .distantPast && now.timeIntervalSince(date) > 86400
    }
}

public enum HistoryGrouping {
    /// 按「今天 / 昨天 / 更早」分组，组内按时间倒序；空分组被省略。
    public static func byDay(_ items: [HistoryItem], now: Date, calendar: Calendar = .current) -> [(label: String, items: [HistoryItem])] {
        var today: [HistoryItem] = []
        var yesterday: [HistoryItem] = []
        var earlier: [HistoryItem] = []
        let yesterdayDate = calendar.date(byAdding: .day, value: -1, to: now)

        for item in items {
            if calendar.isDate(item.modifiedAt, inSameDayAs: now) {
                today.append(item)
            } else if let yesterdayDate, calendar.isDate(item.modifiedAt, inSameDayAs: yesterdayDate) {
                yesterday.append(item)
            } else {
                earlier.append(item)
            }
        }

        func sorted(_ items: [HistoryItem]) -> [HistoryItem] { items.sorted { $0.modifiedAt > $1.modifiedAt } }

        var groups: [(label: String, items: [HistoryItem])] = []
        if !today.isEmpty { groups.append((label: L("history.today"), items: sorted(today))) }
        if !yesterday.isEmpty { groups.append((label: L("history.yesterday"), items: sorted(yesterday))) }
        if !earlier.isEmpty { groups.append((label: L("history.earlier"), items: sorted(earlier))) }
        return groups
    }

    /// 某个项目根目录下的历史会话，按时间倒序。
    public static func forProject(root: String, items: [HistoryItem], project: (String) -> ProjectRef) -> [HistoryItem] {
        items
            .filter { project($0.cwd).root == root }
            .sorted { $0.modifiedAt > $1.modifiedAt }
    }
}

/// 侧栏分区（设计 §35）：「进行中」在上，「不活跃」在下（默认收起）。
/// 目录里任一会话在处理 / 等批准 / 未读 / 是当前选中的，或 24 小时内有过状态变化，整组算进行中；其余算不活跃。
/// 两区内部都保持固定顺序（`SidebarOrder`）。
public enum SidebarSections {
    public static let inactiveAfter: TimeInterval = 24 * 3600

    public static func isActive(_ row: SidebarRow, selectedID: String?, now: Date) -> Bool {
        if row.id == selectedID { return true }
        if case .missing = row.session.host { return false }
        if row.showsUnread || row.session.status.isActive { return true }
        let changed = row.session.statusChangedAt
        return changed != .distantPast && now.timeIntervalSince(changed) < inactiveAfter
    }

    public static func split(_ groups: [SessionGroup], selectedID: String?, now: Date)
        -> (active: [SessionGroup], inactive: [SessionGroup]) {
        var active: [SessionGroup] = []
        var inactive: [SessionGroup] = []
        for group in groups {
            if group.rows.contains(where: { isActive($0, selectedID: selectedID, now: now) }) {
                active.append(group)
            } else {
                inactive.append(group)
            }
        }
        return (active, inactive)
    }
}

/// 侧栏布局（设计 §35.1 / §37）：上面「全部会话」是所有会话按目录分组的稳定列表（超过 24 小时没动的目录收进
/// 「不活跃」），会话不会因为变活跃而挪走；底部「最近活跃」快捷栏再列一遍在处理 / 等批准 / 未读，或 `recentWindow`
/// 内有过状态变化的会话（选中本身不算活跃），⌘1–9 按它编号。顺序可选：按侧栏的固定顺序（不因状态变化跳动），
/// 或按时间（最近有动静的在前；`sinking` 里的会话——设了「完成时不提醒」的定时会话——排在后面，免得一直顶在第一个）。
/// 不足 `recentMinimum` 个时，用最近有过动静的其余会话补足，免得只剩一两条。
public enum SidebarLayout {
    public static let recentWindow: TimeInterval = 2 * 3600
    public static let recentMinimum = 5

    /// 最近活跃快捷栏的顺序。
    public enum RecentOrder: String, Sendable, CaseIterable {
        /// 最近有动静的在前。
        case time
        /// 和上面列表一样的固定顺序（⌘1–9 不跳）。
        case sidebar
    }

    /// 会话在上面列表里的位置：「全部会话」或折叠的「不活跃」。
    public enum Section: String, Equatable, Sendable {
        case all, inactive
    }

    /// 会话在侧栏里的位置：在最近活跃快捷栏里的编号（与 ⌘1–9 一致；不在其中为 nil），以及在上面列表里的位置（1 起）。
    public struct Placement: Equatable, Sendable {
        public let recent: Int?
        public let section: Section
        public let position: Int

        public init(recent: Int?, section: Section, position: Int) {
            self.recent = recent
            self.section = section
            self.position = position
        }
    }

    public struct Result: Equatable, Sendable {
        /// 底部快捷栏：最近活跃的会话（也都在 others 里）。
        public let recent: [SidebarRow]
        /// 上面「全部会话」：24 小时内有动静的目录（含最近活跃的会话）。
        public let others: [SessionGroup]
        /// 收起的「不活跃」目录。
        public let inactive: [SessionGroup]

        /// 快速切换的顺序：最近活跃，然后是列表里其余的会话（不重复）。
        public var orderedRows: [SidebarRow] {
            let hot = Set(recent.map(\.id))
            return recent + (others.flatMap(\.rows) + inactive.flatMap(\.rows)).filter { !hot.contains($0.id) }
        }

        /// 每个会话的位置（行 id → 位置）。
        public var placements: [String: Placement] {
            let numbers = Dictionary(recent.enumerated().map { ($1.id, $0 + 1) }, uniquingKeysWith: { first, _ in first })
            var out: [String: Placement] = [:]
            for (section, rows) in [(Section.all, others.flatMap(\.rows)), (.inactive, inactive.flatMap(\.rows))] {
                for (index, row) in rows.enumerated() {
                    out[row.id] = Placement(recent: numbers[row.id], section: section, position: index + 1)
                }
            }
            return out
        }
    }

    public static func isRecent(_ row: SidebarRow, now: Date) -> Bool {
        if case .missing = row.session.host { return false }
        if row.showsUnread || row.session.status.isActive { return true }
        let changed = row.session.statusChangedAt
        return changed != .distantPast && now.timeIntervalSince(changed) < recentWindow
    }

    /// minimum：最近活跃不足这么多个时，按状态变化时间从近到远补上其余会话（不补目录缺失 / 已结束 / 没有时间的），
    /// 合在一起按 order 排。
    public static func build(_ groups: [SessionGroup], now: Date, minimum: Int = recentMinimum,
                             order: RecentOrder = .sidebar, sinking: Set<String> = []) -> Result {
        let rows = groups.flatMap(\.rows)
        var picked = Set(rows.filter { isRecent($0, now: now) }.map(\.id))
        if picked.count < minimum {
            let fillers = rows.enumerated()
                .filter { _, row in
                    if picked.contains(row.id) || row.session.status == .ended || row.session.statusChangedAt == .distantPast {
                        return false
                    }
                    if case .missing = row.session.host { return false }
                    return true
                }
                .sorted { a, b in
                    a.element.session.statusChangedAt != b.element.session.statusChangedAt
                        ? a.element.session.statusChangedAt > b.element.session.statusChangedAt : a.offset < b.offset
                }
                .prefix(minimum - picked.count)
            picked.formUnion(fillers.map(\.element.id))
        }
        let split = SidebarSections.split(groups, selectedID: nil, now: now)
        var recent = rows.filter { picked.contains($0.id) }
        if order == .time {
            recent = recent.enumerated().sorted { a, b in
                let sinkA = sinking.contains(a.element.id), sinkB = sinking.contains(b.element.id)
                if sinkA != sinkB { return sinkB }
                let ta = a.element.session.statusChangedAt, tb = b.element.session.statusChangedAt
                return ta != tb ? ta > tb : a.offset < b.offset
            }.map(\.element)
        }
        return Result(recent: recent, others: split.active, inactive: split.inactive)
    }
}
