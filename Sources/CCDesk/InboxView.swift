import SwiftUI
import AppKit
import CCDeskCore

/// 收件箱窗口（设计 §39）：左边列表（需要你 / 已回复 / 已跳过 / 全部，按来源（平台）筛选；「需要你」里还有等批准的会话），
/// 右边详情（原消息与排查结论、拟回复可改、批准并回复 / 不回复、和处理它的 agent 对话、在原处打开、转到会话）。
struct InboxView: View {
    @ObservedObject var inbox: InboxModel
    /// 等批准的会话（「需要你」里一起列出）。
    let waitingRows: [SidebarRow]
    /// 转到某个会话（主窗口里选中）。
    let openSession: (SidebarRow) -> Void
    /// Slack 实时消息的连接状态（标题旁的小标签）；截图检查界面时没有。
    var slack: SlackListener? = nil
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject private var themes = ThemeStore.shared

    private var searching: Bool { !inbox.query.trimmingCharacters(in: .whitespaces).isEmpty }

    private var visibleItems: [InboxItem] {
        if searching { return inbox.searchResults }
        if inbox.filter == .todo { return InboxTodo.open(inbox.items) }
        return inbox.items.filter { item in
            guard inbox.origin == nil || Inbox.origin(item) == inbox.origin else { return false }
            switch inbox.filter {
            case .attention: return Inbox.needsAttention(item.status)
            case .todo: return item.hasOpenTodo
            case .replied: return item.status == .replied
            case .skipped: return item.status == .skipped || item.status == .done
            case .all: return true
            case .ai: return item.aiLabel != nil
            }
        }
    }

    var body: some View {
        let theme = themes.theme(for: colorScheme)
        HStack(spacing: 0) {
            list(theme)
                .frame(width: 300)
                .background(theme.side)
            theme.line.frame(width: 1)
            detail(theme)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(theme.main)
        }
    }

    // MARK: 列表

    private func list(_ theme: Theme) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(L("inbox.title")).uiFont(size: 20, weight: .bold).foregroundStyle(theme.fg1)
                Spacer(minLength: 0)
                if let slack { SlackLiveChip(slack: slack, theme: theme) }
            }
            .padding(.horizontal, 2)
            .padding(.top, 2)
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").uiFont(size: 12).foregroundStyle(theme.fg3)
                TextField(L("inbox.search.placeholder"), text: $inbox.query)
                    .textFieldStyle(.plain)
                    .uiFont(size: 12.5)
                    .lineLimit(1)
                    // 粘进来的多行文字压成一行，不然搜索框里会叠成两行、上下被切掉。
                    .onChange(of: inbox.query) { value in
                        let flat = value.components(separatedBy: .newlines).joined(separator: " ")
                        if flat != value { inbox.query = flat }
                    }
                if searching {
                    Button { inbox.query = "" } label: {
                        Image(systemName: "xmark.circle.fill").uiFont(size: 12).foregroundStyle(theme.fg3)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(RoundedRectangle(cornerRadius: 9).fill(theme.chip))
            .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(theme.line.opacity(0.6)))
            if searching {
                Text(L("inbox.search.count", inbox.searchResults.count)).uiFont(size: 11.5).foregroundStyle(theme.fg3)
            } else {
                HStack(spacing: 6) {
                  // 标签页多了宽度不够时在这一排里横着滚，不把整个窗口撑宽（12-17 加了「AI」后左右被截过）
                  ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 2) {
                      tab(.attention, L("inbox.filter.attention.name"), count: inbox.attentionCount + waitingRows.count, theme)
                      tab(.todo, L("inbox.filter.todo"), count: inbox.todoCount, theme)
                      tab(.replied, L("inbox.filter.replied"), theme)
                      tab(.ai, L("inbox.filter.ai"), theme).help(L("inbox.filter.ai.help"))
                      tab(.all, L("inbox.filter.all"), theme)
                    }
                    .padding(3)
                  }
                  .background(RoundedRectangle(cornerRadius: 10).fill(theme.chip))
                  .layoutPriority(1)
                    Spacer(minLength: 0)
                    if inbox.origins.count > 1 {
                        Menu {
                            Picker("", selection: $inbox.origin) {
                                Text(L("inbox.source.all")).tag(String?.none)
                                ForEach(inbox.origins, id: \.self) { Text($0).tag(String?.some($0)) }
                            }
                            .pickerStyle(.inline)
                            .labelsHidden()
                        } label: {
                            Image(systemName: inbox.origin == nil ? "line.3.horizontal.decrease.circle" : "line.3.horizontal.decrease.circle.fill")
                                .uiFont(size: 13)
                                .foregroundStyle(inbox.origin == nil ? theme.fg3 : theme.accent)
                        }
                        .menuStyle(.borderlessButton)
                        .menuIndicator(.hidden)
                        .fixedSize()
                        .help(inbox.origin ?? L("inbox.source.all"))
                    }
                }
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 6) {
                    if inbox.filter == .attention, !searching, !waitingRows.isEmpty {
                        sectionTitle(L("inbox.section.sessions"), theme)
                        ForEach(waitingRows) { row in
                            InboxSessionRow(row: row, selected: inbox.selection == "session:\(row.id)", theme: theme)
                                .onTapGesture { inbox.selection = "session:\(row.id)" }
                        }
                    }
                    if inbox.filter == .todo, !searching {
                        ForEach(visibleItems) { item in
                            InboxTodoRow(item: item, selected: inbox.selection == item.id, theme: theme) {
                                inbox.completeTodo(item)
                            }
                            .onTapGesture { inbox.selection = item.id }
                            .contextMenu {
                                Button(L("inbox.todo.clear")) { inbox.clearTodo(item) }
                            }
                        }
                    }
                    ForEach(inbox.filter == .todo && !searching ? [] : InboxDay.sections(visibleItems, now: Date()), id: \.day) { section in
                        sectionTitle(section.day.title, theme)
                        ForEach(section.items) { item in
                            InboxItemRow(item: item, selected: inbox.selection == item.id, theme: theme)
                                .onTapGesture { inbox.selection = item.id }
                                .contextMenu {
                                    Button(L("inbox.action.delete"), role: .destructive) { inbox.delete(item) }
                                }
                        }
                    }
                    if visibleItems.isEmpty && (searching || inbox.filter != .attention || waitingRows.isEmpty) {
                        let done = !searching && (inbox.filter == .attention || inbox.filter == .todo)
                        InboxEmptyState(symbol: searching ? "magnifyingglass" : done ? "checkmark" : "tray",
                                        color: done ? theme.unread : theme.fg3,
                                        title: searching ? L("inbox.search.none") : inbox.filter == .todo ? L("inbox.todo.empty")
                                            : done ? L("inbox.empty.attention") : L("inbox.empty"),
                                        subtitle: inbox.filter == .todo && !searching ? L("inbox.todo.empty.sub")
                                            : done ? L("inbox.empty.attention.sub") : nil, theme: theme, size: 52)
                            .padding(.vertical, 56)
                            .frame(maxWidth: .infinity)
                    }
                }
            }
        }
        .padding(12)
    }

    private func tab(_ filter: InboxModel.Filter, _ title: String, count: Int = 0, _ theme: Theme) -> some View {
        let on = inbox.filter == filter
        return Button { inbox.filter = filter } label: {
            HStack(spacing: 5) {
                Text(title).uiFont(size: 12, weight: on ? .semibold : .regular).foregroundStyle(on ? theme.fg1 : theme.fg2)
                    .lineLimit(1).fixedSize()
                if count > 0 {
                    Text("\(count)").uiFont(size: 10.5, weight: .semibold, monospacedDigit: true).foregroundStyle(.white)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Capsule().fill(theme.pillWaitBg))
                }
            }
            .fixedSize()
            .padding(.horizontal, 7)
            .padding(.vertical, 5)
            .background(RoundedRectangle(cornerRadius: 7).fill(on ? theme.main : Color.clear)
                .shadow(color: on ? Color.black.opacity(0.18) : .clear, radius: 1.5, y: 1))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func sectionTitle(_ text: String, _ theme: Theme) -> some View {
        Text(text).uiFont(size: 11, weight: .semibold).foregroundStyle(theme.fg3)
            .padding(.horizontal, 10)
            .padding(.top, 8)
            .padding(.bottom, 2)
    }

    // MARK: 详情

    @ViewBuilder
    private func detail(_ theme: Theme) -> some View {
        if let selection = inbox.selection, selection.hasPrefix("session:"),
           let row = waitingRows.first(where: { "session:\($0.id)" == selection }) {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 12) {
                    InboxTile(symbol: "terminal.fill", color: theme.pillWaitBg, size: 36)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(row.displayName).uiFont(size: 17, weight: .semibold).foregroundStyle(theme.fg1)
                        Text(L("inbox.session.waiting", row.groupTitle)).uiFont(size: 12).foregroundStyle(theme.fg2)
                    }
                }
                if case .waiting(let reason?) = row.session.status {
                    Text(reason).uiFont(size: 12.5).foregroundStyle(theme.fg1).textSelection(.enabled)
                        .padding(14)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(RoundedRectangle(cornerRadius: 10).fill(theme.side))
                }
                Button(L("inbox.action.goToSession")) { openSession(row) }
                    .buttonStyle(.borderedProminent)
                Spacer()
            }
            .padding(24)
            .frame(maxWidth: .infinity, alignment: .leading)
        } else if let item = inbox.items.first(where: { $0.id == inbox.selection })
                    ?? inbox.searchResults.first(where: { $0.id == inbox.selection }) {
            InboxDetail(item: item, inbox: inbox, theme: theme)
                .id(item.id + item.updatedAt.description)
        } else {
            overview(theme)
        }
    }
}

extension InboxView {
    /// 没选中任何一条时：今天的概况（要你处理的、待审批的、今天已回复的）。
    func overview(_ theme: Theme) -> some View {
        let attention = inbox.attentionCount + waitingRows.count
        let repliedToday = inbox.items.filter { $0.status == .replied && Calendar.current.isDateInToday($0.updatedAt) }.count
        return VStack(spacing: 22) {
            InboxEmptyState(symbol: attention == 0 ? "checkmark" : "tray.full.fill",
                            color: attention == 0 ? theme.unread : theme.pillWaitBg,
                            title: attention == 0 ? L("inbox.overview.clear") : L("inbox.overview.pending", attention),
                            subtitle: L("inbox.placeholder"), theme: theme, size: 72)
            HStack(spacing: 12) {
                InboxStat(value: attention, label: L("inbox.filter.attention.name"), symbol: "bell.fill", color: theme.pillWaitBg, theme: theme)
                InboxStat(value: inbox.todoCount, label: L("inbox.filter.todo"), symbol: "checklist", color: theme.dot, theme: theme)
                InboxStat(value: repliedToday, label: L("inbox.overview.repliedToday"), symbol: "paperplane.fill", color: theme.unread, theme: theme)
            }
        }
        .padding(40)
    }
}

/// 空状态：柔和的彩色圆 + 图标，一句标题、一句说明。
struct InboxEmptyState: View {
    let symbol: String
    let color: Color
    let title: String
    let subtitle: String?
    let theme: Theme
    let size: CGFloat

    var body: some View {
        VStack(spacing: 12) {
            Circle()
                .fill(LinearGradient(colors: [color.opacity(0.30), color.opacity(0.10)], startPoint: .top, endPoint: .bottom))
                .frame(width: size, height: size)
                .overlay(Circle().strokeBorder(color.opacity(0.35), lineWidth: 1))
                .overlay(Image(systemName: symbol).font(.system(size: size * 0.40, weight: .semibold)).foregroundStyle(color))
            VStack(spacing: 4) {
                Text(title).uiFont(size: size > 60 ? 17 : 13, weight: .semibold).foregroundStyle(theme.fg1)
                if let subtitle { Text(subtitle).uiFont(size: 12).foregroundStyle(theme.fg3) }
            }
        }
    }
}

/// 概况里的一个数字卡片。
struct InboxStat: View {
    let value: Int
    let label: String
    let symbol: String
    let color: Color
    let theme: Theme

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Image(systemName: symbol).font(.system(size: 12, weight: .semibold)).foregroundStyle(color)
                .frame(width: 26, height: 26)
                .background(RoundedRectangle(cornerRadius: 7).fill(color.opacity(0.16)))
            Text("\(value)").uiFont(size: 24, weight: .bold, monospacedDigit: true).foregroundStyle(value > 0 ? theme.fg1 : theme.fg3)
            Text(label).uiFont(size: 11.5).foregroundStyle(theme.fg2)
        }
        .padding(14)
        .frame(width: 132, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 12).fill(theme.side))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(theme.line.opacity(0.7)))
    }
}

/// Slack 实时消息的状态小标签（没开启时不显示）。
struct SlackLiveChip: View {
    @ObservedObject var slack: SlackListener
    let theme: Theme

    var body: some View {
        switch slack.state {
        case .off, .notInstalled:
            EmptyView()
        case .connecting:
            chip(L("inbox.live.connecting"), theme.fg3)
        case .online:
            chip(L("inbox.live.online"), theme.unread)
        case .failed(let reason):
            chip(L("inbox.live.failed"), theme.pillWaitBg).help(reason)
        }
    }

    private func chip(_ text: String, _ color: Color) -> some View {
        HStack(spacing: 5) {
            Circle().fill(color).frame(width: 6, height: 6)
            Text(text).uiFont(size: 10.5, weight: .medium).foregroundStyle(theme.fg2)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(Capsule().fill(theme.chip))
        .fixedSize()
    }
}

/// 收件箱窗口的内容：观察 AppModel，把等批准的会话交给 InboxView。
struct InboxWindowContent: View {
    @ObservedObject var inbox: InboxModel
    @ObservedObject var model: AppModel

    var body: some View {
        InboxView(inbox: inbox, waitingRows: model.groups.flatMap(\.rows).filter { $0.session.status.isWaiting },
                  openSession: { row in
                      model.revealMainWindow?()
                      model.activateRevealing(row)
                  }, slack: model.slack)
    }
}

/// 一条的详情（「对话台」）：中间是对话——待办钉在最上面，原消息按时间成串，图片附件显示缩略图；
/// 右边是 AI 助手栏——还没交给 AI 时是「AI 拟回复 / AI 自动回复」两个按钮，交给它以后是会话的状态、拟好的回复、
/// 和它的对话。拟回复框按这一条初始化（换一条或它被更新时重建）。
struct InboxDetail: View {
    let item: InboxItem
    @ObservedObject var inbox: InboxModel
    let theme: Theme
    @State private var reply: String
    @State private var instruction = ""
    @State private var direct = ""
    @State private var sending = false
    @State private var sendError: String?

    init(item: InboxItem, inbox: InboxModel, theme: Theme) {
        self.item = item
        self.inbox = inbox
        self.theme = theme
        _reply = State(initialValue: item.reply ?? "")
    }

    private var actionable: Bool { Inbox.needsAttention(item.status) }
    private var canRespond: Bool { hasAgent && inbox.canRespond(item) }
    /// 有 agent 在处理这一条（会话或定时任务写的）；直接从 Slack 实时消息记进来的没有。
    private var hasAgent: Bool { item.terminalID != nil || item.taskID != nil || inbox.assumeRespondable && item.source != "Slack" }
    private var messages: [InboxMessage] { inbox.messages(for: item.id) }
    /// 处理这一条的会话在侧栏里的那一行（还开着时）。
    private var session: SidebarRow? {
        item.terminalID.flatMap(UUID.init(uuidString:)).flatMap { inbox.model?.row(forTerminal: $0) }
    }

    var body: some View {
        HStack(spacing: 0) {
            thread.frame(maxWidth: .infinity, maxHeight: .infinity)
            theme.line.frame(width: 1)
            assistant.frame(width: 300).frame(maxHeight: .infinity).background(theme.side)
        }
    }

    // MARK: 中间：对话

    private var thread: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                InboxTile(item: item, theme: theme, size: 36)
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.platform != nil ? Self.who(item) : item.title)
                        .uiFont(size: 15, weight: .bold).foregroundStyle(theme.fg1).lineLimit(1)
                    Text(subtitle)
                        .uiFont(size: 11.5).foregroundStyle(theme.fg3).lineLimit(1)
                }
                Spacer(minLength: 8)
                InboxStatusChip(status: item.status, theme: theme)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
            theme.line.frame(height: 1)
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    if item.todo?.isEmpty == false {
                        InboxTodoCard(item: item, inbox: inbox, theme: theme)
                    }
                    let entries = Inbox.threadEntries(item.body)
                    if entries.contains(where: { $0.head != nil }) {
                        ForEach(Array(entries.enumerated()), id: \.offset) { _, entry in
                            if entry.startsDay { InboxDayBreak(day: entry.day, theme: theme) }
                            InboxBubble(entry: entry, mine: entry.mine, theme: theme)
                        }
                    } else {
                        if item.platform == nil || item.title != item.body {
                            Text(item.title).uiFont(size: 15, weight: .semibold).foregroundStyle(theme.fg1).textSelection(.enabled)
                        }
                        if !item.body.isEmpty {
                            Text(Self.markdown(item.body))
                                .uiFont(size: 13)
                                .lineSpacing(3)
                                .foregroundStyle(theme.fg1)
                                .textSelection(.enabled)
                                .padding(14)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(RoundedRectangle(cornerRadius: 12).fill(theme.side))
                                .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(theme.line.opacity(0.7)))
                        }
                    }
                    if item.status == .replied, let sent = item.reply, !sent.isEmpty {
                        InboxBubble(entry: Inbox.ThreadEntry(head: L("inbox.reply.sent"), text: sent, files: []), mine: true, theme: theme)
                    }
                }
                .padding(18)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            theme.line.frame(height: 1)
            if inbox.canReplyDirectly(item) { directReply }
            HStack(spacing: 8) {
                if item.link != nil {
                    Button { inbox.open(item) } label: {
                        Label(item.platform.map { L("inbox.action.openIn", Inbox.platformName($0)) } ?? L("inbox.action.open"),
                              systemImage: "arrow.up.right.square")
                    }
                }
                if item.todo?.isEmpty != false {
                    Button { inbox.setTodo(item, text: item.title, due: nil) } label: { Label(L("inbox.todo.add"), systemImage: "checklist") }
                        .help(L("inbox.todo.add.help"))
                }
                Spacer()
                if actionable {
                    Button { inbox.setStatus(item, .done) } label: { Label(L("inbox.action.markDone"), systemImage: "checkmark") }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
        }
    }

    /// 直接回复：打字、回车，原样发到 Slack（不经过模型）。
    private var directReply: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .bottom, spacing: 8) {
                TextField(L("inbox.direct.placeholder", InboxDetail.who(item)), text: $direct, axis: .vertical)
                    .textFieldStyle(.plain)
                    .uiFont(size: 13)
                    .lineLimit(1...6)
                    .disabled(sending)
                    .onSubmit(sendDirect)
                Button(action: sendDirect) {
                    if sending { ProgressView().controlSize(.small) } else { Image(systemName: "paperplane.fill") }
                }
                .buttonStyle(.plain)
                .foregroundStyle(direct.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? theme.fg3 : theme.accent)
                .disabled(sending || direct.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .help(L("inbox.direct.send"))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(RoundedRectangle(cornerRadius: 9).fill(theme.chip))
            .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(theme.line.opacity(0.6)))
            if let sendError {
                Text(L("inbox.direct.error", sendError)).uiFont(size: 11).foregroundStyle(theme.pillWaitFg).lineLimit(2)
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 10)
    }

    private func sendDirect() {
        let text = direct.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !sending else { return }
        sending = true
        sendError = nil
        inbox.replyDirectly(item, text: text) { failure in
            sending = false
            sendError = failure
            if failure == nil { direct = "" }
        }
    }

    // MARK: 右边：AI 助手

    private var assistant: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(L("inbox.ai.title")).uiFont(size: 11.5, weight: .semibold).foregroundStyle(theme.fg2)
                .padding(.horizontal, 14).padding(.top, 14).padding(.bottom, 10)
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        if hasAgent { handled } else { unhandled }
                        Color.clear.frame(height: 1).id("end")
                    }
                    .padding(.horizontal, 14)
                    .padding(.bottom, 12)
                }
                .onChange(of: messages.count) { _, _ in withAnimation { proxy.scrollTo("end", anchor: .bottom) } }
            }
            if canRespond || (!hasAgent && item.platform != nil) {
                theme.line.frame(height: 1)
                TextField(hasAgent ? L("inbox.chat.placeholder") : L("inbox.ai.tell"), text: $instruction, axis: .vertical)
                    .textFieldStyle(.plain)
                    .uiFont(size: 12.5)
                    .lineLimit(1...4)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .background(RoundedRectangle(cornerRadius: 9).fill(theme.chip))
                    .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(theme.line.opacity(0.6)))
                    .padding(12)
                    .onSubmit(sendInstruction)
            }
        }
    }

    /// 还没交给 AI：两个按钮。
    @ViewBuilder private var unhandled: some View {
        if item.platform != nil {
            Text(L("inbox.ai.intro")).uiFont(size: 12).foregroundStyle(theme.fg3).fixedSize(horizontal: false, vertical: true)
            InboxBigButton(title: L("inbox.action.aiDraft"), subtitle: L("inbox.ai.draft.sub"), symbol: "sparkles",
                           prominent: true, theme: theme) { inbox.askAI(item, .draft) }
            InboxBigButton(title: L("inbox.action.aiAuto"), subtitle: L("inbox.ai.auto.sub"), symbol: "paperplane.fill",
                           prominent: false, theme: theme) { inbox.askAI(item, .autoReply) }
        } else {
            if actionable { SettingsNote(text: L("inbox.sessionGone")) }
            if let draft = item.reply, !draft.isEmpty {
                box(title: L("inbox.reply.draft")) {
                    Text(draft).uiFont(size: 12.5).foregroundStyle(theme.fg1).textSelection(.enabled)
                    Button(L("inbox.action.copy")) {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(draft, forType: .string)
                    }
                }
            }
        }
    }

    /// 已经有 agent 在处理：会话状态、拟回复、对话。
    @ViewBuilder private var handled: some View {
        if item.terminalID != nil {
            box(title: nil) {
                HStack(spacing: 6) {
                    Circle().fill(sessionColor).frame(width: 7, height: 7)
                    Text(sessionText).uiFont(size: 12, weight: .medium).foregroundStyle(theme.fg1)
                        .fixedSize(horizontal: false, vertical: true)
                }
                HStack(spacing: 8) {
                    if let session, session.session.status.isWaiting, let tid = session.session.host.terminalID,
                       let terminal = inbox.model?.pool.terminal(tid) {
                        Button(L("inbox.ai.approve")) { terminal.respondToPermission(approve: true) }.buttonStyle(.borderedProminent)
                        Button(L("inbox.ai.deny")) { terminal.respondToPermission(approve: false) }
                    }
                    if session != nil { Button(L("inbox.action.goToSession")) { inbox.goToSession(item) } }
                }
            }
        }
        if item.taskID == nil, let at = inbox.handedOff[item.id] {
            SettingsNote(text: L("inbox.handedOff", at.formatted(date: .omitted, time: .shortened)))
        }
        if actionable, canRespond {
            VStack(alignment: .leading, spacing: 8) {
                Text(item.status == .draft ? L("inbox.reply.draft") : L("inbox.reply.yours"))
                    .uiFont(size: 12, weight: .semibold).foregroundStyle(theme.fg2)
                TextEditor(text: $reply)
                    .uiFont(size: 13)
                    .scrollContentBackground(.hidden)
                    .padding(6)
                    .frame(minHeight: 96, maxHeight: 220)
                    .background(RoundedRectangle(cornerRadius: 8).fill(theme.main))
                HStack(spacing: 8) {
                    let edited = reply != (item.reply ?? "")
                    Button(edited || item.reply == nil ? L("inbox.action.sendEdited") : L("inbox.action.approve")) {
                        inbox.respond(item, .send(reply))
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(reply.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    Button(L("inbox.action.noReply")) { inbox.setStatus(item, .skipped) }
                }
            }
            .padding(12)
            .background(RoundedRectangle(cornerRadius: 12).fill(theme.main.opacity(0.6)))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(item.status == .draft ? theme.unread.opacity(0.6) : theme.line))
        } else if actionable {
            SettingsNote(text: L("inbox.sessionGone"))
            if let draft = item.reply, !draft.isEmpty {
                box(title: L("inbox.reply.draft")) {
                    Text(draft).uiFont(size: 12.5).foregroundStyle(theme.fg1).textSelection(.enabled)
                    Button(L("inbox.action.copy")) {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(draft, forType: .string)
                    }
                }
            }
        }
        ForEach(messages) { message in
            let mine = message.role == .you
            VStack(alignment: .leading, spacing: 3) {
                Text("\(label(message.role)) · \(message.at.formatted(date: .omitted, time: .shortened))")
                    .uiFont(size: 10.5, weight: .semibold)
                    .foregroundStyle(message.role == .error ? Color.orange : theme.fg3)
                Text(Self.markdown(message.text))
                    .uiFont(size: 12.5)
                    .foregroundStyle(theme.fg1)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 9).fill(mine ? theme.sel : theme.main.opacity(0.6)))
        }
        if let queued = inbox.awaiting[item.id] {
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text(queued ? L("inbox.chat.queued", item.source) : L("inbox.chat.thinking", item.source))
                    .uiFont(size: 12).foregroundStyle(theme.fg2)
            }
        }
    }

    private var sessionText: String {
        guard let session else { return L("inbox.ai.session.gone") }
        switch session.session.status {
        case .working: return L("inbox.ai.session.working")
        case .waiting(let reason): return reason.map { L("inbox.ai.session.waitingFor", $0) } ?? L("inbox.ai.session.waiting")
        case .ended: return L("inbox.ai.session.asleep")
        case .idle, .unknown: return L("inbox.ai.session.idle")
        }
    }

    private var sessionColor: Color {
        guard let session else { return theme.fg3 }
        switch session.session.status {
        case .working: return theme.dot
        case .waiting: return theme.pillWaitBg
        case .idle, .ended, .unknown: return theme.fg3
        }
    }

    private func box<Content: View>(title: String?, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if let title { Text(title).uiFont(size: 12, weight: .semibold).foregroundStyle(theme.fg2) }
            content()
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 12).fill(theme.main.opacity(0.6)))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(theme.line.opacity(0.7)))
    }

    private func label(_ role: InboxMessage.Role) -> String {
        switch role {
        case .you: return L("inbox.chat.you")
        case .agent: return item.source
        case .error: return L("inbox.chat.error")
        }
    }

    /// 输入框回车：有 agent 时是给它的话；还没有时是带着这句交代去拟回复。
    private func sendInstruction() {
        let words = instruction.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !words.isEmpty else { return }
        if hasAgent { inbox.respond(item, .instruct(words)) } else { inbox.askAI(item, .draft, extra: words) }
        instruction = ""
    }

    /// 标题下面那行：平台、（私信 / 群私聊）、时间、由谁整理。
    private var subtitle: String {
        var parts: [String] = [item.platform.map(Inbox.platformName) ?? item.source]
        if item.platform != nil, let conversation = item.conversation, !conversation.hasPrefix("#") { parts.append(conversation) }
        parts.append(item.updatedAt.formatted(date: .abbreviated, time: .shortened))
        if let platform = item.platform, item.source.lowercased() != platform { parts.append(L("inbox.via", item.source)) }
        return parts.filter { !$0.isEmpty }.joined(separator: " · ")
    }

    /// 消息是谁发的：私信只写人名，频道里是「#频道 · 人名」。
    static func who(_ item: InboxItem) -> String {
        if let sender = item.sender, !sender.isEmpty, item.conversation?.hasPrefix("#") != true { return sender }
        return Inbox.originDetail(item)
    }

    /// 行内 Markdown（粗体、代码、链接），保留换行。
    static func markdown(_ text: String) -> AttributedString {
        (try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
            ?? AttributedString(text)
    }
}

/// 对话跨天时的分隔：一条细线，中间是日期（早先没记日期的只有线）。
struct InboxDayBreak: View {
    let day: String?
    let theme: Theme

    private var label: String? {
        guard let parts = day?.split(separator: "-").compactMap({ Int($0) }), parts.count == 2 else { return nil }
        let calendar = Calendar.current
        var components = calendar.dateComponents([.year], from: Date())
        components.month = parts[0]
        components.day = parts[1]
        guard var date = calendar.date(from: components) else { return nil }
        // 日期比今天还晚：是去年的。
        if date > Date().addingTimeInterval(86_400), let earlier = calendar.date(byAdding: .year, value: -1, to: date) { date = earlier }
        if calendar.isDateInToday(date) { return L("inbox.section.today") }
        if calendar.isDateInYesterday(date) { return L("inbox.section.yesterday") }
        return date.formatted(.dateTime.month().day().weekday())
    }

    var body: some View {
        HStack(spacing: 10) {
            theme.line.frame(height: 1)
            if let label {
                Text(label).uiFont(size: 10.5, weight: .medium).foregroundStyle(theme.fg3).fixedSize()
                theme.line.frame(height: 1)
            }
        }
        .padding(.vertical, 4)
    }
}

/// 对话里的一句：时间和名字在上，内容在气泡里；图片附件显示缩略图（点开看原图），其它附件是一个可点的小标签。
struct InboxBubble: View {
    let entry: Inbox.ThreadEntry
    let mine: Bool
    let theme: Theme

    private static let imageTypes: Set<String> = ["png", "jpg", "jpeg", "gif", "heic", "webp", "tiff", "bmp"]

    var body: some View {
        HStack(spacing: 0) {
            if mine { Spacer(minLength: 60) }
            VStack(alignment: .leading, spacing: 4) {
                if let head = entry.head {
                    Text(head).uiFont(size: 10.5, weight: .semibold, monospacedDigit: true).foregroundStyle(theme.fg3)
                }
                if !entry.text.isEmpty {
                    Text(InboxDetail.markdown(entry.text))
                        .uiFont(size: 13)
                        .lineSpacing(2)
                        .foregroundStyle(theme.fg1)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
                ForEach(Array(entry.files.enumerated()), id: \.offset) { _, file in
                    Button { NSWorkspace.shared.open(file.url) } label: {
                        if Self.imageTypes.contains(file.url.pathExtension.lowercased()), let image = NSImage(contentsOf: file.url) {
                            Image(nsImage: image).resizable().aspectRatio(contentMode: .fit)
                                .frame(maxWidth: 260, maxHeight: 180, alignment: .leading)
                                .clipShape(RoundedRectangle(cornerRadius: 8))
                                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(theme.line))
                        } else {
                            Label(file.name, systemImage: "paperclip").uiFont(size: 12).foregroundStyle(theme.fg2)
                                .padding(.horizontal, 8).padding(.vertical, 4)
                                .background(Capsule().fill(theme.chip))
                        }
                    }
                    .buttonStyle(.plain)
                    .help(file.name)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(RoundedRectangle(cornerRadius: 12).fill(mine ? theme.sel : theme.side))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(theme.line.opacity(0.6)))
            if !mine { Spacer(minLength: 60) }
        }
    }
}

/// AI 助手栏里的大按钮：标题 + 一句说明。
struct InboxBigButton: View {
    let title: String
    let subtitle: String
    let symbol: String
    let prominent: Bool
    let theme: Theme
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: symbol).font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(prominent ? theme.chipWorkFg : theme.accent)
                    .frame(width: 18)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).uiFont(size: 13, weight: .semibold).foregroundStyle(prominent ? theme.chipWorkFg : theme.fg1)
                    Text(subtitle).uiFont(size: 11).foregroundStyle(prominent ? theme.chipWorkFg.opacity(0.85) : theme.fg3)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            .padding(12)
            .background(RoundedRectangle(cornerRadius: 11).fill(prominent ? theme.accent : theme.main.opacity(0.6))
                .opacity(hovering ? 0.88 : 1))
            .overlay(RoundedRectangle(cornerRadius: 11).strokeBorder(prominent ? Color.clear : theme.line))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }
}

/// 列表里的一条：消息按「谁 / 哪个会话」显示（第二行是最新一句），其余按标题；下面是状态和待办的小标签。
private struct InboxItemRow: View {
    let item: InboxItem
    let selected: Bool
    let theme: Theme
    @State private var hovering = false

    var body: some View {
        let attention = Inbox.needsAttention(item.status)
        let isMessage = item.platform != nil
        HStack(alignment: .top, spacing: 10) {
            InboxTile(item: item, theme: theme, size: 30)
                .overlay(alignment: .topTrailing) {
                    if attention {
                        Circle().fill(InboxStatusChip.color(item.status, theme)).frame(width: 9, height: 9)
                            .overlay(Circle().strokeBorder(theme.side, lineWidth: 1.5))
                            .offset(x: 3, y: -3)
                    }
                }
                .opacity(attention || item.hasOpenTodo ? 1 : 0.6)
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(isMessage ? InboxDetail.who(item) : item.title)
                        .uiFont(size: 12.5, weight: attention ? .semibold : .regular)
                        .foregroundStyle(attention ? theme.fg1 : theme.fg2).lineLimit(1)
                    Spacer(minLength: 4)
                    Text(RelativeTime.short(from: item.updatedAt, now: Date()))
                        .uiFont(size: 10.5, monospacedDigit: true).foregroundStyle(theme.fg3).fixedSize()
                }
                Text(isMessage ? item.title : Inbox.originDetail(item)).uiFont(size: 11.5).foregroundStyle(theme.fg2).lineLimit(1)
                HStack(spacing: 5) {
                    InboxStatusChip(status: item.status, theme: theme, small: true)
                    if let ai = InboxItem.aiLabelName(item.aiLabel) {
                        Text(ai).uiFont(size: 10, weight: .semibold)
                            .foregroundStyle(item.aiLabel == "needsyou" ? theme.pillWaitBg : theme.fg2)
                            .padding(.horizontal, 6).padding(.vertical, 1)
                            .background(Capsule().fill(theme.chip))
                    }
                    if item.hasOpenTodo {
                        InboxDueChip(label: InboxTodo.dueLabel(item, now: Date()) ?? L("inbox.filter.todo"),
                                     urgent: (InboxTodo.daysLeft(item, now: Date()) ?? 1) <= 0, theme: theme)
                    }
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 9)
        .background(RoundedRectangle(cornerRadius: 10).fill(selected ? theme.sel : hovering ? theme.hover : Color.clear))
        .overlay { if selected { RoundedRectangle(cornerRadius: 10).strokeBorder(theme.selLine, lineWidth: 1) } }
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
    }
}

/// 「需要你」里等批准的会话。
private struct InboxSessionRow: View {
    let row: SidebarRow
    let selected: Bool
    let theme: Theme
    @State private var hovering = false

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            InboxTile(symbol: "terminal.fill", color: theme.pillWaitBg, size: 28)
            VStack(alignment: .leading, spacing: 2) {
                Text(row.displayName).uiFont(size: 12.5, weight: .semibold).foregroundStyle(theme.fg1).lineLimit(1)
                Text(L("inbox.session.row", row.groupTitle)).uiFont(size: 11).foregroundStyle(theme.fg2).lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 10)
        .background(RoundedRectangle(cornerRadius: 11).fill(selected ? theme.sel : hovering ? theme.hover : theme.main.opacity(0.55)))
        .overlay(RoundedRectangle(cornerRadius: 11).strokeBorder(selected ? theme.selLine : theme.line.opacity(0.55), lineWidth: 1))
        .shadow(color: selected ? theme.selShadow : .clear, radius: 2, y: 1)
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
    }
}

/// 「待办」页里的一行：左边的圆圈点一下就是做完；要做的事、期限、是谁在哪儿说的。
private struct InboxTodoRow: View {
    let item: InboxItem
    let selected: Bool
    let theme: Theme
    let complete: () -> Void
    @State private var hovering = false

    var body: some View {
        let days = InboxTodo.daysLeft(item, now: Date())
        HStack(alignment: .top, spacing: 10) {
            Button(action: complete) {
                Image(systemName: hovering ? "checkmark.circle" : "circle")
                    .font(.system(size: 17)).foregroundStyle(hovering ? theme.unread : theme.fg3)
            }
            .buttonStyle(.plain)
            .help(L("inbox.todo.done"))
            VStack(alignment: .leading, spacing: 4) {
                Text(item.todo ?? "").uiFont(size: 12.5, weight: .semibold).foregroundStyle(theme.fg1)
                    .lineLimit(3).fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 6) {
                    if let label = InboxTodo.dueLabel(item, now: Date()) {
                        InboxDueChip(label: label, urgent: (days ?? 1) <= 0, theme: theme)
                    }
                    Text(Inbox.originDetail(item)).uiFont(size: 11).foregroundStyle(theme.fg3).lineLimit(1)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 10)
        .background(RoundedRectangle(cornerRadius: 11).fill(selected ? theme.sel : hovering ? theme.hover : theme.main.opacity(0.55)))
        .overlay(RoundedRectangle(cornerRadius: 11).strokeBorder(selected ? theme.selLine : theme.line.opacity(0.55), lineWidth: 1))
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
    }
}

struct InboxDueChip: View {
    let label: String
    let urgent: Bool
    let theme: Theme

    var body: some View {
        let color = urgent ? theme.pillWaitBg : theme.fg2
        Label(label, systemImage: "calendar")
            .labelStyle(.titleAndIcon)
            .uiFont(size: 10.5, weight: .semibold)
            .foregroundStyle(color)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(Capsule().fill(color.opacity(0.14)))
            .fixedSize()
    }
}

/// 详情里的待办卡片：要做的事可以改，期限可选；做完 / 不是待办。做完后留一行灰字，可以撤销。
struct InboxTodoCard: View {
    let item: InboxItem
    @ObservedObject var inbox: InboxModel
    let theme: Theme
    @State private var text: String
    @State private var hasDue: Bool
    @State private var due: Date

    init(item: InboxItem, inbox: InboxModel, theme: Theme) {
        self.item = item
        self.inbox = inbox
        self.theme = theme
        _text = State(initialValue: item.todo ?? "")
        let date = InboxTodo.date(ofDay: item.todoDue)
        _hasDue = State(initialValue: date != nil)
        _due = State(initialValue: date ?? Date())
    }

    private var done: Bool { !(item.todoDoneAt ?? "").isEmpty }
    private var changed: Bool {
        text != (item.todo ?? "") || (hasDue ? InboxTodo.day(due) : "") != (item.todoDue ?? "")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: done ? "checkmark.circle.fill" : "checklist").foregroundStyle(done ? theme.unread : theme.dot)
                Text(done ? L("inbox.todo.title.done") : L("inbox.todo.title")).uiFont(size: 12, weight: .semibold).foregroundStyle(theme.fg2)
                if !done, let label = InboxTodo.dueLabel(item, now: Date()) {
                    InboxDueChip(label: label, urgent: (InboxTodo.daysLeft(item, now: Date()) ?? 1) <= 0, theme: theme)
                }
                Spacer()
            }
            if done {
                Text(item.todo ?? "").uiFont(size: 13).strikethrough().foregroundStyle(theme.fg3)
                Button(L("inbox.todo.reopen")) { inbox.completeTodo(item, done: false) }
            } else {
                TextField(L("inbox.todo.placeholder"), text: $text, axis: .vertical)
                    .textFieldStyle(.plain)
                    .uiFont(size: 13.5, weight: .medium)
                    .foregroundStyle(theme.fg1)
                    .lineLimit(1...4)
                HStack(spacing: 10) {
                    Toggle(L("inbox.todo.due"), isOn: $hasDue).toggleStyle(.checkbox)
                    if hasDue {
                        DatePicker("", selection: $due, displayedComponents: .date).labelsHidden().fixedSize()
                    }
                    Spacer()
                    if changed {
                        Button(L("inbox.todo.save")) { inbox.setTodo(item, text: text, due: hasDue ? due : nil) }
                            .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                    Button(L("inbox.todo.clear")) { inbox.clearTodo(item) }
                    Button { inbox.completeTodo(item) } label: { Label(L("inbox.todo.done"), systemImage: "checkmark") }
                        .buttonStyle(.borderedProminent)
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 14).fill(theme.dot.opacity(done ? 0.05 : 0.10)))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(theme.dot.opacity(0.35)))
    }
}

/// 来源图标：平台色的圆角方块 + 符号（Slack 是 #，邮件是信封…；agent / 定时任务写的用强调色）。
struct InboxTile: View {
    let symbol: String
    let color: Color
    let size: CGFloat

    init(symbol: String, color: Color, size: CGFloat) {
        self.symbol = symbol
        self.color = color
        self.size = size
    }

    init(item: InboxItem, theme: Theme, size: CGFloat) {
        self.size = size
        if let platform = item.platform {
            color = InboxPlatformBadge.color(platform, theme)
            switch Inbox.normalizedPlatform(platform) ?? platform {
            case "slack": symbol = "number"
            case "email": symbol = "envelope.fill"
            case "github", "gitlab": symbol = "chevron.left.forwardslash.chevron.right"
            default: symbol = "bubble.left.fill"
            }
        } else {
            color = theme.accent
            symbol = item.taskID != nil ? "clock.fill" : "sparkles"
        }
    }

    var body: some View {
        RoundedRectangle(cornerRadius: size * 0.28)
            .fill(color.gradient)
            .frame(width: size, height: size)
            .shadow(color: color.opacity(0.35), radius: size * 0.12, y: size * 0.05)
            .overlay(Image(systemName: symbol).font(.system(size: size * 0.46, weight: .semibold)).foregroundStyle(.white))
    }
}

/// 列表按日期分段：今天 / 昨天 / 更早。
enum InboxDay: Int {
    case today, yesterday, earlier

    var title: String {
        switch self {
        case .today: return L("inbox.section.today")
        case .yesterday: return L("inbox.section.yesterday")
        case .earlier: return L("inbox.section.earlier")
        }
    }

    static func sections(_ items: [InboxItem], now: Date, calendar: Calendar = .current) -> [(day: InboxDay, items: [InboxItem])] {
        var out: [(day: InboxDay, items: [InboxItem])] = []
        for item in items {
            let day: InboxDay = calendar.isDate(item.updatedAt, inSameDayAs: now) ? .today
                : calendar.isDate(item.updatedAt, inSameDayAs: now.addingTimeInterval(-86_400)) ? .yesterday : .earlier
            if let last = out.indices.last, out[last].day == day { out[last].items.append(item) } else { out.append((day, [item])) }
        }
        return out
    }
}

struct InboxStatusChip: View {
    let status: InboxItem.Status
    let theme: Theme
    var small = false

    static func color(_ status: InboxItem.Status, _ theme: Theme) -> Color {
        switch status {
        case .draft: return theme.dot
        case .needsYou: return theme.pillWaitBg
        case .replied: return theme.unread
        case .skipped, .done: return theme.fg3
        }
    }

    static func label(_ status: InboxItem.Status) -> String {
        switch status {
        case .draft: return L("inbox.status.draft")
        case .needsYou: return L("inbox.status.needsYou")
        case .replied: return L("inbox.status.replied")
        case .skipped: return L("inbox.status.skipped")
        case .done: return L("inbox.status.done")
        }
    }

    var body: some View {
        let color = Self.color(status, theme)
        Text(Self.label(status))
            .uiFont(size: small ? 10 : 11, weight: .semibold)
            .foregroundStyle(color)
            .padding(.horizontal, small ? 6 : 8)
            .padding(.vertical, small ? 1 : 3)
            .background(Capsule().fill(color.opacity(0.16)))
            .fixedSize()
    }
}

/// 原消息所在平台的小标签（各平台自己的颜色；认不出的平台用灰色）。
struct InboxPlatformBadge: View {
    let platform: String
    let theme: Theme
    var small = false

    static func color(_ platform: String, _ theme: Theme) -> Color {
        func rgb(_ hex: UInt32) -> Color {
            Color(red: Double(hex >> 16 & 0xFF) / 255, green: Double(hex >> 8 & 0xFF) / 255, blue: Double(hex & 0xFF) / 255)
        }
        switch Inbox.normalizedPlatform(platform) ?? platform {
        case "slack": return rgb(0x7C3085)
        case "wechat": return rgb(0x07A84F)
        case "wecom": return rgb(0x0082EF)
        case "lark": return rgb(0x3370FF)
        case "dingtalk": return rgb(0x1677FF)
        case "email": return rgb(0x5E7183)
        case "github": return rgb(0x57606A)
        case "gitlab": return rgb(0xE24329)
        case "teams": return rgb(0x5B5FC7)
        case "discord": return rgb(0x5865F2)
        case "telegram": return rgb(0x229ED9)
        default: return theme.fg3
        }
    }

    var body: some View {
        Text(Inbox.platformName(platform))
            .uiFont(size: small ? 10 : 11, weight: .semibold)
            .foregroundStyle(.white)
            .padding(.horizontal, small ? 5 : 7)
            .padding(.vertical, small ? 1 : 2)
            .background(Capsule().fill(Self.color(platform, theme)))
            .fixedSize()
    }
}

/// 侧栏工具栏的收件箱按钮：角标是要你出手的条数（待审批、需要你决定、等批准的会话）。
struct InboxToolbarButton: View {
    @ObservedObject var inbox: InboxModel
    @ObservedObject var model: AppModel

    var body: some View {
        let count = inbox.attentionCount + model.groups.flatMap(\.rows).filter { $0.session.status.isWaiting }.count
        Button { inbox.showWindow() } label: {
            Image(systemName: count > 0 ? "tray.full" : "tray")
                .overlay(alignment: .topTrailing) {
                    if count > 0 {
                        Text("\(min(count, 99))")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 4)
                            .background(Capsule().fill(Color.red))
                            .offset(x: 8, y: -6)
                    }
                }
        }
        .help(L("inbox.toolbar.help"))
    }
}

/// `CCDesk --inbox-snapshot <png> [条目 id]`：把收件箱窗口（读本机的收件箱日志）画到图片里后退出，不启动 App；
/// 用来检查界面（设计 §39）。按系统外观（深色 / 浅色）画。
enum InboxSnapshot {
    static func runIfRequested() {
        let args = Array(CommandLine.arguments.dropFirst())
        guard let i = args.firstIndex(of: "--inbox-snapshot"), i + 1 < args.count else { return }
        _ = NSApplication.shared
        let inbox = InboxModel()
        inbox.loadForSnapshot()
        inbox.assumeRespondable = true
        inbox.selection = i + 2 < args.count ? args[i + 2] : inbox.items.first?.id
        let size = NSSize(width: 1120, height: 680)
        let host = NSHostingView(rootView: InboxView(inbox: inbox, waitingRows: [], openSession: { _ in })
            .uiScaleRoot().frame(width: size.width, height: size.height))
        host.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.6))
        guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { exit(1) }
        host.cacheDisplay(in: host.bounds, to: rep)
        guard let png = rep.representation(using: .png, properties: [:]),
              (try? png.write(to: URL(fileURLWithPath: args[i + 1]))) != nil else { exit(1) }
        exit(0)
    }
}
