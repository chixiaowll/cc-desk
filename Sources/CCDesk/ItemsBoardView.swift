import SwiftUI
import CCDeskCore

/// 单子总表（docs/design/items-board.html）：所有机器人的单在一张表里，像 issue 列表。
/// 开着的按「要不要你动手」分组：要你处理 → 进行中 → 在等；也能切到「按事情看」，同一件事拆出来的单串成一棵树。
struct ItemsBoardColumn: View {
    @ObservedObject var bots: BotsModel
    let theme: Theme

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            theme.line.frame(height: 1)
            ScrollView {
                VStack(alignment: .leading, spacing: 3) {
                    let items = bots.boardItems
                    if items.isEmpty {
                        Text(bots.boardQuery.isEmpty ? L("board.empty") : L("bots.history.noMatch"))
                            .uiFont(size: 12).foregroundStyle(theme.fg3).padding(.vertical, 20)
                    } else if bots.boardByThread {
                        threads(items)
                    } else {
                        byStatus(items)
                    }
                }
                .padding(16)
            }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(L("board.title")).uiFont(size: 15, weight: .semibold).foregroundStyle(theme.fg1)
                Spacer()
                Picker("", selection: $bots.boardByThread) {
                    Text(L("board.byStatus")).tag(false)
                    Text(L("board.byThread")).tag(true)
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
            }
            HStack(spacing: 8) {
                let counts = bots.boardCounts
                Picker("", selection: $bots.boardTab) {
                    Text(L("board.tab.open", counts.open)).tag(BotsModel.BoardTab.open)
                    Text(L("board.tab.closed", counts.closed)).tag(BotsModel.BoardTab.closed)
                    Text(L("board.tab.all", counts.open + counts.closed)).tag(BotsModel.BoardTab.all)
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
                Spacer()
                TextField(L("board.search"), text: $bots.boardQuery)
                    .textFieldStyle(.roundedBorder).frame(maxWidth: 180)
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    chip(L("board.allBots"), selected: bots.boardBot == nil) { bots.boardBot = nil }
                    ForEach(bots.bots) { s in
                        chip(BotPreamble.personName(s.home), selected: bots.boardBot == s.id) { bots.boardBot = s.id }
                    }
                }
            }
        }
        .padding(.horizontal, 16).padding(.top, 16).padding(.bottom, 12)
    }

    private func chip(_ text: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Text(text).uiFont(size: 11.5, weight: selected ? .semibold : .regular)
            .foregroundStyle(selected ? theme.side : theme.fg2)
            .padding(.horizontal, 9).padding(.vertical, 3)
            .background(Capsule().fill(selected ? theme.fg1 : theme.chip))
            .contentShape(Capsule())
            .onTapGesture(perform: action)
    }

    // MARK: 按状态

    @ViewBuilder
    private func byStatus(_ items: [BotItem]) -> some View {
        let you = items.filter { $0.status == .needsYou }.sorted { $0.updatedAt < $1.updatedAt }
        group(L("board.group.you"), L("board.group.you.hint"), you)
        group(L("bots.section.open"), L("board.group.open.hint"), items.filter { $0.status == .open })
        group(L("bots.section.waiting"), L("board.group.waiting.hint"), items.filter { $0.status == .waiting })
        group(L("board.group.closed"), nil, items.filter(\.status.isClosed).sorted { $0.updatedAt > $1.updatedAt })
    }

    @ViewBuilder
    private func group(_ title: String, _ hint: String?, _ items: [BotItem]) -> some View {
        if !items.isEmpty {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(title).uiFont(size: 12, weight: .bold).foregroundStyle(theme.fg1)
                Text("\(items.count)").uiFont(size: 11.5, monospacedDigit: true).foregroundStyle(theme.fg3)
                if let hint { Text(hint).uiFont(size: 11).foregroundStyle(theme.fg3) }
            }
            .padding(.top, 10).padding(.bottom, 2)
            ForEach(items, id: \.id) { row($0, depth: 0) }
        }
    }

    // MARK: 按事情

    @ViewBuilder
    private func threads(_ items: [BotItem]) -> some View {
        ForEach(BotItemThreads.group(items)) { thread in
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(threadTitle(thread)).uiFont(size: 12, weight: .semibold).foregroundStyle(theme.fg1).lineLimit(1)
                    Spacer(minLength: 4)
                    Text(L("board.thread.count", thread.entries.count)).uiFont(size: 11).foregroundStyle(theme.fg3)
                    if let url = thread.entries.first?.item.source.url {
                        Button(L("board.openSource")) { bots.openURL(url) }.buttonStyle(.plain)
                            .uiFont(size: 11, weight: .semibold).foregroundStyle(theme.action)
                    }
                }
                ForEach(thread.entries, id: \.item.id) { row($0.item, depth: $0.depth) }
            }
            .padding(10)
            .background(RoundedRectangle(cornerRadius: 9).fill(theme.chip.opacity(0.35)))
            .padding(.bottom, 6)
        }
    }

    private func threadTitle(_ thread: BotItemThreads.Thread) -> String {
        let key = thread.key
        if key.hasPrefix("inbox:slack:") || key.hasPrefix("slack:") { return L("board.thread.slack", thread.entries.first?.item.title ?? "") }
        return thread.entries.first?.item.title ?? key
    }

    // MARK: 一行

    private func row(_ item: BotItem, depth: Int) -> some View {
        let owner = item.assignee ?? item.bot
        let you = item.status == .needsYou
        return HStack(alignment: .top, spacing: 9) {
            avatar(owner)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text("#\(item.id)").uiFont(size: 11, monospacedDigit: true).foregroundStyle(theme.fg3)
                    Text(item.title).uiFont(size: 12.5, weight: .medium).foregroundStyle(theme.fg1).lineLimit(1)
                }
                HStack(spacing: 6) {
                    BoardStatusPill(item: item, theme: theme)
                    Text(subtitle(item)).uiFont(size: 11).foregroundStyle(theme.fg2).lineLimit(1)
                }
            }
            Spacer(minLength: 4)
            VStack(alignment: .trailing, spacing: 2) {
                Text(RelativeTime.short(from: item.touchedAt, now: Date())).uiFont(size: 10.5).foregroundStyle(theme.fg3)
                if you, BotsModel.askedInSlack(item), let url = item.source.url {
                    Button(L("board.replyInSlack")) { bots.openURL(url) }.buttonStyle(.plain)
                        .uiFont(size: 11, weight: .semibold).foregroundStyle(theme.action)
                }
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 7)
        .padding(.leading, CGFloat(depth) * 16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8).fill(
            bots.selectedItem == item.id ? theme.sel : (you ? theme.pillWaitBg.opacity(0.12) : Color.clear)))
        .contentShape(Rectangle())
        .onTapGesture { bots.selectedItem = item.id }
    }

    private func subtitle(_ item: BotItem) -> String {
        var parts: [String] = []
        if let a = item.assignee, a != item.bot { parts.append(L("board.handoff", name(item.bot), name(a))) }
        switch item.status {
        case .needsYou: if let q = item.question { parts.append(q) }
        case .waiting:
            if let r = item.waitReason { parts.append(r) }
            if item.links.contains(where: { $0.kind == BotCLI.checkKind && $0.state != BotCLI.checkMet }) { parts.append(L("board.checking")) }
            if let due = item.dueAt { parts.append(L("board.until", due.formatted(date: .abbreviated, time: .shortened))) }
        default:
            if let d = item.doneMeans { parts.append(d) }
        }
        return parts.joined(separator: " · ")
    }

    private func name(_ bot: String) -> String {
        bots.summary(bot).map { BotPreamble.personName($0.home) } ?? bot
    }

    private func avatar(_ bot: String) -> some View {
        let home = bots.summary(bot)?.home
        return Text(home?.config.avatarText ?? String(bot.prefix(1)))
            .uiFont(size: 11, weight: .semibold).foregroundStyle(.white)
            .frame(width: 22, height: 22)
            .background(Circle().fill(SidebarTopBlocks.avatarColors[(home?.config.avatarHue ?? 0) % SidebarTopBlocks.avatarColors.count]))
    }
}

/// 状态小标签：要你处理的用醒目色；在 Slack 里等你回的单独写出来。
struct BoardStatusPill: View {
    let item: BotItem
    let theme: Theme

    var body: some View {
        let you = item.status == .needsYou
        let text = you && BotsModel.askedInSlack(item) ? L("board.pill.slack") : BotDetailColumnStatus.text(item.status)
        Text(text).uiFont(size: 10, weight: .semibold)
            .foregroundStyle(you ? theme.pillWaitFg : theme.fg2)
            .padding(.horizontal, 6).padding(.vertical, 1)
            .background(Capsule().fill(you ? theme.pillWaitBg : theme.chip))
    }
}
