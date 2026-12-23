import SwiftUI
import AppKit
import CCDeskCore

/// 侧栏会话行第二行是否显示模型短名（设置 › 通用「在侧栏显示模型」，默认开）。
enum SidebarModelPreference {
    static let defaultsKey = "sidebarShowsModel"
}

/// 侧栏中的一条会话（舒适密度：两行）。布局取自界面稿 `.rows .row`。
struct SessionRowView: View {
    let row: SidebarRow
    let selected: Bool
    let now: Date
    let appIcon: NSImage?
    let theme: Theme
    /// 非 nil 时（已结束的内嵌会话）悬停用「↩ 恢复」按钮替换时间。
    var onResume: (() -> Void)? = nil
    /// 是否在第二行显示 agent 名；由调用方按 `AgentLabelPolicy` 决定。
    var showAgentLabel: Bool = AgentLabelPolicy.showAgentLabel
    /// 是否在 agent 名后显示模型短名（「空闲 · Claude · Fable 5.1」）。
    var showModel: Bool = true
    /// 显示在独立窗口里（设计 §20.3）：名字后面一个小窗口图标。
    var detached: Bool = false
    /// 按住 ⌘ 时显示的编号（⌘1–9 切换到这一行）；nil 不显示。
    var shortcut: Int? = nil
    /// 悬停提示里追加的 token 用量（设计 §27）；nil 不显示。
    var tokens: String? = nil
    /// 单会话目录合并成一行时（设计 §35），第二行开头显示的项目名；nil 不显示。
    var projectName: String? = nil
    /// 行所在区域的底色（图标角标外圈在没有行背景时用它）；nil = 侧栏底色。
    var surface: Color? = nil
    /// 侧栏 v2 的紧凑样式：前面一个小状态点代替 26pt 图标块（宿主 App 见悬停提示）。
    var compact: Bool = false
    @State private var hovering = false
    @Environment(\.uiScale) private var uiScale

    private var isWaiting: Bool { row.session.status.isWaiting }
    private var isMissing: Bool {
        if case .missing = row.session.host { return true }
        return false
    }

    /// 行背景：选中 > 等批准 > 悬停 > 透明（与界面稿 CSS 的覆盖顺序一致）。
    private var background: Color {
        if selected { return theme.sel }
        if isWaiting { return theme.waitRow }
        if hovering { return theme.hover }
        return .clear
    }

    /// 图标角标外圈的颜色，需与行背景一致，才能把角标和图标分开。
    private var ringColor: Color {
        if selected { return theme.sel }
        if isWaiting { return theme.waitRow }
        if hovering { return theme.hover }
        return surface ?? theme.side
    }

    var body: some View {
        HStack(spacing: 9) {
            if compact {
                Circle().fill(compactDot)
                    .frame(width: 7, height: 7)
                    .frame(width: 12)
            } else {
                SessionTile(host: row.session.host, status: row.session.status, unread: row.showsUnread, appIcon: appIcon,
                            ring: ringColor, extRing: selected || isWaiting || theme.isDark ? ringColor : theme.extRing,
                            theme: theme)
            }
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 9) {
                    Text(row.displayName)
                        .uiFont(size: 12.5, weight: row.showsUnread ? .semibold : .medium)
                        .foregroundStyle(theme.fg1)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(maxWidth: detached ? nil : .infinity, alignment: .leading)
                    if detached {
                        Image(systemName: "macwindow")
                            .uiFont(size: 10)
                            .foregroundStyle(theme.fg3)
                            .help(L("row.detached.help"))
                        Spacer(minLength: 0)
                    }
                    if hovering, let onResume {
                        Button(action: onResume) {
                            HStack(spacing: 3) {
                                Image(systemName: "arrow.uturn.left").uiFont(size: 9, weight: .semibold)
                                Text(L("action.resume")).uiFont(size: 11, weight: .semibold)
                            }
                            .foregroundStyle(theme.action)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help(L("row.resume.help"))
                    } else {
                        Text(RelativeTime.short(from: row.session.statusChangedAt, now: now))
                            .uiFont(size: 10.5, monospacedDigit: true)
                            .foregroundStyle(theme.fg3)
                    }
                }
                .frame(height: uiScale.metric(17))
                statusLine
                    .uiFont(size: 11)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(height: uiScale.metric(14))
            }
        }
        .padding(.leading, 8)
        .padding(.trailing, 10)
        .padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: 8).fill(background))
        .overlay {
            if selected { RoundedRectangle(cornerRadius: 8).strokeBorder(theme.selLine, lineWidth: 1) }
        }
        .overlay(alignment: .topTrailing) {
            if let shortcut {
                Text("⌘\(shortcut)")
                    .uiFont(size: 11, weight: .semibold, monospacedDigit: true)
                    .foregroundStyle(theme.chipWorkFg)
                    .padding(.horizontal, 6)
                    .frame(height: uiScale.metric(18))
                    .background(Capsule().fill(theme.accent))
                    .padding(.top, 5)
                    .padding(.trailing, 8)
                    .transition(.opacity)
            }
        }
        .shadow(color: selected ? theme.selShadow : .clear, radius: 1, y: 1)
        .opacity(row.session.status == .ended || RelativeTime.isStale(row.session.statusChangedAt, now: now) ? 0.55 : 1)
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .help(tokens.map { row.tooltip.isEmpty ? $0 : row.tooltip + "\n" + $0 } ?? row.tooltip)
    }

    /// 第二行：状态文字（状态色）+ 可选的「 · <agent>」「 · <模型>」（次要灰色）。目录缺失显示路径，不带 agent。
    /// 模型排在最后：行窄时整行尾部截断，先截掉的是模型；完整模型 id 见行的悬停提示。
    private var statusLine: Text {
        if isMissing {
            return Text(L("status.directoryMissing")).fontWeight(.medium).foregroundColor(theme.pillMissFg)
                + Text(" · \(row.session.cwd.replacingOccurrences(of: NSHomeDirectory(), with: "~"))").foregroundColor(theme.fg2)
        }
        return projectPrefix + statusText + agentSuffix + modelSuffix
    }

    /// 紧凑样式的状态点：等批准橙、处理中绿、完成未读用未读色、其余灰。
    private var compactDot: Color {
        if isMissing { return theme.pillMissFg }
        if row.showsUnread && !isWaiting { return theme.unread }
        switch row.session.status {
        case .waiting: return theme.pillWaitBg
        case .working: return theme.dot
        case .idle, .ended, .unknown: return theme.fg3.opacity(0.6)
        }
    }

    private var projectPrefix: Text {
        // 项目名和标题一样（「项目A / 项目A · 休眠」）就不重复写。
        guard let projectName, projectName != row.displayName else { return Text("") }
        return Text("\(projectName) · ").fontWeight(.medium).foregroundColor(theme.fg2)
    }

    private var statusText: Text {
        if row.showsUnread {
            return Text(row.statusLabel).fontWeight(.medium).foregroundColor(theme.unread)
        }
        switch row.session.status {
        case .waiting:
            let label = row.statusLabel
            return Text(row.session.waitingDetail.map { "\(label) · \($0)" } ?? label).fontWeight(.bold).foregroundColor(theme.pillWaitBg)
        case .working:
            return Text(AgentStatus.working.label).fontWeight(.medium).foregroundColor(theme.pillWorkFg)
        case .idle, .ended, .unknown:
            return Text(row.statusLabel).fontWeight(.medium).foregroundColor(theme.fg3)
        }
    }

    private var agentSuffix: Text {
        guard showAgentLabel, let agent = row.agentLabel else { return Text("") }
        return Text(" · \(agent)").fontWeight(.regular).foregroundColor(theme.fg2)
    }

    private var modelSuffix: Text {
        guard showAgentLabel, showModel, let model = row.modelName else { return Text("") }
        return Text(" · \(model)").fontWeight(.regular).foregroundColor(theme.fg3)
    }
}

/// 26pt 图标块：内嵌 = 暖灰底终端符号；外部 = 宿主 App 真实图标 + 右上角「↗」；右下角状态点。
struct SessionTile: View {
    let host: SessionHost
    let status: AgentStatus
    /// 已完成·未读：右下角显示实心鼠尾草绿点（等批准优先，调用方传入的已是 `showsUnread`）。
    var unread: Bool = false
    let appIcon: NSImage?
    /// 状态点外圈颜色（= 行背景）。
    let ring: Color
    /// 「↗」角标外圈颜色。
    let extRing: Color
    let theme: Theme
    @Environment(\.uiScale) private var uiScale

    private var isExternal: Bool {
        switch host {
        case .terminalApp, .vscode, .other: return true
        case .embedded, .missing, .background: return false
        }
    }

    var body: some View {
        tile
            .frame(width: uiScale.metric(26), height: uiScale.metric(26))
            .overlay(alignment: .topTrailing) {
                if isExternal { ExternalBadge(ring: extRing, theme: theme).offset(x: 3 + 1.5, y: -3 - 1.5) }
            }
            .overlay(alignment: .bottomTrailing) {
                if let color = dotColor {
                    ZStack {
                        Circle().fill(ring).frame(width: 9, height: 9)
                        if status == .working {
                            BreathingDot(color: color, size: 6)
                        } else {
                            Circle().fill(color).frame(width: 6, height: 6)
                        }
                    }
                    .offset(x: 2, y: 2)
                }
            }
    }

    private var dotColor: Color? {
        if case .missing = host { return nil }
        if unread && !status.isWaiting { return theme.unread }
        switch status {
        case .waiting: return theme.pillWaitBg
        case .working: return theme.dot
        case .idle, .ended, .unknown: return nil
        }
    }

    @ViewBuilder private var tile: some View {
        switch host {
        case .missing:
            symbolTile("questionmark.folder", bg: theme.tileMissBg, fg: theme.tileMissFg)
        case .embedded:
            // 休眠 / 已结束的会话用月亮，一眼和醒着的分开。
            symbolTile(status == .ended ? "moon.fill" : "apple.terminal", bg: theme.tileEmbBg, fg: theme.tileEmbFg)
        case .background:
            // 后台任务：叠放的方块，表示「在后台跑、没接到终端里」。
            symbolTile("square.stack", bg: theme.tileEmbBg, fg: theme.tileEmbFg)
        case .terminalApp, .vscode, .other:
            if let appIcon {
                AppIconImage(image: appIcon, theme: theme)
            } else {
                symbolTile("apple.terminal", bg: theme.tileTermBg, fg: theme.tileTermFg)
            }
        }
    }

    private func symbolTile(_ name: String, bg: Color, fg: Color) -> some View {
        RoundedRectangle(cornerRadius: 7)
            .fill(bg)
            .overlay(Image(systemName: name).uiFont(size: 13).foregroundStyle(fg))
    }
}

/// 外部 App 图标。深色外观下加一圈 0.6pt 的半透明白色描边（沿图标形状）+ 投影，避免黑色图标融进深色侧栏。
struct AppIconImage: View {
    let image: NSImage
    let theme: Theme

    var body: some View {
        let icon = Image(nsImage: image).resizable().interpolation(.high).aspectRatio(contentMode: .fit)
        if let rim = theme.appIconRim {
            icon
                .shadow(color: rim, radius: 0.6)
                .shadow(color: theme.appIconShadow, radius: theme.appIconShadowRadius, y: 1)
        } else {
            icon.shadow(color: theme.appIconShadow, radius: theme.appIconShadowRadius, y: 1)
        }
    }
}

/// 右上角 12pt「↗」角标；外圈 1.5pt 与行背景同色，把角标和图标分开。
struct ExternalBadge: View {
    let ring: Color
    let theme: Theme

    var body: some View {
        ZStack {
            Circle().fill(ring).frame(width: 15, height: 15)
            Circle().fill(theme.extBg).frame(width: 12, height: 12)
            Image(systemName: "arrow.up.right")
                .uiFont(size: 6.5, weight: .bold)
                .foregroundStyle(theme.extFg)
        }
        .frame(width: 15, height: 15)
    }
}

struct RowMenu: View {
    @ObservedObject var model: AppModel
    let row: SidebarRow

    var body: some View {
        switch row.session.host {
        case .missing:
            Button(L("row.menu.openElsewhere")) { model.relocateMissing(row) }
            Button(L("row.menu.remove")) { model.removeMissing(row) }
        case .background(let jobID):
            Button(L("row.menu.attachJob")) { model.attachBackgroundJob(jobID, cwd: row.session.cwd) }
            Divider()
            Button(L("row.menu.revealInFinder")) { model.revealInFinder(row) }
            Button(L("row.menu.copyResumeCommand")) { model.copyResumeCommand(row) }
            Divider()
            Button(L("row.menu.stopJob")) { model.stopBackgroundJob(row) }
        default:
            if row.session.host.isEmbedded, row.session.status == .ended {
                Button(L("row.menu.resume")) { model.resumeEnded(row) }
                    .disabled(model.isResumingEnded(row))
                Divider()
            }
            if case .embedded(let tid) = row.session.host {
                Button(L("row.menu.openRight")) { model.openInSplit(tid, edge: .right) }
                    .disabled(!model.canOpenInSplit(tid, edge: .right))
                Button(L("row.menu.openBelow")) { model.openInSplit(tid, edge: .bottom) }
                    .disabled(!model.canOpenInSplit(tid, edge: .bottom))
                Button(model.isDetached(tid) ? L("row.menu.showWindow") : L("row.menu.openInWindow")) { model.detach(tid) }
                Toggle(L("row.menu.quiet"), isOn: Binding(get: { model.isQuiet(tid) }, set: { model.setQuiet(tid, $0) }))
                if row.session.kind == .claude, row.session.status != .ended {
                    Button(L("row.menu.sleepNow")) { model.sleepNow(row) }
                        .disabled(!model.canSleepNow(row))
                }
                if row.session.kind == .claude {
                    Toggle(L("row.menu.keepAwake"), isOn: Binding(get: { model.isKeepAwake(tid) }, set: { model.setKeepAwake(tid, $0) }))
                }
                Divider()
            }
            Button(L("row.menu.revealInFinder")) { model.revealInFinder(row) }
            if row.session.sessionID != nil {
                Button(L("row.menu.copyResumeCommand")) { model.copyResumeCommand(row) }
            }
            if !row.session.host.isEmbedded {
                Button(L("row.menu.takeOver")) { model.takeOver(row) }
                    .disabled(row.session.sessionID == nil || row.session.pid == nil || model.isTakingOver(row))
            }
            Divider()
            if row.session.host.isEmbedded {
                Button(row.session.status == .ended || row.session.status == .unknown ? L("row.menu.closeTerminal") : L("row.menu.close")) {
                    model.close(row)
                }
            } else {
                Button(L("row.menu.kill")) { model.killExternal(row) }
            }
        }
    }
}
