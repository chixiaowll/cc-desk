import SwiftUI
import AppKit
import CCDeskCore

/// 详情区标题栏的会话标签（设计 §36）：「最近活跃」的会话排成一排标签，点一下切过去（与点侧栏同效）；
/// 主窗口当前显示的会话高亮，不在最近活跃里时补在最后。放不下的收进「更多」菜单。右边「+」在当前目录新建。
struct SessionTabBar: View {
    @ObservedObject var model: AppModel
    /// 主窗口当前显示的会话。
    let current: SidebarRow?
    let theme: Theme
    let maxWidth: CGFloat
    @Environment(\.uiScale) private var uiScale

    static let spacing: CGFloat = 4

    var body: some View {
        let recent = model.sidebarLayout.recent
        let rows = current.map { row in recent.contains { $0.id == row.id } ? recent : recent + [row] } ?? recent
        let byID = Dictionary(rows.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let plus = uiScale.metric(26) + Self.spacing
        let layout = SessionTabs.layout(rows.map(\.id), current: current?.id, available: Double(maxWidth - plus),
                                        minWidth: Double(uiScale.metric(118) + Self.spacing),
                                        maxWidth: Double(uiScale.metric(210) + Self.spacing),
                                        overflowWidth: Double(uiScale.metric(44) + Self.spacing))
        HStack(spacing: Self.spacing) {
            ForEach(layout.visible, id: \.self) { id in
                if let row = byID[id] {
                    Button { model.activateRevealing(row) } label: {
                        SessionTab(row: row, selected: row.id == current?.id,
                                   shortcut: model.commandHeld ? model.shortcutNumber(of: row.id) : nil, theme: theme)
                    }
                    .buttonStyle(.plain)
                    .frame(width: CGFloat(layout.tabWidth) - Self.spacing)
                    .contextMenu { RowMenu(model: model, row: row) }
                }
            }
            if !layout.overflow.isEmpty {
                Menu {
                    ForEach(layout.overflow.compactMap { byID[$0] }) { row in
                        Button("\(row.displayName) · \(row.groupTitle)") { model.activateRevealing(row) }
                    }
                } label: {
                    Text("+\(layout.overflow.count)")
                        .uiFont(size: 11.5, weight: .semibold)
                        .foregroundStyle(theme.fg2)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .frame(width: uiScale.metric(44))
                .help(L("tabs.more.help", layout.overflow.count))
            }
            NewTabMenu(model: model, cwd: model.launchDirectory(for: current), theme: theme)
                .frame(width: uiScale.metric(26))
        }
        .frame(maxWidth: maxWidth, alignment: .leading)
    }
}

/// 一个会话标签：状态点 + 会话名，第二行项目名 · agent（模型等完整信息在悬停提示里）。选中时与侧栏选中行同样的底色和描边。
struct SessionTab: View {
    let row: SidebarRow
    let selected: Bool
    /// 按住 ⌘ 时显示的编号（与侧栏一致）。
    let shortcut: Int?
    let theme: Theme
    @State private var hovering = false
    @Environment(\.uiScale) private var uiScale

    private var subtitle: String {
        let detail = row.session.kind.isAgent ? row.session.kind.displayName : row.statusLabel
        return "\(row.groupTitle) · \(detail)"
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 7)
        HStack(spacing: 7) {
            PaneStatusDot(row: row, theme: theme)
            VStack(alignment: .leading, spacing: 0) {
                Text(row.displayName)
                    .uiFont(size: 12, weight: selected ? .semibold : .medium)
                    .foregroundStyle(selected ? theme.fg1 : theme.fg2)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Text(subtitle)
                    .uiFont(size: 10.5)
                    .foregroundStyle(theme.fg3)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            Spacer(minLength: 0)
            if let shortcut {
                Text("⌘\(shortcut)")
                    .uiFont(size: 10.5, weight: .semibold)
                    .foregroundStyle(theme.fg2)
            }
        }
        .padding(.horizontal, 9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .frame(height: uiScale.metric(34))
        .background(shape.fill(selected ? theme.sel : hovering ? theme.hover : Color.clear))
        .overlay { if selected { shape.strokeBorder(theme.selLine, lineWidth: 1) } }
        .contentShape(shape)
        .onHover { hovering = $0 }
        .help(row.tooltip)
    }
}

/// 标签条右侧的「+」：在当前会话的目录新建终端（排第一）或 agent，也可以另选目录（新建会话面板）。
struct NewTabMenu: View {
    @ObservedObject var model: AppModel
    let cwd: String
    let theme: Theme

    var body: some View {
        Menu {
            Section(L("sidebar.newInProject", HistoryEntry.projectTitle(root: cwd))) {
                AgentLaunchMenu(model: model, cwd: cwd, terminalFirst: true)
            }
            Divider()
            Button(L("tabs.new.chooseDir")) { model.showNewSession = true }
        } label: {
            Image(systemName: "plus")
                .foregroundStyle(theme.fg2)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(L("tabs.new.help"))
    }
}
