import SwiftUI
import AppKit
import CCDeskCore

/// 目录行时钟按钮弹出的历史会话列表（界面稿 `.pop`）。
struct HistoryPopover: View {
    @Environment(\.uiScale) private var uiScale
    @ObservedObject var model: AppModel
    let root: String
    let title: String
    let onSearchAll: () -> Void
    let onResume: (HistoryItem) -> Void
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject private var themes = ThemeStore.shared
    @State private var query = ""

    var body: some View {
        let theme = themes.theme(for: colorScheme)
        let entries = model.history(forRoot: root)
        let filtered = entries.filter { query.isEmpty || $0.item.title.localizedCaseInsensitiveContains(query) }
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Text(L("history.popover.title", title)).lineLimit(1).truncationMode(.tail)
                Spacer(minLength: 6)
                Text(L("history.popover.count", entries.count)).fontWeight(.medium).foregroundStyle(theme.fg3)
            }
            .uiFont(size: 12, weight: .semibold)
            .foregroundStyle(theme.fg2)
            .padding(.horizontal, 6)
            .padding(.top, 4)
            .padding(.bottom, 8)

            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").uiFont(size: 11).foregroundStyle(theme.fg3)
                TextField("", text: $query, prompt: Text(L("history.popover.search")).foregroundColor(theme.fg3))
                    .textFieldStyle(.plain)
                    .uiFont(size: 12.5)
                    .foregroundStyle(theme.fg1)
            }
            .padding(.horizontal, 10)
            .frame(height: uiScale.metric(30))
            .background(RoundedRectangle(cornerRadius: 8).fill(theme.side))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(theme.line, lineWidth: 1))
            .padding(.bottom, 4)

            if filtered.isEmpty {
                Text(L("history.noMatches"))
                    .uiFont(size: 12)
                    .foregroundStyle(theme.fg3)
                    .padding(.vertical, 14)
                    .padding(.horizontal, 8)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(filtered) { entry in
                            HistoryPopoverRow(item: entry.item, now: model.now, theme: theme,
                                              showAgent: model.showAgentLabel)
                                .onTapGesture { onResume(entry.item) }
                        }
                    }
                }
                .frame(height: min(CGFloat(filtered.count) * uiScale.metric(32), uiScale.metric(260)))
            }

            Button(action: onSearchAll) {
                HStack {
                    Text(L("history.searchAll"))
                    Spacer()
                    KeyCap(text: "⌘⇧H", theme: theme)
                }
                .uiFont(size: 11.5)
                .padding(.horizontal, 8)
                .frame(height: uiScale.metric(30))
                .contentShape(Rectangle())
            }
            .buttonStyle(HoverTextButtonStyle(normal: theme.fg2, hover: theme.fg1))
            .overlay(alignment: .top) { theme.line.frame(height: 1) }
            .padding(.top, 4)
        }
        .padding(8)
        .frame(width: uiScale.metric(300))
        .background(theme.main)
    }
}

struct HistoryPopoverRow: View {
    @Environment(\.uiScale) private var uiScale
    let item: HistoryItem
    let now: Date
    let theme: Theme
    var showAgent: Bool = AgentLabelPolicy.showAgentLabel
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 10) {
            Text(item.title)
                .uiFont(size: 12.5, weight: .medium)
                .foregroundStyle(hovering ? theme.fg1 : theme.fg2)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)
            if item.archivedPath != nil { ArchivedTag(theme: theme) }
            if showAgent { AgentTag(kind: item.kind, theme: theme) }
            if hovering {
                ResumeLabel(theme: theme)
            } else {
                Text(RelativeTime.short(from: item.modifiedAt, now: now))
                    .uiFont(size: 11, monospacedDigit: true)
                    .foregroundStyle(theme.fg3)
            }
        }
        .padding(.horizontal, 8)
        .frame(height: uiScale.metric(32))
        .background(RoundedRectangle(cornerRadius: 7).fill(hovering ? theme.hover : Color.clear))
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .help(historyHelp(item))
    }
}

/// 全局历史搜索面板（⌘⇧H / 工具栏时钟）：按「今天 / 昨天 / 更早」分组；↑↓ 选择、↩ 恢复、esc 关闭。
/// 统一搜索（⇧⌘H，工具栏放大镜）：没输入时按天列历史会话；输入后依次是当前会话、机器人、单子、收件箱、历史会话。
/// 上下键选、回车打开、esc 关。
struct HistoryPalette: View {
    @Environment(\.uiScale) private var uiScale
    @ObservedObject var model: AppModel
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject private var themes = ThemeStore.shared
    @State private var query = ""
    @State private var selection = 0
    /// 按 agent 过滤（只对历史会话）；nil 为全部。
    @State private var agentFilter: AgentKind?

    enum Hit: Identifiable {
        case session(SidebarRow)
        case bot(BotsModel.Summary)
        case item(BotItem)
        case inbox(InboxItem)
        case history(HistoryEntry)

        var id: String {
            switch self {
            case .session(let r): return "s:" + r.id
            case .bot(let b): return "b:" + b.id
            case .item(let i): return "i:\(i.id)"
            case .inbox(let m): return "m:" + m.id
            case .history(let e): return "h:" + e.id
            }
        }
    }

    private struct Section: Identifiable {
        let label: String
        let hits: [Hit]
        var id: String { label }
    }

    static let perKind = 6

    var body: some View {
        let theme = themes.theme(for: colorScheme)
        let sections = makeSections()
        let flat = sections.flatMap(\.hits)
        ZStack(alignment: .top) {
            theme.backdrop
                .ignoresSafeArea()
                .contentShape(Rectangle())
                .onTapGesture { close() }
            panel(theme: theme, sections: sections, flat: flat)
                .padding(.top, 44)
                .padding(.horizontal, 16)
        }
        .onExitCommand { close() }
    }

    private func panel(theme: Theme, sections: [Section], flat: [Hit]) -> some View {
        let active = flat.indices.contains(selection) ? flat[selection].id : nil
        return VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass").uiFont(size: 14).foregroundStyle(theme.fg3)
                PaletteSearchField(
                    text: $query,
                    placeholder: L("history.palette.search"),
                    textColor: NSColor(theme.fg1),
                    placeholderColor: NSColor(theme.fg3),
                    onMove: { delta in
                        guard !flat.isEmpty else { return }
                        selection = min(max(0, selection + delta), flat.count - 1)
                    },
                    onSubmit: {
                        if flat.indices.contains(selection) { open(flat[selection]) }
                    },
                    onCancel: { close() })
                KeyCap(text: "esc", theme: theme)
                CloseButton { close() }
            }
            .padding(.horizontal, 16)
            .frame(height: uiScale.metric(50))
            .overlay(alignment: .bottom) { theme.line.frame(height: 1) }

            let kinds = AgentKind.launchable.filter { kind in model.history.contains { $0.item.kind == kind } }
            if kinds.count >= 2 {
                HStack(spacing: 6) {
                    AgentFilterChip(title: L("history.filter.all"), selected: agentFilter == nil, theme: theme) { agentFilter = nil; selection = 0 }
                    ForEach(kinds, id: \.self) { kind in
                        AgentFilterChip(title: kind.displayName, selected: agentFilter == kind, theme: theme) {
                            agentFilter = agentFilter == kind ? nil : kind
                            selection = 0
                        }
                    }
                    Spacer()
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 7)
                .overlay(alignment: .bottom) { theme.line.frame(height: 1) }
            }

            if flat.isEmpty {
                Text(L("history.noMatches"))
                    .uiFont(size: 12)
                    .foregroundStyle(theme.fg3)
                    .padding(.vertical, 24)
                    .padding(.horizontal, 16)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(sections) { section in
                                Text(section.label)
                                    .uiFont(size: 11, weight: .semibold)
                                    .foregroundStyle(theme.fg3)
                                    .padding(.horizontal, 10)
                                    .padding(.top, 10)
                                    .padding(.bottom, 4)
                                ForEach(section.hits) { hit in
                                    row(hit, active: hit.id == active, theme: theme)
                                        .id(hit.id)
                                        .onHover { inside in
                                            if inside, let index = flat.firstIndex(where: { $0.id == hit.id }) {
                                                selection = index
                                            }
                                        }
                                        .onTapGesture { open(hit) }
                                }
                            }
                        }
                        .padding(.horizontal, 8)
                        .padding(.top, 6)
                        .padding(.bottom, 8)
                    }
                    .frame(height: min(contentHeight(sections: sections), uiScale.metric(560) - uiScale.metric(50) - 34))
                    .onChange(of: selection) { _, newValue in
                        if flat.indices.contains(newValue) { proxy.scrollTo(flat[newValue].id) }
                    }
                }
            }

            HStack(spacing: 14) {
                HStack(spacing: 3) { KeyCap(text: "↑", theme: theme); KeyCap(text: "↓", theme: theme); Text(L("history.hint.select")) }
                HStack(spacing: 3) { KeyCap(text: "↩", theme: theme); Text(L("history.hint.open")) }
                HStack(spacing: 3) { KeyCap(text: "esc", theme: theme); Text(L("history.hint.close")) }
                Spacer()
            }
            .uiFont(size: 11)
            .foregroundStyle(theme.fg3)
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .overlay(alignment: .top) { theme.line.frame(height: 1) }
        }
        .frame(maxWidth: uiScale.metric(560))
        .background(theme.main)
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(theme.line, lineWidth: 1))
        .shadow(color: theme.popShadow, radius: 30, y: 24)
        .onChange(of: query) { _, _ in selection = 0 }
    }

    @ViewBuilder
    private func row(_ hit: Hit, active: Bool, theme: Theme) -> some View {
        switch hit {
        case .history(let entry):
            PaletteRow(entry: entry, active: active, now: model.now, theme: theme, showAgent: model.showAgentLabel)
        case .session(let r):
            SearchHitRow(icon: "terminal", title: r.displayName, tag: r.groupTitle, trailing: r.statusLabel, active: active, theme: theme)
        case .bot(let b):
            SearchHitRow(icon: "person.crop.circle.badge.checkmark", title: b.home.config.title, tag: L("bots.title"),
                         trailing: b.needsYou > 0 ? L("bots.count.needsYou", b.needsYou) : L("bots.count.idle"), active: active, theme: theme)
        case .item(let i):
            SearchHitRow(icon: "checklist", title: "#\(i.id) \(i.title)", tag: i.bot,
                         trailing: BotDetailColumnStatus.text(i.status), active: active, theme: theme)
        case .inbox(let m):
            SearchHitRow(icon: "tray", title: m.title, tag: m.sender ?? m.conversation ?? L("toolbar.more.inbox"),
                         trailing: RelativeTime.short(from: m.updatedAt, now: model.now), active: active, theme: theme)
        }
    }

    /// 估算列表内容高度，使面板随内容收缩（最大 560）。
    private func contentHeight(sections: [Section]) -> CGFloat {
        14 + CGFloat(sections.count) * uiScale.metric(28)
            + CGFloat(sections.reduce(0) { $0 + $1.hits.count }) * uiScale.metric(36)
    }

    private func makeSections() -> [Section] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        func hit(_ parts: String?...) -> Bool { parts.contains { ($0 ?? "").localizedCaseInsensitiveContains(q) } }
        var out: [Section] = []
        if !q.isEmpty {
            let rows = model.groups.flatMap(\.rows).filter { hit($0.displayName, $0.groupTitle, $0.session.cwd) }
            if !rows.isEmpty { out.append(Section(label: L("search.section.sessions"), hits: rows.prefix(Self.perKind).map { .session($0) })) }
            let bots = model.bots.bots.filter { hit($0.home.config.title, $0.id) }
            if !bots.isEmpty { out.append(Section(label: L("bots.title"), hits: bots.map { .bot($0) })) }
            let items = model.bots.quickSearch(q, limit: Self.perKind)
            if !items.isEmpty { out.append(Section(label: L("search.section.items"), hits: items.map { .item($0) })) }
            let mails = model.inbox.items.filter { hit($0.title, $0.sender, $0.conversation, $0.body) }
            if !mails.isEmpty { out.append(Section(label: L("toolbar.more.inbox"), hits: mails.prefix(Self.perKind).map { .inbox($0) })) }
        }
        let entries = model.history.filter { entry in
            (agentFilter == nil || entry.item.kind == agentFilter)
                && (q.isEmpty || (entry.item.title + entry.projectTitle).localizedCaseInsensitiveContains(q))
        }
        let byID = Dictionary(entries.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        if q.isEmpty {
            out += HistoryGrouping.byDay(entries.map(\.item), now: model.now).map { group in
                Section(label: group.label, hits: group.items.compactMap { byID[$0.id] }.map { .history($0) })
            }
        } else if !entries.isEmpty {
            out.append(Section(label: L("search.section.history"), hits: entries.map { .history($0) }))
        }
        return out
    }

    private func open(_ hit: Hit) {
        model.showHistoryPalette = false
        switch hit {
        case .history(let e): model.resumeHistory(e.item)
        case .session(let r): model.activateRevealing(r)
        case .bot(let b): model.bots.showWindow(select: b.id)
        case .item(let i): model.bots.showWindow(select: i.bot, item: i.id)
        case .inbox(let m): model.inbox.showWindow(select: m.id)
        }
    }

    private func close() {
        model.showHistoryPalette = false
        model.focusSelectedTerminal()
    }
}

/// 统一搜索里非历史的一行：图标、标题、标签（项目 / 机器人 / 发件人）、右侧状态。
struct SearchHitRow: View {
    @Environment(\.uiScale) private var uiScale
    let icon: String
    let title: String
    let tag: String
    let trailing: String
    let active: Bool
    let theme: Theme

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: icon).uiFont(size: 12).foregroundStyle(theme.fg3).frame(width: 16)
            Text(title).uiFont(size: 13).foregroundStyle(theme.fg1).lineLimit(1).truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)
            Text(PaletteRow.tagText(tag, scale: uiScale)).uiFont(size: 11).foregroundStyle(theme.fg2).lineLimit(1).fixedSize()
                .padding(.horizontal, 6).padding(.vertical, 1)
                .background(RoundedRectangle(cornerRadius: 5).fill(theme.chip))
            Text(active ? L("history.row.openHint") : trailing)
                .uiFont(size: 11, weight: active ? .semibold : .regular)
                .foregroundStyle(active ? theme.action : theme.fg3)
                .frame(minWidth: uiScale.metric(40), alignment: .trailing)
        }
        .padding(.horizontal, 10)
        .frame(height: uiScale.metric(36))
        .background(RoundedRectangle(cornerRadius: 8).fill(active ? theme.hover : Color.clear))
        .contentShape(Rectangle())
    }
}

struct PaletteRow: View {
    @Environment(\.uiScale) private var uiScale
    let entry: HistoryEntry
    let active: Bool
    let now: Date
    let theme: Theme
    var showAgent: Bool = AgentLabelPolicy.showAgentLabel

    var body: some View {
        HStack(spacing: 10) {
            Text(entry.item.title)
                .uiFont(size: 13)
                .foregroundStyle(theme.fg1)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)
            Text(Self.tagText(entry.projectTitle, scale: uiScale))
                .uiFont(size: 11)
                .foregroundStyle(theme.fg2)
                .lineLimit(1)
                .fixedSize()
                .padding(.horizontal, 6)
                .padding(.vertical, 1)
                .background(RoundedRectangle(cornerRadius: 5).fill(theme.chip))
            if entry.item.archivedPath != nil { ArchivedTag(theme: theme) }
            if showAgent { AgentTag(kind: entry.item.kind, theme: theme) }
            Group {
                if active {
                    Text(L("history.row.resumeHint")).fontWeight(.semibold).foregroundStyle(theme.action)
                } else {
                    Text(RelativeTime.short(from: entry.item.modifiedAt, now: now)).foregroundStyle(theme.fg3)
                }
            }
            .uiFont(size: 11, monospacedDigit: true)
            .frame(minWidth: uiScale.metric(40), alignment: .trailing)
        }
        .padding(.horizontal, 10)
        .frame(height: uiScale.metric(36))
        .background(RoundedRectangle(cornerRadius: 8).fill(active ? theme.hover : Color.clear))
        .contentShape(Rectangle())
        .help(historyHelp(entry.item))
    }

    /// 目录标签最宽 160pt（含 12pt 内边距）：按 11pt 字号估算宽度，超出时截断并加省略号（都随界面文字倍率缩放）。
    static func tagText(_ text: String, scale: UIScale = .standard) -> String {
        let font = NSFont.systemFont(ofSize: scale.font(11))
        let limit: CGFloat = scale.metric(148)
        func width(_ s: String) -> CGFloat { (s as NSString).size(withAttributes: [.font: font]).width }
        guard width(text) > limit else { return text }
        var prefix = ""
        for ch in text {
            if width(prefix + String(ch) + "…") > limit { break }
            prefix.append(ch)
        }
        return prefix + "…"
    }
}

/// 历史搜索面板的 agent 过滤胶囊。
struct AgentFilterChip: View {
    let title: String
    let selected: Bool
    let theme: Theme
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .uiFont(size: 11, weight: selected ? .semibold : .regular)
                .foregroundStyle(selected ? theme.fg1 : theme.fg3)
                .padding(.horizontal, 9)
                .padding(.vertical, 3)
                .background(Capsule().fill(selected ? Color.accentColor.opacity(0.18) : Color.secondary.opacity(0.08)))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }
}

/// 历史行上的小号灰色 agent 名（如「Claude」）。
struct AgentTag: View {
    let kind: AgentKind
    let theme: Theme

    var body: some View {
        Text(kind.displayName)
            .uiFont(size: 10.5)
            .foregroundStyle(theme.fg3)
            .lineLimit(1)
            .fixedSize()
    }
}

/// 「↩ 恢复」悬停标签。
struct ResumeLabel: View {
    let theme: Theme

    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: "arrow.uturn.backward").uiFont(size: 9, weight: .semibold)
            Text(L("action.resume"))
        }
        .uiFont(size: 11, weight: .semibold)
        .foregroundStyle(theme.action)
    }
}

/// 键帽样式（如 ⌘⇧H、esc）。
struct KeyCap: View {
    let text: String
    let theme: Theme

    var body: some View {
        Text(text)
            .uiFont(size: 10.5, weight: .medium)
            .foregroundStyle(theme.fg3)
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(RoundedRectangle(cornerRadius: 4).fill(theme.side))
            .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(theme.line, lineWidth: 1))
    }
}

struct HoverTextButtonStyle: ButtonStyle {
    let normal: Color
    let hover: Color

    func makeBody(configuration: Configuration) -> some View {
        HoverTextButton(configuration: configuration, normal: normal, hover: hover)
    }

    private struct HoverTextButton: View {
        let configuration: Configuration
        let normal: Color
        let hover: Color
        @State private var hovering = false

        var body: some View {
            configuration.label
                .foregroundStyle(hovering ? hover : normal)
                .onHover { hovering = $0 }
        }
    }
}

private func historyHelp(_ item: HistoryItem) -> String {
    var text = "\(item.title)\n\(item.cwd.replacingOccurrences(of: NSHomeDirectory(), with: "~"))"
    if let prompt = item.lastPrompt?.trimmingCharacters(in: .whitespacesAndNewlines), !prompt.isEmpty {
        let line = prompt.components(separatedBy: .newlines).joined(separator: " ")
        text += "\n" + L("history.tooltip.recent", line.count > 80 ? String(line.prefix(80)) + "…" : line)
    }
    return text
}

/// 面板的搜索框：AppKit NSTextField，以便可靠地拦截 ↑↓ / ↩ / esc，并在出现时自动聚焦。
struct PaletteSearchField: NSViewRepresentable {
    @Binding var text: String
    let placeholder: String
    let textColor: NSColor
    let placeholderColor: NSColor
    let onMove: (Int) -> Void
    let onSubmit: () -> Void
    let onCancel: () -> Void

    final class Field: NSTextField {
        /// 正在编辑（键盘焦点在这个输入框）。
        var isEditing: Bool { currentEditor() != nil && window?.firstResponder === currentEditor() }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard window != nil else { return }
            // 面板出现时终端 / 右侧列表可能在同一轮刷新里把焦点拿回去：几百毫秒内多试几次。
            for delay in [0.0, 0.05, 0.15, 0.35] {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in self?.focus() }
            }
        }

        func focus() {
            guard let window, !isEditing else { return }
            window.makeFirstResponder(self)
            currentEditor()?.selectedRange = NSRange(location: stringValue.utf16.count, length: 0)
        }
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: PaletteSearchField
        weak var field: Field?
        private var monitor: Any?

        init(_ parent: PaletteSearchField) { self.parent = parent }

        /// 兜底：面板开着时焦点被别的视图拿走，↑↓ / ↩ / esc 仍由面板处理；打字时先把焦点拉回输入框。
        func installMonitor() {
            guard monitor == nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, let field = self.field, let window = field.window, event.window === window,
                      !field.isEditing else { return event }
                let mods = event.modifierFlags.intersection([.command, .control, .option])
                guard mods.isEmpty else { return event }
                switch event.keyCode {
                case 126: self.parent.onMove(-1); return nil
                case 125: self.parent.onMove(1); return nil
                case 36, 76: self.parent.onSubmit(); return nil
                case 53: self.parent.onCancel(); return nil
                default:
                    field.focus()
                    return event
                }
            }
        }

        func removeMonitor() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            parent.text = field.stringValue
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            switch selector {
            case #selector(NSResponder.moveUp(_:)): parent.onMove(-1); return true
            case #selector(NSResponder.moveDown(_:)): parent.onMove(1); return true
            case #selector(NSResponder.insertNewline(_:)): parent.onSubmit(); return true
            case #selector(NSResponder.cancelOperation(_:)): parent.onCancel(); return true
            default: return false
            }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> Field {
        let field = Field()
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: 15)
        field.lineBreakMode = .byTruncatingTail
        field.cell?.usesSingleLineMode = true
        field.delegate = context.coordinator
        context.coordinator.field = field
        context.coordinator.installMonitor()
        return field
    }

    static func dismantleNSView(_ field: Field, coordinator: Coordinator) {
        coordinator.removeMonitor()
    }

    func updateNSView(_ field: Field, context: Context) {
        context.coordinator.parent = self
        if field.stringValue != text { field.stringValue = text }
        field.textColor = textColor
        let font = NSFont.systemFont(ofSize: context.environment.uiScale.font(15))
        if field.font != font { field.font = font }
        field.placeholderAttributedString = NSAttributedString(
            string: placeholder, attributes: [.foregroundColor: placeholderColor, .font: font])
    }
}

/// 历史里「已归档」的标记：agent 已清理了这段对话的记录，只剩 CC Desk 的备份（恢复时自动放回）。
struct ArchivedTag: View {
    let theme: Theme

    var body: some View {
        Text(L("history.archived"))
            .uiFont(size: 10.5, weight: .medium)
            .foregroundStyle(theme.fg2)
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(theme.line, lineWidth: 1))
            .fixedSize()
            .help(L("history.archived.help"))
    }
}
