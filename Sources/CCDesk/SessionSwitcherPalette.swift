import SwiftUI
import CCDeskCore

/// 快速切换会话（⌘P，设计 §32）：搜索名字 / 项目 / agent / 模型；↑↓ 选择、↩ 切换、esc 关闭。
/// 没有搜索词时默认选中上一个用过的会话，⌘P ↩ 就能在两个会话之间来回切。
struct SessionSwitcherPalette: View {
    @Environment(\.uiScale) private var uiScale
    @ObservedObject var model: AppModel
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject private var themes = ThemeStore.shared
    @State private var query = ""
    @State private var selection = 0

    var body: some View {
        let theme = themes.theme(for: colorScheme)
        let entries = model.switcherEntries
        let ranked = SessionSwitcher.rank(entries.map(\.item), query: query)
        let rows = ranked.compactMap { item in entries.first { $0.item.id == item.id } }
        ZStack(alignment: .top) {
            theme.backdrop
                .ignoresSafeArea()
                .contentShape(Rectangle())
                .onTapGesture { close() }
            panel(theme: theme, rows: rows)
                .padding(.top, 44)
                .padding(.horizontal, 16)
        }
        .onExitCommand { close() }
        .onAppear {
            selection = SessionSwitcher.initialSelection(ranked, query: "", current: model.selectedID,
                                                        recent: model.recentSelections)
        }
    }

    private func panel(theme: Theme, rows: [(row: SidebarRow, item: SessionSwitcher.Item)]) -> some View {
        let active = rows.indices.contains(selection) ? rows[selection].row.id : nil
        return VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass").uiFont(size: 14).foregroundStyle(theme.fg3)
                PaletteSearchField(
                    text: $query,
                    placeholder: L("switcher.search"),
                    textColor: NSColor(theme.fg1),
                    placeholderColor: NSColor(theme.fg3),
                    onMove: { delta in
                        guard !rows.isEmpty else { return }
                        selection = min(max(0, selection + delta), rows.count - 1)
                    },
                    onSubmit: { if rows.indices.contains(selection) { open(rows[selection].row) } },
                    onCancel: { close() })
                KeyCap(text: "esc", theme: theme)
                CloseButton { close() }
            }
            .padding(.horizontal, 16)
            .frame(height: uiScale.metric(50))
            .overlay(alignment: .bottom) { theme.line.frame(height: 1) }

            if rows.isEmpty {
                Text(L("switcher.noMatches"))
                    .uiFont(size: 12)
                    .foregroundStyle(theme.fg3)
                    .padding(.vertical, 24)
                    .padding(.horizontal, 16)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(Array(rows.enumerated()), id: \.element.row.id) { index, entry in
                                SwitcherRow(row: entry.row, project: entry.item.project, active: entry.row.id == active,
                                            current: entry.row.id == model.selectedID,
                                            shortcut: model.shortcutNumber(of: entry.row.id), theme: theme)
                                    .id(entry.row.id)
                                    .onHover { inside in if inside { selection = index } }
                                    .onTapGesture { open(entry.row) }
                            }
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 6)
                    }
                    .frame(height: min(CGFloat(rows.count) * uiScale.metric(46) + 12, uiScale.metric(460)))
                    .onChange(of: selection) { _, newValue in
                        if rows.indices.contains(newValue) { proxy.scrollTo(rows[newValue].row.id) }
                    }
                }
            }

            HStack(spacing: 14) {
                HStack(spacing: 3) { KeyCap(text: "↑", theme: theme); KeyCap(text: "↓", theme: theme); Text(L("history.hint.select")) }
                HStack(spacing: 3) { KeyCap(text: "↩", theme: theme); Text(L("switcher.hint.open")) }
                HStack(spacing: 3) { KeyCap(text: "⌘[", theme: theme); KeyCap(text: "⌘]", theme: theme); Text(L("switcher.hint.adjacent")) }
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
        .onChange(of: query) { _, newValue in
            selection = newValue.trimmingCharacters(in: .whitespaces).isEmpty
                ? SessionSwitcher.initialSelection(rows.map(\.item), query: "", current: model.selectedID,
                                                   recent: model.recentSelections)
                : 0
        }
    }

    private func open(_ row: SidebarRow) {
        model.showSessionSwitcher = false
        model.activateRevealing(row)
    }

    private func close() {
        model.showSessionSwitcher = false
        model.focusSelectedTerminal()
    }
}

/// 一行：图标（带状态点）+ 名字 + 「项目 · 状态 · agent · 模型」+ 当前标记 / ⌘ 编号。
private struct SwitcherRow: View {
    @Environment(\.uiScale) private var uiScale
    let row: SidebarRow
    let project: String
    let active: Bool
    let current: Bool
    let shortcut: Int?
    let theme: Theme

    var body: some View {
        HStack(spacing: 10) {
            SessionTile(host: row.session.host, status: row.session.status, unread: row.showsUnread, appIcon: nil,
                        ring: active ? theme.sel : theme.main, extRing: active ? theme.sel : theme.main, theme: theme)
            VStack(alignment: .leading, spacing: 1) {
                Text(row.displayName)
                    .uiFont(size: 13, weight: .medium)
                    .foregroundStyle(theme.fg1)
                    .lineLimit(1)
                Text(([project, row.statusLabel, row.session.kind.displayName] + [row.modelName].compactMap { $0 })
                        .joined(separator: " · "))
                    .uiFont(size: 11)
                    .foregroundStyle(theme.fg3)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            Spacer(minLength: 6)
            if current {
                Text(L("switcher.current")).uiFont(size: 10.5).foregroundStyle(theme.fg3)
            }
            if let shortcut { KeyCap(text: "⌘\(shortcut)", theme: theme) }
        }
        .padding(.horizontal, 10)
        .frame(height: uiScale.metric(46))
        .background(RoundedRectangle(cornerRadius: 8).fill(active ? theme.sel : Color.clear))
        .contentShape(Rectangle())
    }
}
