import SwiftUI
import AppKit
import CCDeskCore

/// 机器人窗口（设计 §9）：左边「需要你」和机器人列表；中间选中机器人的主页（需要你 / 进行中 / 在等 / 最近完成 / 最近运行）；
/// 右边选中的单（评论、记录、回答框），没选单时是机器人的 SOUL、记忆、配置和最近改动（可撤销）。
struct BotsView: View {
    @ObservedObject var bots: BotsModel
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject private var themes = ThemeStore.shared

    var body: some View {
        let theme = themes.theme(for: colorScheme)
        HStack(spacing: 0) {
            BotsSidebar(bots: bots, theme: theme)
                .frame(width: 240)
                .background(theme.side)
            theme.line.frame(width: 1)
            BotHomeColumn(bots: bots, theme: theme)
                .frame(minWidth: 340, maxWidth: .infinity, maxHeight: .infinity)
                .background(theme.main)
            theme.line.frame(width: 1)
            BotDetailColumn(bots: bots, theme: theme)
                .frame(width: 380)
                .frame(maxHeight: .infinity)
                .background(theme.main)
        }
    }
}

private struct BotsSidebar: View {
    @ObservedObject var bots: BotsModel
    let theme: Theme

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 2) {
                row(title: L("board.title"), subtitle: boardLine, selected: bots.showingBoard && bots.selectedItem == nil,
                    badge: bots.needsYou.count + bots.bots.map(\.replyYou).reduce(0, +))
                    .onTapGesture { bots.selection = BotsModel.boardID; bots.selectedItem = nil }
                    .padding(.bottom, 6)
                if !bots.needsYou.isEmpty {
                    PaneSectionTitle(text: L("bots.needsYou"), count: bots.needsYou.count, icon: "hand.raised.fill",
                                     tint: theme.pillWaitFg, theme: theme)
                    ForEach(bots.needsYou.prefix(5), id: \.id) { item in
                        row(title: item.title, subtitle: "\(item.bot) · \(item.question ?? "")", selected: bots.selectedItem == item.id)
                            .onTapGesture { bots.selection = item.bot; bots.selectedItem = item.id }
                    }
                    if bots.needsYou.count > 5 {
                        Text(L("bots.needsYou.more", bots.needsYou.count - 5)).uiFont(size: 11).foregroundStyle(theme.fg3)
                            .padding(.horizontal, 10)
                    }
                    theme.line.frame(height: 1).padding(.vertical, 6)
                }
                PaneSectionTitle(text: L("bots.list"), count: bots.bots.count, icon: "person.crop.circle.badge.checkmark",
                                 tint: theme.fg3, theme: theme)
                ForEach(bots.bots) { s in
                    row(title: s.home.config.title, subtitle: BotsSummaryText.line(s), selected: bots.selection == s.id && bots.selectedItem == nil,
                        badge: s.needsYou)
                        .onTapGesture { bots.selection = s.id; bots.selectedItem = nil }
                }
                ForEach(bots.broken, id: \.self) { b in
                    Text(b).uiFont(size: 11).foregroundStyle(.red).padding(.horizontal, 10).lineLimit(3)
                }
                if bots.bots.isEmpty && bots.broken.isEmpty {
                    Text(L("bots.empty")).uiFont(size: 12).foregroundStyle(theme.fg3).padding(.vertical, 16).padding(.horizontal, 10)
                        .textSelection(.enabled)
                }
            }
            .padding(12)
        }
    }

    private var boardLine: String {
        var parts: [String] = []
        let you = bots.needsYou.count + bots.bots.map(\.replyYou).reduce(0, +)
        if you > 0 { parts.append(L("board.count.you", you)) }
        let open = bots.bots.map(\.open).reduce(0, +), waiting = bots.bots.map(\.waiting).reduce(0, +)
        if open > 0 { parts.append(L("bots.count.open", open)) }
        if waiting > 0 { parts.append(L("bots.count.waiting", waiting)) }
        return parts.isEmpty ? L("bots.count.idle") : parts.joined(separator: " · ")
    }

    private func row(title: String, subtitle: String, selected: Bool, badge: Int = 0) -> some View {
        HStack(spacing: 6) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).uiFont(size: 12.5, weight: .semibold).foregroundStyle(theme.fg1).lineLimit(1)
                Text(subtitle).uiFont(size: 11).foregroundStyle(theme.fg3).lineLimit(1)
            }
            Spacer(minLength: 0)
            if badge > 0 {
                Text("\(badge)").uiFont(size: 10.5, weight: .bold, monospacedDigit: true).foregroundStyle(theme.pillWaitFg)
                    .padding(.horizontal, 6).background(Capsule().fill(theme.pillWaitBg))
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 7).fill(selected ? theme.sel : Color.clear))
        .contentShape(Rectangle())
    }
}

enum BotsSummaryText {
    static func line(_ s: BotsModel.Summary) -> String {
        var parts: [String] = []
        if s.needsYou > 0 { parts.append(L("bots.count.needsYou", s.needsYou)) }
        if s.replyYou > 0 { parts.append(L("bots.count.replyYou", s.replyYou)) }
        if s.open > 0 { parts.append(L("bots.count.open", s.open)) }
        if s.waiting > 0 { parts.append(L("bots.count.waiting", s.waiting)) }
        if parts.isEmpty { parts.append(L("bots.count.idle")) }
        if let run = s.lastRun { parts.append(RelativeTime.short(from: run.startedAt, now: Date())) }
        return parts.joined(separator: " · ")
    }
}

/// 中间：选中机器人的主页。
private struct BotHomeColumn: View {
    @ObservedObject var bots: BotsModel
    let theme: Theme

    var body: some View {
        if bots.showingBoard {
            ItemsBoardColumn(bots: bots, theme: theme)
        } else if let s = bots.bots.first(where: { $0.id == bots.selection }) {
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(s.home.config.title).uiFont(size: 15, weight: .semibold).foregroundStyle(theme.fg1)
                        Text(BotsSummaryText.line(s)).uiFont(size: 11.5).foregroundStyle(theme.fg3)
                    }
                    Spacer()
                    Picker("", selection: $bots.showingHistory) {
                        Text(L("bots.tab.current")).tag(false)
                        Text(L("bots.tab.history")).tag(true)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .fixedSize()
                    Button(L("bots.chat.new")) { bots.newChat(s.home) }
                    Button(L("bots.openFolder")) { bots.openFolder(s.home) }
                }
                .padding(.horizontal, 16)
                .padding(.top, 16)
                modeSwitch(s)
                    .padding(.horizontal, 16)
                    .padding(.top, 8)
                    .padding(.bottom, 12)
                theme.line.frame(height: 1)
                if bots.showingHistory {
                    historyList
                } else {
                    currentList
                }
            }
        } else {
            Text(L("bots.placeholder")).uiFont(size: 13).foregroundStyle(theme.fg3)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    /// 模式开关：辅助 / 自动，下面一行写为什么是现在这个模式。切了以后一直这样，直到再切或点「恢复默认」。
    private func modeSwitch(_ s: BotsModel.Summary) -> some View {
        HStack(spacing: 10) {
            Picker("", selection: Binding(get: { s.mode }, set: { bots.setMode(s.id, $0) })) {
                Text(L("bots.mode.assist")).tag(BotMode.assist)
                Text(L("bots.mode.auto")).tag(BotMode.auto)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            HStack(spacing: 6) {
                Text(s.modeWhy).uiFont(size: 11).foregroundStyle(theme.fg3).lineLimit(1)
                if s.modeManual {
                    Button(L("bots.mode.reset")) { bots.setMode(s.id, nil) }
                        .buttonStyle(.plain).uiFont(size: 11).foregroundStyle(theme.action)
                }
            }
            Spacer(minLength: 0)
        }
        .help(L("bots.mode.help"))
    }

    /// 全部历史：搜索框 + 列表（状态写在每行前面）+ 加载更早的。
    private var historyList: some View {
        VStack(alignment: .leading, spacing: 0) {
            TextField(L("bots.history.searchPlaceholder"), text: $bots.historyQuery)
                .textFieldStyle(.roundedBorder)
                .onSubmit { bots.searchHistory() }
                .onChange(of: bots.historyQuery) { _, _ in bots.searchHistory() }
                .padding(.horizontal, 16).padding(.vertical, 10)
            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(bots.historyItems, id: \.id) { item in itemRow(item, showStatus: true) }
                    if bots.historyItems.isEmpty {
                        Text(bots.historyQuery.isEmpty ? L("bots.home.empty") : L("bots.history.noMatch"))
                            .uiFont(size: 12).foregroundStyle(theme.fg3).padding(.vertical, 20)
                    }
                    if bots.historyHasMore {
                        Button(L("bots.history.more")) { bots.searchHistory(more: true) }.padding(.top, 8)
                    }
                }
                .padding(.horizontal, 16).padding(.bottom, 16)
            }
        }
    }

    private var currentList: some View {
        Group {
                ScrollView {
                    // 单子最多两百来条，用普通 VStack（LazyVStack 在屏幕外渲染时会漏掉末尾几行）。
                    VStack(alignment: .leading, spacing: 4) {
                        section(L("bots.section.needsYou"), "hand.raised", bots.items.filter { $0.status == .needsYou })
                        section(L("bots.section.open"), "circle", bots.items.filter { $0.status == .open })
                        section(L("bots.section.waiting"), "hourglass", bots.items.filter { $0.status == .waiting })
                        section(L("bots.section.closed"), "checkmark.circle", bots.items.filter { $0.status.isClosed })
                        if !bots.runs.isEmpty {
                            PaneSectionTitle(text: L("bots.section.runs"), count: bots.runs.count, icon: "play.circle", tint: theme.fg3, theme: theme)
                                .padding(.top, 10)
                            ForEach(bots.runs, id: \.id) { run in
                                Text(runLine(run)).uiFont(size: 11.5).foregroundStyle(theme.fg2).lineLimit(2)
                                    .padding(.horizontal, 10).padding(.vertical, 2)
                            }
                        }
                        if !bots.conversations.isEmpty, let home = bots.bots.first(where: { $0.id == bots.selection })?.home {
                            PaneSectionTitle(text: L("bots.section.conversations"), count: bots.conversations.count, icon: "bubble.left.and.bubble.right",
                                             tint: theme.fg3, theme: theme)
                                .padding(.top, 10)
                            ForEach(bots.conversations, id: \.key) { c in
                                HStack(spacing: 8) {
                                    Text(bots.conversationLabel(c.key)).uiFont(size: 11.5).foregroundStyle(theme.fg1).lineLimit(1)
                                    Spacer(minLength: 4)
                                    if let at = c.lastRunAt {
                                        Text(RelativeTime.short(from: at, now: Date())).uiFont(size: 10.5).foregroundStyle(theme.fg3)
                                    }
                                    Button(L("bots.conv.open")) { bots.openConversation(home, c) }
                                        .controlSize(.small)
                                        .help(L("bots.conv.open.help"))
                                }
                                .padding(.horizontal, 10).padding(.vertical, 2)
                            }
                        }
                        if bots.items.isEmpty && bots.runs.isEmpty {
                            Text(L("bots.home.empty")).uiFont(size: 12).foregroundStyle(theme.fg3).padding(.vertical, 20)
                        }
                    }
                    .padding(16)
                }
        }
    }

    @ViewBuilder
    private func section(_ title: String, _ icon: String, _ items: [BotItem]) -> some View {
        if !items.isEmpty {
            PaneSectionTitle(text: title, count: items.count, icon: icon, tint: theme.fg3, theme: theme)
                .padding(.top, 6)
            ForEach(items, id: \.id) { item in itemRow(item, showStatus: false) }
        }
    }

    private func itemRow(_ item: BotItem, showStatus: Bool) -> some View {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text("#\(item.id)").uiFont(size: 11, monospacedDigit: true).foregroundStyle(theme.fg3)
                        if showStatus {
                            Text(BotDetailColumnStatus.text(item.status)).uiFont(size: 10, weight: .semibold).foregroundStyle(theme.fg2)
                                .padding(.horizontal, 5).background(Capsule().fill(theme.chip))
                        }
                        Text(item.title).uiFont(size: 12.5).foregroundStyle(theme.fg1).lineLimit(2)
                        if item.tags.contains("做了承诺") || item.tags.contains("未登记承诺") {
                            Text(L("bots.item.unlogged")).uiFont(size: 10, weight: .semibold).foregroundStyle(theme.pillWaitFg)
                                .padding(.horizontal, 5).background(Capsule().fill(theme.pillWaitBg))
                        }
                    }
                    if let note = note(item) {
                        Text(note).uiFont(size: 11).foregroundStyle(theme.fg3).lineLimit(2)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 7).fill(bots.selectedItem == item.id ? theme.sel : Color.clear))
                .contentShape(Rectangle())
                .onTapGesture { bots.selectedItem = item.id }
    }

    private func note(_ item: BotItem) -> String? {
        switch item.status {
        case .waiting: return item.waitReason.map { L("bots.item.waitingFor", $0) }
        case .needsYou: return item.question
        default:
            return [item.doneMeans.map { L("bots.item.doneMeans", $0) }, RelativeTime.short(from: item.touchedAt, now: Date())]
                .compactMap { $0 }.joined(separator: " · ")
        }
    }

    private func runLine(_ run: BotRun) -> String {
        var line = "\(RelativeTime.short(from: run.startedAt, now: Date())) · \(run.conversation) · \(run.status)"
        if let end = run.endedAt { line += " · \(Int(end.timeIntervalSince(run.startedAt)))s" }
        if let summary = run.summary, !summary.isEmpty { line += " · \(summary)" }
        return line
    }
}

/// 右边：选中的单，或机器人的资料。
private struct BotDetailColumn: View {
    @ObservedObject var bots: BotsModel
    let theme: Theme
    @State private var draft = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let error = bots.lastError {
                Text(error).uiFont(size: 11.5).foregroundStyle(.red).padding(12).textSelection(.enabled)
                theme.line.frame(height: 1)
            }
            if let id = bots.selectedItem, let item = bots.item(id) {
                itemDetail(item)
            } else if let s = bots.bots.first(where: { $0.id == bots.selection }) {
                botInfo(s.home)
            } else {
                Spacer()
            }
        }
    }

    private func itemDetail(_ item: BotItem) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    Text("#\(item.id) · \(BotDetailColumnStatus.text(item.status))").uiFont(size: 11.5, weight: .semibold).foregroundStyle(theme.fg3)
                    Text(item.title).uiFont(size: 14, weight: .semibold).foregroundStyle(theme.fg1).textSelection(.enabled)
                    if let q = item.question, item.status == .needsYou { field(L("bots.item.question"), q) }
                    if let d = item.doneMeans { field(L("bots.item.doneMeansLabel"), d) }
                    if let r = item.waitReason, item.status == .waiting { field(L("bots.item.waitingLabel"), r) }
                    if let due = item.dueAt { field(L("bots.item.due"), due.formatted(date: .abbreviated, time: .shortened)) }
                    if item.status == .needsYou, BotsModel.askedInSlack(item), let url = item.source.url {
                        Button(L("board.replyInSlack")) { bots.openURL(url) }
                    }
                    sourceView(item.source)
                    if bots.itemThread.count > 1 {
                        Text(L("board.sameThread")).uiFont(size: 11.5, weight: .semibold).foregroundStyle(theme.fg2).padding(.top, 6)
                        ForEach(bots.itemThread, id: \.item.id) { e in
                            HStack(spacing: 6) {
                                BoardStatusPill(item: e.item, theme: theme)
                                Text("#\(e.item.id) \(e.item.title)").uiFont(size: 11.5, weight: e.item.id == item.id ? .semibold : .regular)
                                    .foregroundStyle(theme.fg1).lineLimit(1)
                                Spacer(minLength: 0)
                                Text(e.item.assignee ?? e.item.bot).uiFont(size: 10.5).foregroundStyle(theme.fg3)
                            }
                            .padding(.leading, CGFloat(e.depth) * 12)
                            .contentShape(Rectangle())
                            .onTapGesture { bots.selectedItem = e.item.id }
                        }
                    }
                    if !item.links.isEmpty {
                        field(L("bots.item.links"), item.links.map { "\($0.kind) \($0.value)\($0.state.map { "（\($0)）" } ?? "")" }.joined(separator: "\n"))
                    }
                    if !bots.itemComments.isEmpty {
                        Text(L("bots.item.comments")).uiFont(size: 11.5, weight: .semibold).foregroundStyle(theme.fg2).padding(.top, 6)
                        ForEach(bots.itemComments, id: \.id) { c in
                            VStack(alignment: .leading, spacing: 2) {
                                Text("\(c.author == "owner" ? L("bots.owner") : c.author) · \(RelativeTime.short(from: c.at, now: Date()))")
                                    .uiFont(size: 10.5).foregroundStyle(theme.fg3)
                                Text(c.text).uiFont(size: 12).foregroundStyle(theme.fg1).textSelection(.enabled)
                            }
                            .padding(8).frame(maxWidth: .infinity, alignment: .leading)
                            .background(RoundedRectangle(cornerRadius: 6).fill(theme.chip))
                        }
                    }
                    if !bots.itemEvents.isEmpty {
                        Text(L("bots.item.events")).uiFont(size: 11.5, weight: .semibold).foregroundStyle(theme.fg2).padding(.top, 6)
                        ForEach(bots.itemEvents, id: \.id) { e in
                            Text("\(RelativeTime.short(from: e.at, now: Date())) · \(e.actor == "owner" ? L("bots.owner") : e.actor) · \(e.action)\(e.detail.map { "：\($0)" } ?? "")")
                                .uiFont(size: 11).foregroundStyle(theme.fg3).textSelection(.enabled)
                        }
                    }
                }
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            if !item.status.isClosed {
                theme.line.frame(height: 1)
                VStack(alignment: .leading, spacing: 8) {
                    TextField(item.status == .needsYou ? L("bots.item.answerPlaceholder") : L("bots.item.commentPlaceholder"),
                              text: $draft, axis: .vertical)
                        .lineLimit(1...5)
                        .textFieldStyle(.roundedBorder)
                    HStack {
                        Button(item.status == .needsYou ? L("bots.item.answer") : L("bots.item.comment")) {
                            if item.status == .needsYou { bots.answer(item.id, text: draft) } else { bots.comment(item.id, text: draft) }
                            draft = ""
                        }
                        .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        Spacer()
                        Button(L("bots.item.markDone")) { bots.close(item.id, done: true) }
                        Button(L("bots.item.cancel")) { bots.close(item.id, done: false) }
                    }
                }
                .padding(12)
            }
        }
    }

    @ViewBuilder
    private func sourceView(_ source: BotItem.Source) -> some View {
        let text = [source.kind, source.conversation, source.from].compactMap { $0 }.joined(separator: " · ")
        VStack(alignment: .leading, spacing: 2) {
            Text(L("bots.item.source")).uiFont(size: 11, weight: .semibold).foregroundStyle(theme.fg3)
            Text(text).uiFont(size: 12).foregroundStyle(theme.fg1).textSelection(.enabled)
            if let raw = source.url, let url = URL(string: raw) {
                Link(raw, destination: url).uiFont(size: 11.5).lineLimit(1)
            }
        }
    }

    private func field(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label).uiFont(size: 11, weight: .semibold).foregroundStyle(theme.fg3)
            Text(value).uiFont(size: 12).foregroundStyle(theme.fg1).textSelection(.enabled)
        }
    }

    private func botInfo(_ home: BotHome) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                fileBlock(L("bots.info.soul"), home.soul(), url: home.soulURL, lines: 30)
                fileBlock(L("bots.info.memory"), home.memory(), url: home.memoryURL, lines: 40)
                VStack(alignment: .leading, spacing: 2) {
                    Text(L("bots.info.config")).uiFont(size: 11.5, weight: .semibold).foregroundStyle(theme.fg2)
                    Text(configSummary(home.config)).uiFont(size: 11.5).foregroundStyle(theme.fg1).textSelection(.enabled)
                    Button(L("bots.info.editConfig")) { bots.openFile(home.configURL) }.controlSize(.small)
                }
                if !home.config.services.isEmpty {
                    servicesBlock(home)
                }
                if !bots.history.isEmpty {
                    Text(L("bots.history")).uiFont(size: 11.5, weight: .semibold).foregroundStyle(theme.fg2).padding(.top, 4)
                    ForEach(Array(bots.history.enumerated()), id: \.element.id) { index, c in
                        HStack(alignment: .top, spacing: 6) {
                            VStack(alignment: .leading, spacing: 1) {
                                Text("\(c.date) · \(c.subject)").uiFont(size: 11.5).foregroundStyle(theme.fg1).lineLimit(2)
                                Text(c.files).uiFont(size: 10.5).foregroundStyle(theme.fg3).lineLimit(2)
                            }
                            Spacer(minLength: 0)
                            // 最早那次是建立机器人，不能撤。
                            if index < bots.history.count - 1 {
                                Button(L("bots.history.revert")) { bots.revert(c, in: home) }.controlSize(.small)
                            }
                        }
                    }
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func fileBlock(_ title: String, _ text: String, url: URL, lines: Int) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title).uiFont(size: 11.5, weight: .semibold).foregroundStyle(theme.fg2)
                Spacer()
                Button(L("bots.info.edit")) { bots.openFile(url) }.controlSize(.small)
            }
            let body = text.trimmingCharacters(in: .whitespacesAndNewlines)
            Text(body.isEmpty ? L("bots.info.emptyFile") : body.components(separatedBy: "\n").prefix(lines).joined(separator: "\n"))
                .uiFont(size: 11.5).foregroundStyle(body.isEmpty ? theme.fg3 : theme.fg1).textSelection(.enabled)
                .padding(8).frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 6).fill(theme.chip))
        }
    }

    /// 后台任务：每项的安排和状态，可重启；「按配置更新」把 bot.toml 的 [[service]] 装到系统里。
    private func servicesBlock(_ home: BotHome) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(L("bots.services.title")).uiFont(size: 11.5, weight: .semibold).foregroundStyle(theme.fg2)
                Spacer()
                Button(L("bots.services.sync")) { bots.syncServices(home) }.controlSize(.small)
                    .help(L("bots.services.sync.help"))
            }
            ForEach(bots.services, id: \.service) { st in
                HStack(spacing: 6) {
                    Circle().fill(st.pid != nil ? theme.dot : (st.loaded ? theme.fg3 : theme.pillWaitBg)).frame(width: 7, height: 7)
                    Text(st.service).uiFont(size: 11.5, weight: .medium).foregroundStyle(theme.fg1)
                    Text("\(st.schedule) · \(st.text)").uiFont(size: 11).foregroundStyle(theme.fg3).lineLimit(1)
                    Spacer(minLength: 0)
                    if st.loaded {
                        Button(L("bots.services.restart")) { bots.restartService(home, st.service) }.controlSize(.small)
                    }
                }
            }
            if let msg = bots.serviceMessage {
                Text(msg).uiFont(size: 10.5).foregroundStyle(theme.fg3).textSelection(.enabled)
            }
        }
        .padding(.top, 4)
    }

    private func configSummary(_ c: BotConfig) -> String {
        var lines: [String] = []
        lines.append(L("bots.info.audience", c.audience == .external ? L("bots.audience.external") : L("bots.audience.local")))
        lines.append(L("bots.info.mode", c.defaultMode == .auto ? L("bots.mode.auto") : L("bots.mode.assist"),
                       c.autoWindows.isEmpty ? "" : L("bots.info.autoWindows", c.autoWindows.map(\.text).joined(separator: "、"))))
        lines.append(L("bots.info.model", c.model ?? L("bots.info.default")))
        lines.append(L("bots.info.whoCanAsk", c.anyoneCanAsk ? L("bots.info.everyone") : (c.whoCanAsk.isEmpty ? L("bots.info.ownerOnly") : c.whoCanAsk.joined(separator: "、"))))
        lines.append(L("bots.info.budget", c.wakesPerHour, c.concurrent, c.maxMinutes))
        if !c.skills.isEmpty { lines.append(L("bots.info.skills", c.skills.joined(separator: "、"))) }
        lines.append(L("bots.info.permissions", c.allow.count, c.deny.count))
        if let mcp = c.mcp { lines.append(L("bots.info.mcp", mcp.joined(separator: "、"))) }
        lines.append(L("bots.info.wake", c.wakeCommand ?? L("bots.info.none")))
        return lines.joined(separator: "\n")
    }
}

/// 侧栏里的机器人条：每个机器人一行（名字、等你几件 / 进行中几件），点开机器人窗口。没有机器人时不显示。
struct BotsSidebarStrip: View {
    @ObservedObject var bots: BotsModel
    let theme: Theme

    var body: some View {
        if !bots.bots.isEmpty {
            VStack(alignment: .leading, spacing: 2) {
                theme.line.frame(height: 1)
                PaneSectionTitle(text: L("bots.title"), count: 0, icon: "person.crop.circle.badge.checkmark",
                                 tint: theme.fg3, theme: theme)
                    .padding(.horizontal, 12).padding(.top, 4)
                ForEach(bots.bots) { s in
                    HStack(spacing: 6) {
                        Text(s.home.config.title).uiFont(size: 12).foregroundStyle(theme.fg1).lineLimit(1)
                        Spacer(minLength: 4)
                        if s.needsYou > 0 {
                            Text(L("bots.count.needsYou", s.needsYou)).uiFont(size: 10.5, weight: .semibold).foregroundStyle(theme.pillWaitFg)
                                .padding(.horizontal, 6).background(Capsule().fill(theme.pillWaitBg)).fixedSize()
                        } else {
                            Text(s.open + s.waiting > 0 ? L("bots.count.open", s.open + s.waiting) : L("bots.count.idle"))
                                .uiFont(size: 10.5).foregroundStyle(theme.fg3).lineLimit(1)
                        }
                    }
                    .padding(.horizontal, 22).padding(.vertical, 3)
                    .contentShape(Rectangle())
                    .onTapGesture { bots.showWindow(select: s.id) }
                    .help(L("bots.strip.help"))
                }
            }
            .padding(.bottom, 4)
        }
    }
}

struct BotsToolbarButton: View {
    @ObservedObject var bots: BotsModel

    var body: some View {
        Button { bots.showWindow() } label: {
            Image(systemName: "person.crop.circle.badge.checkmark")
                .overlay(alignment: .topTrailing) {
                    if bots.totalNeedsYou > 0 {
                        Text("\(min(bots.totalNeedsYou, 99))")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 4)
                            .background(Capsule().fill(Color.orange))
                            .offset(x: 8, y: -6)
                    }
                }
        }
        .help(L("bots.toolbar.help"))
    }
}

enum BotDetailColumnStatus {
    static func text(_ status: BotItem.Status) -> String {
        switch status {
        case .open: return L("bots.section.open")
        case .waiting: return L("bots.section.waiting")
        case .needsYou: return L("bots.section.needsYou")
        case .done: return L("bots.status.done")
        case .canceled: return L("bots.status.canceled")
        }
    }
}
