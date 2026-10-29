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
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject private var themes = ThemeStore.shared

    private var searching: Bool { !inbox.query.trimmingCharacters(in: .whitespaces).isEmpty }

    private var visibleItems: [InboxItem] {
        if searching { return inbox.searchResults }
        return inbox.items.filter { item in
            guard inbox.origin == nil || Inbox.origin(item) == inbox.origin else { return false }
            switch inbox.filter {
            case .attention: return Inbox.needsAttention(item.status)
            case .replied: return item.status == .replied
            case .skipped: return item.status == .skipped || item.status == .done
            case .all: return true
            }
        }
    }

    var body: some View {
        let theme = themes.theme(for: colorScheme)
        HStack(spacing: 0) {
            list(theme)
                .frame(width: 340)
                .background(theme.side)
            theme.line.frame(width: 1)
            detail(theme)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(theme.main)
        }
    }

    // MARK: 列表

    private func list(_ theme: Theme) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            TextField(L("inbox.search.placeholder"), text: $inbox.query)
                .textFieldStyle(.roundedBorder)
            if searching {
                Text(L("inbox.search.count", inbox.searchResults.count)).uiFont(size: 11.5).foregroundStyle(theme.fg3)
            }
            Picker("", selection: $inbox.filter) {
                Text(L("inbox.filter.attention", inbox.attentionCount + waitingRows.count)).tag(InboxModel.Filter.attention)
                Text(L("inbox.filter.replied")).tag(InboxModel.Filter.replied)
                Text(L("inbox.filter.skipped")).tag(InboxModel.Filter.skipped)
                Text(L("inbox.filter.all")).tag(InboxModel.Filter.all)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .disabled(searching)
            if inbox.origins.count > 1, !searching {
                Picker(L("inbox.source"), selection: $inbox.origin) {
                    Text(L("inbox.source.all")).tag(String?.none)
                    ForEach(inbox.origins, id: \.self) { Text($0).tag(String?.some($0)) }
                }
                .fixedSize()
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    if inbox.filter == .attention, !searching {
                        ForEach(waitingRows) { row in
                            InboxSessionRow(row: row, selected: inbox.selection == "session:\(row.id)", theme: theme)
                                .onTapGesture { inbox.selection = "session:\(row.id)" }
                        }
                    }
                    ForEach(visibleItems) { item in
                        InboxItemRow(item: item, selected: inbox.selection == item.id, theme: theme)
                            .onTapGesture { inbox.selection = item.id }
                            .contextMenu {
                                Button(L("inbox.action.delete"), role: .destructive) { inbox.delete(item) }
                            }
                    }
                    if visibleItems.isEmpty && (searching || inbox.filter != .attention || waitingRows.isEmpty) {
                        Text(searching ? L("inbox.search.none") : inbox.filter == .attention ? L("inbox.empty.attention") : L("inbox.empty"))
                            .uiFont(size: 12)
                            .foregroundStyle(theme.fg3)
                            .padding(.vertical, 20)
                            .frame(maxWidth: .infinity)
                    }
                }
            }
        }
        .padding(12)
    }

    // MARK: 详情

    @ViewBuilder
    private func detail(_ theme: Theme) -> some View {
        if let selection = inbox.selection, selection.hasPrefix("session:"),
           let row = waitingRows.first(where: { "session:\($0.id)" == selection }) {
            VStack(alignment: .leading, spacing: 12) {
                Text(row.displayName).uiFont(size: 16, weight: .semibold).foregroundStyle(theme.fg1)
                Text(L("inbox.session.waiting", row.groupTitle)).uiFont(size: 12).foregroundStyle(theme.fg2)
                if case .waiting(let reason?) = row.session.status {
                    Text(reason).uiFont(size: 12.5).foregroundStyle(theme.fg1).textSelection(.enabled)
                }
                Button(L("inbox.action.goToSession")) { openSession(row) }
                Spacer()
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
        } else if let item = inbox.items.first(where: { $0.id == inbox.selection })
                    ?? inbox.searchResults.first(where: { $0.id == inbox.selection }) {
            InboxDetail(item: item, inbox: inbox, theme: theme)
                .id(item.id + item.updatedAt.description)
        } else {
            Text(L("inbox.placeholder"))
                .uiFont(size: 13)
                .foregroundStyle(theme.fg3)
        }
    }
}

/// 收件箱窗口的内容：观察 AppModel，把等批准的会话交给 InboxView。
struct InboxWindowContent: View {
    @ObservedObject var inbox: InboxModel
    @ObservedObject var model: AppModel

    var body: some View {
        InboxView(inbox: inbox, waitingRows: model.groups.flatMap(\.rows).filter { $0.session.status.isWaiting }) { row in
            model.revealMainWindow?()
            model.activateRevealing(row)
        }
    }
}

/// 一条的详情。拟回复框按这一条初始化（换一条或它被更新时重建）。
private struct InboxDetail: View {
    let item: InboxItem
    @ObservedObject var inbox: InboxModel
    let theme: Theme
    @State private var reply: String
    @State private var instruction = ""

    init(item: InboxItem, inbox: InboxModel, theme: Theme) {
        self.item = item
        self.inbox = inbox
        self.theme = theme
        _reply = State(initialValue: item.reply ?? "")
    }

    private var actionable: Bool { Inbox.needsAttention(item.status) }
    private var canRespond: Bool { inbox.canRespond(item) }
    private var messages: [InboxMessage] { inbox.messages(for: item.id) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text(item.title).uiFont(size: 16, weight: .semibold).foregroundStyle(theme.fg1).textSelection(.enabled)
                    HStack(spacing: 6) {
                        InboxStatusChip(status: item.status, theme: theme)
                        if let platform = item.platform { InboxPlatformBadge(platform: platform, theme: theme) }
                        Text(([Inbox.originDetail(item), item.updatedAt.formatted(date: .abbreviated, time: .shortened)]
                              + (item.platform != nil ? [L("inbox.via", item.source)] : []))
                                .filter { !$0.isEmpty }.joined(separator: " · "))
                            .uiFont(size: 11.5).foregroundStyle(theme.fg3).textSelection(.enabled)
                    }
                    if !item.body.isEmpty {
                        Text(Self.markdown(item.body))
                            .uiFont(size: 12.5)
                            .foregroundStyle(theme.fg1)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    if item.status == .replied, let sent = item.reply {
                        section(L("inbox.reply.sent")) {
                            Text(sent).uiFont(size: 12.5).foregroundStyle(theme.fg1).textSelection(.enabled)
                        }
                    }
                    if !messages.isEmpty || inbox.awaiting[item.id] != nil {
                        conversation
                    }
                    Color.clear.frame(height: 1).id("end")
                }
                .padding(20)
            }
            .onChange(of: messages.count) { _, _ in withAnimation { proxy.scrollTo("end", anchor: .bottom) } }
            .onChange(of: inbox.awaiting[item.id] != nil) { _, _ in withAnimation { proxy.scrollTo("end", anchor: .bottom) } }
            }
            if actionable {
                theme.line.frame(height: 1)
                responder
                    .padding(16)
            }
            if canRespond {
                theme.line.frame(height: 1)
                chatInput
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
            }
            theme.line.frame(height: 1)
            HStack(spacing: 8) {
                if item.link != nil { Button(L("inbox.action.open")) { inbox.open(item) } }
                if item.terminalID != nil { Button(L("inbox.action.goToSession")) { inbox.goToSession(item) } }
                Spacer()
                if actionable {
                    Button(L("inbox.action.markDone")) { inbox.setStatus(item, .done) }
                }
            }
            .padding(12)
        }
    }

    /// 和处理这一条的 agent 的对话：你说的在右，它的回答在左；还在处理时显示进度。
    private var conversation: some View {
        section(L("inbox.chat.title")) {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(messages) { message in
                    let mine = message.role == .you
                    HStack(alignment: .top, spacing: 0) {
                        if mine { Spacer(minLength: 60) }
                        VStack(alignment: .leading, spacing: 3) {
                            Text("\(label(message.role)) · \(message.at.formatted(date: .omitted, time: .shortened))")
                                .uiFont(size: 11, weight: .semibold)
                                .foregroundStyle(message.role == .error ? Color.orange : theme.fg2)
                            Text(Self.markdown(message.text))
                                .uiFont(size: 12.5)
                                .foregroundStyle(theme.fg1)
                                .textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .background(RoundedRectangle(cornerRadius: 8).fill(mine ? theme.sel : theme.side))
                        if !mine { Spacer(minLength: 60) }
                    }
                }
                if let queued = inbox.awaiting[item.id] {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.small)
                        Text(queued ? L("inbox.chat.queued", item.source) : L("inbox.chat.thinking", item.source))
                            .uiFont(size: 12).foregroundStyle(theme.fg2)
                    }
                }
            }
        }
    }

    private func label(_ role: InboxMessage.Role) -> String {
        switch role {
        case .you: return L("inbox.chat.you")
        case .agent: return item.source
        case .error: return L("inbox.chat.error")
        }
    }

    /// 跟它说话：改草稿、补查、问它为什么这么答……（回车发送）。
    private var chatInput: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(L("inbox.chat.with", item.source), systemImage: "bubble.left.and.bubble.right")
                .uiFont(size: 12, weight: .semibold)
                .foregroundStyle(theme.fg2)
            HStack(alignment: .bottom, spacing: 8) {
                TextField(L("inbox.chat.placeholder"), text: $instruction, axis: .vertical)
                    .lineLimit(1...4)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(sendInstruction)
                Button(L("inbox.chat.send"), action: sendInstruction)
                    .disabled(instruction.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
    }

    private func sendInstruction() {
        let words = instruction.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !words.isEmpty else { return }
        inbox.respond(item, .instruct(words))
        instruction = ""
    }

    /// 拟回复（可改）→ 批准并回复 / 不回复。写入它的会话已经关了时只能去原处处理。
    private var responder: some View {
        VStack(alignment: .leading, spacing: 8) {
            if item.taskID == nil, let at = inbox.handedOff[item.id] {
                SettingsNote(text: L("inbox.handedOff", at.formatted(date: .omitted, time: .shortened)))
            }
            if canRespond {
                Text(item.status == .draft ? L("inbox.reply.draft") : L("inbox.reply.yours"))
                    .uiFont(size: 12, weight: .semibold).foregroundStyle(theme.fg2)
                TextEditor(text: $reply)
                    .uiFont(size: 12.5)
                    .frame(height: 84)
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(theme.line))
                HStack(spacing: 8) {
                    let edited = reply != (item.reply ?? "")
                    Button(edited || item.reply == nil ? L("inbox.action.sendEdited") : L("inbox.action.approve")) {
                        inbox.respond(item, .send(reply))
                    }
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(reply.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    Button(L("inbox.action.noReply")) { inbox.setStatus(item, .skipped) }
                }
            } else {
                SettingsNote(text: L("inbox.sessionGone"))
                if let draft = item.reply {
                    section(L("inbox.reply.draft")) {
                        Text(draft).uiFont(size: 12.5).foregroundStyle(theme.fg1).textSelection(.enabled)
                    }
                    Button(L("inbox.action.copy")) {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(draft, forType: .string)
                    }
                }
            }
        }
    }

    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).uiFont(size: 12, weight: .semibold).foregroundStyle(theme.fg2)
            content()
        }
    }

    /// 行内 Markdown（粗体、代码、链接），保留换行。
    static func markdown(_ text: String) -> AttributedString {
        (try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
            ?? AttributedString(text)
    }
}

/// 列表里的一条：状态点、标题、来源（平台标签 + 会话 · 发送人，或写入它的）· 时间、正文第一行。
private struct InboxItemRow: View {
    let item: InboxItem
    let selected: Bool
    let theme: Theme
    @State private var hovering = false

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Circle().fill(InboxStatusChip.color(item.status, theme)).frame(width: 7, height: 7).padding(.top, 5)
            VStack(alignment: .leading, spacing: 2) {
                Text(item.title).uiFont(size: 12.5, weight: Inbox.needsAttention(item.status) ? .semibold : .regular)
                    .foregroundStyle(theme.fg1).lineLimit(1)
                HStack(spacing: 5) {
                    if let platform = item.platform { InboxPlatformBadge(platform: platform, theme: theme, small: true) }
                    Text([Inbox.originDetail(item), RelativeTime.short(from: item.updatedAt, now: Date())]
                            .filter { !$0.isEmpty }.joined(separator: " · "))
                        .uiFont(size: 11).foregroundStyle(theme.fg3).lineLimit(1)
                }
                if let first = item.body.split(separator: "\n").first {
                    Text(String(first)).uiFont(size: 11).foregroundStyle(theme.fg2).lineLimit(1)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(RoundedRectangle(cornerRadius: 7).fill(selected ? theme.sel : hovering ? theme.hover : Color.clear))
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
    }
}

/// 「需要你」里等批准的会话。
private struct InboxSessionRow: View {
    let row: SidebarRow
    let selected: Bool
    let theme: Theme

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Circle().fill(theme.pillWaitBg).frame(width: 7, height: 7).padding(.top, 5)
            VStack(alignment: .leading, spacing: 2) {
                Text(row.displayName).uiFont(size: 12.5, weight: .semibold).foregroundStyle(theme.fg1).lineLimit(1)
                Text(L("inbox.session.row", row.groupTitle)).uiFont(size: 11).foregroundStyle(theme.fg3).lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(RoundedRectangle(cornerRadius: 7).fill(selected ? theme.sel : Color.clear))
        .contentShape(Rectangle())
    }
}

struct InboxStatusChip: View {
    let status: InboxItem.Status
    let theme: Theme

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
        Text(Self.label(status))
            .uiFont(size: 11, weight: .semibold)
            .foregroundStyle(.white)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(Capsule().fill(Self.color(status, theme)))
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
        let size = NSSize(width: 980, height: 640)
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
