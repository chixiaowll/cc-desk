import SwiftUI
import CCDeskCore

/// 侧栏 v2（docs/design/sidebar-v2.html）上面两块：「需要你」和「机器人」。
/// 放在会话列表的滚动区外面，各自只观察自己的数据，变化时不让会话列表重算。
struct SidebarTopBlocks: View {
    @ObservedObject var model: AppModel
    @ObservedObject var bots: BotsModel
    @ObservedObject var inbox: InboxModel
    /// 等你的会话（侧栏已经算好的分组里状态是 waiting 的）。
    let waitingRows: [SidebarRow]
    let theme: Theme

    struct Need: Identifiable {
        enum Kind: Equatable { case session(WaitingKind), bot, inbox }
        let id: String
        let kind: Kind
        let title: String
        let sub: String
        let open: () -> Void
    }

    static let maxShown = 5
    /// 机器人区最多多高（约 5 行），超出的在框里滚动。
    static let maxBotsHeight: CGFloat = 238
    @Environment(\.uiScale) private var uiScale

    private var needs: [Need] {
        var out: [Need] = []
        for row in waitingRows {
            out.append(Need(id: "s:" + row.id, kind: .session(row.session.waitingKind ?? .other), title: row.displayName,
                            sub: (row.session.waitingKind ?? .other).sentence(detail: row.session.waitingDetail),
                            open: { [model] in model.activate(row) }))
        }
        for item in bots.needsYou {
            out.append(Need(id: "b:\(item.id)", kind: .bot, title: "\(botTitle(item.bot)) · #\(item.id)",
                            sub: item.question ?? item.title,
                            open: { [bots] in bots.showWindow(select: item.bot, item: item.id) }))
        }
        // 收件箱只放 24 小时内新来的（积压的在底部「收件箱 N」按钮里，不占这里）。
        // 你自己在 Slack 里交代的事不放这里：进展和要你定的都在那条 thread 里说。
        let commands = Set(UserDefaults.standard.stringArray(forKey: SlackListen.commandItemsKey) ?? [])
        let fresh = inbox.items.filter { $0.status == .needsYou && !commands.contains($0.id) && Date().timeIntervalSince($0.createdAt) < 24 * 3600 }
            .sorted { $0.createdAt > $1.createdAt }
        for item in fresh {
            out.append(Need(id: "i:" + item.id, kind: .inbox,
                            title: item.sender.map { L("sidebar.needs.inboxFrom", $0) } ?? item.title,
                            sub: item.sender == nil ? (item.conversation ?? "") : item.title,
                            open: { [inbox] in inbox.showWindow(select: item.id) }))
        }
        return out
    }

    private func botTitle(_ name: String) -> String {
        bots.bots.first { $0.id == name }?.home.config.title ?? name
    }

    var body: some View {
        let all = needs
        VStack(alignment: .leading, spacing: 0) {
            if !all.isEmpty {
                needsBlock(all)
                theme.line.frame(height: 1).padding(.horizontal, 12)
            }
            if !bots.bots.isEmpty {
                botsBlock
                theme.line.frame(height: 1).padding(.horizontal, 12)
            }
        }
    }

    // MARK: 需要你

    private func needsBlock(_ all: [Need]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            PaneSectionTitle(text: L("sidebar.needs.title"), count: all.count, icon: "hand.raised.fill", tint: theme.pillWaitBg, theme: theme)
            VStack(alignment: .leading, spacing: 1) {
                ForEach(all.prefix(Self.maxShown)) { need in
                    Button(action: need.open) { needRow(need) }
                        .buttonStyle(.plain)
                }
                if all.count > Self.maxShown {
                    Text(L("sidebar.needs.more", all.count - Self.maxShown))
                        .uiFont(size: 11).foregroundStyle(theme.fg3)
                        .padding(.horizontal, 10).padding(.vertical, 3)
                }
            }
            .padding(.vertical, 4)
            .background(RoundedRectangle(cornerRadius: 10).fill(theme.pillWaitBg.opacity(0.22)))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(theme.pillWaitBg.opacity(0.6), lineWidth: 1))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private func needRow(_ need: Need) -> some View {
        let isSession = if case .session = need.kind { true } else { false }
        return HStack(spacing: 8) {
            Text(kindLabel(need.kind))
                .uiFont(size: 10, weight: .semibold)
                .foregroundStyle(isSession ? theme.pillWaitFg : theme.fg1)
                .frame(width: 46)
                .padding(.vertical, 2)
                .background(RoundedRectangle(cornerRadius: 5).fill(isSession ? theme.pillWaitBg : theme.chip))
            VStack(alignment: .leading, spacing: 1) {
                Text(need.title).uiFont(size: 12.5, weight: .semibold).foregroundStyle(theme.fg1).lineLimit(1)
                if !need.sub.isEmpty {
                    Text(need.sub).uiFont(size: 11).foregroundStyle(theme.fg2).lineLimit(1)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .contentShape(Rectangle())
    }

    private func kindLabel(_ kind: Need.Kind) -> String {
        switch kind {
        case .session(.approval): return L("sidebar.needs.kind.approve")
        case .session(.answer): return L("sidebar.needs.kind.answer")
        case .session(.other): return L("sidebar.needs.kind.other")
        case .bot: return L("sidebar.needs.kind.bot")
        case .inbox: return L("sidebar.needs.kind.inbox")
        }
    }

    // MARK: 机器人

    /// 「机器人」一块可以收起（点标题）：收起后标题行上写几个在跑、几个等你。
    @AppStorage("sidebarBotsCollapsed") private var botsCollapsed = false
    @State private var hoveredBot: String?

    private var botsSummary: String? {
        let running = bots.bots.filter { $0.lastRun.map { $0.endedAt == nil } ?? false }.count
        let needs = bots.bots.reduce(0) { $0 + $1.needsYou }
        let parts = [running > 0 ? L("bots.collapsed.running", running) : nil, needs > 0 ? L("bots.collapsed.needsYou", needs) : nil].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private var botsBlock: some View {
        VStack(alignment: .leading, spacing: 4) {
            Button {
                withAnimation(.easeInOut(duration: 0.15)) { botsCollapsed.toggle() }
            } label: {
                PaneSectionTitle(text: L("bots.title"), count: bots.bots.count, icon: "person.crop.circle.badge.checkmark",
                                 tint: theme.fg2, trailing: botsCollapsed ? botsSummary : nil, chevron: botsCollapsed, theme: theme)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if !botsCollapsed {
            // 最多放下 5 个的高度，再多的在框里滚动：机器人多了也不把下面的会话挤下去
            ScrollView {
                VStack(alignment: .leading, spacing: 1) {
                    ForEach(bots.bots) { s in
                        Button { bots.showWindow(select: s.id) } label: { botRow(s) }
                            .buttonStyle(.plain)
                            .help(L("bots.strip.help"))
                            .contextMenu {
                                Button(L("bots.chat.new")) { bots.newChat(s.home) }
                                Button(L("bots.chat.window")) { bots.showWindow(select: s.id) }
                            }
                        // 正在跑的对话列在下面，点进去实时看它在干什么，跑完接着聊
                        ForEach(s.active) { a in
                            Button { bots.watch(s.home, a) } label: { activeRow(a) }
                                .buttonStyle(.plain)
                                .help(L("sidebar.bots.active.help"))
                        }
                    }
                }
                .padding(.vertical, 4)
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(maxHeight: Self.maxBotsHeight * uiScale.factor)
            .fixedSize(horizontal: false, vertical: true)
            .background(RoundedRectangle(cornerRadius: 10).fill(theme.chip.opacity(0.45)))
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, botsCollapsed ? 4 : 8)
    }

    private func botRow(_ s: BotsModel.Summary) -> some View {
        let running = s.lastRun.map { $0.endedAt == nil } ?? false
        return HStack(spacing: 9) {
            ZStack(alignment: .bottomTrailing) {
                Text(s.home.config.avatarText)
                    .uiFont(size: 12, weight: .semibold).foregroundStyle(.white)
                    .frame(width: 26, height: 26)
                    .background(Circle().fill(Self.avatarColors[s.home.config.avatarHue % Self.avatarColors.count]))
                Circle().fill(running ? theme.dot : theme.fg3)
                    .frame(width: 8, height: 8)
                    .overlay(Circle().stroke(theme.side, lineWidth: 2))
            }
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 5) {
                    Text(s.home.config.title).uiFont(size: 12.5, weight: .medium).foregroundStyle(theme.fg1).lineLimit(1)
                    if s.mode == .auto {
                        Text(L("bots.mode.auto")).uiFont(size: 9.5, weight: .bold).foregroundStyle(theme.pillWaitFg)
                            .padding(.horizontal, 5).padding(.vertical, 1)
                            .background(Capsule().fill(theme.pillWaitBg))
                    }
                }
                Text(botLine(s, running: running)).uiFont(size: 11)
                    .foregroundStyle(s.needsYou > 0 || !s.residentDown.isEmpty ? theme.pillWaitFg : theme.fg3).lineLimit(1)
            }
            Spacer(minLength: 4)
            if hoveredBot == s.id {
                Button { bots.newChat(s.home) } label: {
                    Image(systemName: "plus.bubble").uiFont(size: 12).foregroundStyle(theme.fg2)
                }
                .buttonStyle(.plain)
                .help(L("bots.chat.new.help"))
            } else if let run = s.lastRun {
                Text(RelativeTime.short(from: run.startedAt, now: Date())).uiFont(size: 10.5).foregroundStyle(theme.fg3)
            }
        }
        .onHover { inside in
            if inside { hoveredBot = s.id } else if hoveredBot == s.id { hoveredBot = nil }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .contentShape(Rectangle())
    }

    private func activeRow(_ a: BotsModel.Active) -> some View {
        HStack(spacing: 6) {
            Circle().fill(theme.dot).frame(width: 5, height: 5)
            Text(bots.activeLabel(a)).uiFont(size: 11).foregroundStyle(theme.fg2).lineLimit(1).truncationMode(.tail)
            Spacer(minLength: 4)
            Text(RelativeTime.short(from: a.startedAt, now: Date())).uiFont(size: 10).foregroundStyle(theme.fg3)
        }
        .padding(.leading, 45)
        .padding(.trailing, 10)
        .padding(.vertical, 2)
        .contentShape(Rectangle())
    }

    /// 头像底色：几种不刺眼、明暗两种主题下都看得清白字的颜色。
    static let avatarColors: [Color] = [
        Color(red: 0.36, green: 0.52, blue: 0.80), Color(red: 0.30, green: 0.62, blue: 0.52), Color(red: 0.80, green: 0.50, blue: 0.30),
        Color(red: 0.62, green: 0.44, blue: 0.76), Color(red: 0.78, green: 0.40, blue: 0.48), Color(red: 0.45, green: 0.55, blue: 0.40),
    ]

    private func botLine(_ s: BotsModel.Summary, running: Bool) -> String {
        var parts: [String] = [running ? L("sidebar.bots.running") : L("bots.count.idle")]
        if !s.residentDown.isEmpty { parts.insert(L("bots.services.down", s.residentDown.joined(separator: "、")), at: 0) }
        if s.needsYou > 0 { parts.append(L("bots.count.needsYou", s.needsYou)) }
        if s.replyYou > 0 { parts.append(L("bots.count.replyYou", s.replyYou)) }
        if s.open > 0 { parts.append(L("bots.count.open", s.open)) }
        if s.waiting > 0 { parts.append(L("bots.count.waiting", s.waiting)) }
        return parts.joined(separator: " · ")
    }
}

/// 底部「收件箱 N」：所有需要你决定的收件箱消息（含积压的），点开收件箱。没有时不显示。
struct InboxPill: View {
    @ObservedObject var inbox: InboxModel
    let theme: Theme

    var body: some View {
        let n = inbox.items.filter { $0.status == .needsYou }.count
        if n > 0 {
            HStack {
                Button { inbox.showWindow() } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "tray").uiFont(size: 10.5)
                        Text(L("sidebar.inbox.pill")).uiFont(size: 11)
                        Text("\(n)").uiFont(size: 11, weight: .bold, monospacedDigit: true).foregroundStyle(theme.pillWaitBg)
                    }
                    .foregroundStyle(theme.fg1)
                    .padding(.horizontal, 8).padding(.vertical, 3)
                    .background(Capsule().fill(theme.chip))
                }
                .buttonStyle(.plain)
                .help(L("sidebar.inbox.pill.help"))
                Spacer()
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 6)
        }
    }
}
