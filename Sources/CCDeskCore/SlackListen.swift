import Foundation

/// `slackeye listen --mentions-or-dms` 的输出（每行一个 JSON）：别人发来的私信 / @我 的消息，以及以 `_` 开头的控制行。
/// 这里只解析和决定写进收件箱的内容；进程由 App 层托管（SlackListener）。slackeye 是可选的外部工具，没装就不启用。
public enum SlackListen {
    public static let enabledKey = "slackListenEnabled"
    /// 不收机器人发的（发布、审批之类的自动通知），只收人发来的。
    public static let arguments = ["listen", "--mentions-or-dms", "--include-bots=false", "--include-self",
                                   "--types", "message,reaction_removed"]

    /// 带上附件下载目录的参数：消息里的图片 / 文件由 slackeye 下载到那里（Slack 的文件地址要登录态，别处打不开）。
    public static func arguments(downloadDirectory: String) -> [String] {
        arguments + ["--download-dir", downloadDirectory]
    }

    /// 消息里的一个附件；`path` 是下载到本地的位置（太大、已删除、下载失败时没有）。
    public struct File: Equatable, Sendable {
        public var name: String
        public var path: String?
    }

    /// 下载目录里超过 `maxAge` 的文件（启动时清掉，免得一直攒）。
    public static func staleFiles(in directory: String, now: Date = Date(), maxAge: TimeInterval = 30 * 86_400,
                                  fileManager: FileManager = .default) -> [String] {
        ((try? fileManager.contentsOfDirectory(atPath: directory)) ?? []).map { directory + "/" + $0 }.filter { path in
            guard let modified = (try? fileManager.attributesOfItem(atPath: path))?[.modificationDate] as? Date else { return false }
            return now.timeIntervalSince(modified) > maxAge
        }
    }

    public struct Message: Equatable, Sendable {
        public var channel: String
        public var ts: String
        /// 线程根消息的 ts（线程里的回复才有）。
        public var threadTS: String?
        public var user: String
        public var userName: String?
        public var channelName: String?
        public var text: String
        /// 可读的正文（提及、频道、链接已换成名字）；slackeye 查不到名字时没有。
        public var textPlain: String?
        public var isDM: Bool
        public var isMention: Bool
        public var fromSelf: Bool
        public var permalink: String?
        public var files: [File] = []
    }

    public enum Event: Equatable, Sendable {
        /// 连上了（首次或重连），带工作区名（有的话）。
        case connected(workspace: String?)
        /// 凭据失效 / 配置不对：slackeye 随后会以非 0 退出，不要自动重启。
        case fatal(String)
        case message(Message)
        /// 某条消息上的一个表情被点掉了（确认私信上的表情就是按钮，见 `confirmChoice(reaction:)`）。
        case reactionRemoved(reaction: String, channel: String, ts: String)
    }

    public static func parse(line: String) -> Event? {
        guard let data = line.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = json["type"] as? String else { return nil }
        switch type {
        case "_connected", "_reconnected":
            let me = json["self"] as? [String: Any]
            return .connected(workspace: (me?["team_name"] ?? me?["team"] ?? json["workspace"]) as? String)
        case "_auth_error", "_connect_error":
            return .fatal((json["error"] ?? json["message"]) as? String ?? type)
        case "message":
            guard let channel = json["channel"] as? String, let ts = json["ts"] as? String, !channel.isEmpty, !ts.isEmpty else { return nil }
            return .message(Message(
                channel: channel, ts: ts, threadTS: json["thread_ts"] as? String, user: (json["user"] ?? json["bot_id"]) as? String ?? "",
                userName: json["user_name"] as? String, channelName: json["channel_name"] as? String,
                text: json["text"] as? String ?? "", textPlain: json["text_plain"] as? String, isDM: json["is_dm"] as? Bool ?? false,
                isMention: json["is_mention"] as? Bool ?? false, fromSelf: json["from_self"] as? Bool ?? false,
                permalink: json["permalink"] as? String,
                files: (json["files"] as? [[String: Any]] ?? []).map {
                    File(name: ($0["name"] ?? $0["title"]) as? String ?? "file", path: $0["path"] as? String)
                }))
        case "reaction_removed":
            guard let reaction = json["reaction"] as? String, let target = json["item"] as? [String: Any],
                  let channel = target["channel"] as? String, let ts = target["ts"] as? String else { return nil }
            return .reactionRemoved(reaction: reaction, channel: channel, ts: ts)
        default:
            return nil
        }
    }

    /// 收件箱条目的 id，与 slack-watch 写的同一格式：同一条消息不会记两次。
    public static func itemID(_ message: Message) -> String { "slack:\(message.channel):\(message.ts)" }

    /// 要记进收件箱的条目；自己发的消息不记（nil）。
    public static func inboxItem(for message: Message, now: Date = Date()) -> InboxItem? {
        guard !message.fromSelf else { return nil }
        let text = (message.textPlain ?? message.text).trimmingCharacters(in: .whitespacesAndNewlines)
        let firstLine = text.split(separator: "\n").first.map(String.init) ?? ""
        // 标题是纯文本：去掉行内代码、加粗的标记。
        let plain = firstLine.replacingOccurrences(of: "`", with: "").replacingOccurrences(of: "*", with: "")
        let title = plain.isEmpty ? L("slack.listen.untitled") : String(plain.prefix(60))
        let sender = message.userName ?? (message.user.isEmpty ? nil : message.user)
        let conversation = message.isDM ? L("slack.listen.dm") : (message.channelName.map { "#\($0)" } ?? message.channel)
        return InboxItem(id: itemID(message), source: "Slack", status: .needsYou, title: title, body: entry(message, text: text),
                         link: message.permalink, platform: "slack", conversation: conversation, sender: sender,
                         createdAt: now)
    }

    /// 正文里的一句：「**11-24 15:17 名字**　内容」。
    static func entry(_ message: Message, text: String) -> String {
        let formatter = DateFormatter()
        // 带上日期：对话跨天时界面按天分隔（日期不显示在每句上，见 Inbox.threadEntries）。
        formatter.dateFormat = "MM-dd HH:mm"
        let time = Double(message.ts).map { formatter.string(from: Date(timeIntervalSince1970: $0)) } ?? ""
        // 你自己说的：名字写「我」，开头加「›」标记（对话里显示成靠右的气泡）。
        let name = message.fromSelf ? L("slack.listen.me") : message.userName ?? ""
        let head = (message.fromSelf ? Inbox.ownMark : "") + [time, name].filter { !$0.isEmpty }.joined(separator: " ")
        // 下载到本地的附件列成链接，点开用默认 App 看。
        let links = message.files.compactMap { file -> String? in
            guard let path = file.path else { return nil }
            let name = file.name.replacingOccurrences(of: "[", with: "(").replacingOccurrences(of: "]", with: ")")
            return "[\(L("slack.listen.attachment", name))](\(URL(fileURLWithPath: path).absoluteString))"
        }
        let full = ([text] + links).filter { !$0.isEmpty }.joined(separator: "\n")
        return head.isEmpty ? full : "**\(head)**　\(full)"
    }

    /// 同一个会话里还没处理的那一条（有的话新消息并进去）：私信按对话，频道里按线程；只并进实时消息自己记的条目
    /// （agent 在处理的不动）。频道里不在线程中的 @ 各记各的。
    public static func openItem(for message: Message, among items: [InboxItem]) -> InboxItem? {
        items.first { item in
            guard item.status == .needsYou, item.source == "Slack", item.terminalID == nil, item.taskID == nil,
                  item.id.hasPrefix("slack:\(message.channel):") else { return false }
            if message.isDM { return true }
            guard let thread = message.threadTS else { return false }
            return item.id == "slack:\(message.channel):\(thread)" || item.link?.contains("thread_ts=\(thread)") == true
        }
    }

    /// 对方连着发几条时等他说完再处理：停顿 quiet 秒没有新消息，或者从第一条算起到了 maxWait，就一起交出去。
    public struct Burst: Equatable, Sendable {
        public static let quiet: TimeInterval = 45
        public static let maxWait: TimeInterval = 180

        public private(set) var texts: [String]
        public let first: Date
        public private(set) var last: Date

        public init(text: String?, at: Date) {
            texts = text.map { [$0] } ?? []
            first = at
            last = at
        }

        public mutating func add(_ text: String?, at: Date) {
            if let text { texts.append(text) }
            last = at
        }

        /// 什么时候交出去。
        public var dueAt: Date { min(last.addingTimeInterval(Self.quiet), first.addingTimeInterval(Self.maxWait)) }

        /// 合成一段：一条一行。
        public var joined: String { texts.joined(separator: "\n") }
    }

    /// 私信多久没说话就换新的一件事（新会话会读这个人的笔记和最近的私信，接得上）。
    public static let personSessionIdle: TimeInterval = 7 * 24 * 3600
    /// 群里不在线程中接连说的话：离上一条多久以内算同一件事（12-21 主人：对方两分钟内连发两句，被拆成两条、开了两个会话）。
    public static let channelBurstIdle: TimeInterval = 10 * 60

    /// 这条消息该回到哪一条（不管状态）：频道 / 私信里的线程按线程找；私信里直接聊的按人找（同一个私信对话，
    /// 7 天内说过话的那条）；群里不在线程中的，10 分钟内同一个群里不在线程中的那条（接着说的同一件事）。
    /// 有会话在管的优先。用来让同一个线程、同一个人、同一段群聊的话一直回到同一个会话，上下文都在。
    public static func homeItem(for message: Message, among items: [InboxItem], now: Date = Date()) -> InboxItem? {
        let mine = items.filter { $0.source == "Slack" && $0.id.hasPrefix("slack:\(message.channel):") }
        let candidates: [InboxItem]
        if let thread = message.threadTS, thread != message.ts {
            candidates = mine.filter { $0.id == "slack:\(message.channel):\(thread)" || $0.link?.contains("thread_ts=\(thread)") == true }
        } else if message.isDM {
            // 私信里直接聊：同一个人；线程里的回复不算（它们有自己的线程）。
            candidates = mine.filter { $0.link?.contains("thread_ts=") != true && now.timeIntervalSince($0.updatedAt) < personSessionIdle }
        } else {
            candidates = mine.filter { $0.link?.contains("thread_ts=") != true && now.timeIntervalSince($0.updatedAt) < channelBurstIdle }
        }
        return candidates.sorted { a, b in
            if (a.terminalID != nil) != (b.terminalID != nil) { return a.terminalID != nil }
            return a.updatedAt > b.updatedAt
        }.first
    }

    /// 把早先各记各的私信按对话合成一条（升级前留下的）：返回要保存的合并结果和要删掉的 id。
    public static func consolidated(_ items: [InboxItem]) -> (save: [InboxItem], delete: [String]) {
        let mine = items.filter {
            $0.status == .needsYou && $0.source == "Slack" && $0.terminalID == nil && $0.taskID == nil && $0.id.hasPrefix("slack:D")
        }
        var save: [InboxItem] = [], delete: [String] = []
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm"
        for (_, group) in Dictionary(grouping: mine, by: { $0.id.split(separator: ":").dropFirst().first.map(String.init) ?? "" }) where group.count > 1 {
            let ordered = group.sorted { $0.createdAt < $1.createdAt }
            guard var first = ordered.first, let last = ordered.last else { continue }
            first.body = ordered.map { $0.body.hasPrefix("**") ? $0.body : "**\(formatter.string(from: $0.createdAt))**　\($0.body)" }
                .joined(separator: "\n\n")
            first.title = last.title
            first.link = last.link ?? first.link
            first.updatedAt = last.updatedAt
            save.append(first)
            delete += ordered.dropFirst().map(\.id)
        }
        return (save, delete)
    }

    /// 你自己在这段对话里说的话：接在正文末尾（显示成「我」的气泡），不改标题、状态和时间，也不新建条目。
    public static func mergingOwn(_ message: Message, into item: InboxItem) -> InboxItem {
        var merged = item
        let text = (message.textPlain ?? message.text).trimmingCharacters(in: .whitespacesAndNewlines)
        let line = entry(message, text: text)
        merged.body = item.body.isEmpty ? line : item.body + "\n\n" + line
        return merged
    }

    /// 把新消息并进已有的一条：标题、链接换成最新的，正文末尾加一句。
    public static func merging(_ message: Message, into item: InboxItem, now: Date = Date()) -> InboxItem? {
        guard let new = inboxItem(for: message, now: now) else { return nil }
        var merged = item
        merged.title = new.title
        merged.link = new.link ?? item.link
        merged.body = item.body.isEmpty ? new.body : item.body + "\n\n" + new.body
        merged.updatedAt = now
        return merged
    }

    /// slackeye 可执行文件：GUI 应用的 PATH 通常不含 `~/.local/bin`，按常见位置找。
    /// 在收件箱里直接回复这一条时 slackeye 的参数：私信回到对话里，频道里的回到那条消息的线程里。不是 Slack 的条目为 nil。
    public static func replyArguments(for item: InboxItem, text: String) -> [String]? {
        let parts = item.id.split(separator: ":")
        let words = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard item.platform == "slack", parts.count >= 3, parts[0] == "slack", !words.isEmpty else { return nil }
        let channel = String(parts[1])
        var thread = item.link.flatMap { URLComponents(string: $0)?.queryItems?.first { $0.name == "thread_ts" }?.value }
        if thread == nil, !channel.hasPrefix("D") { thread = String(parts[2]) }
        // 「--」之后都是位置参数：回复以「-」开头也不会被当成选项。
        return ["message", "send"] + (thread.map { ["--thread-ts", $0] } ?? []) + ["--", channel, words]
    }

    // MARK: 在 Slack 里 @自己 交代事情

    /// 你自己 @自己 的话交给 AI 去做（默认开）。
    public static let commandKey = "slackCommandEnabled"
    public static func commandsEnabled(_ defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: commandKey) as? Bool ?? true
    }

    /// 你自己 @自己 的一句话就是交代给助手的事：返回去掉 @ 之后的内容；不是（或只有一个 @）时 nil。
    public static func command(in message: Message) -> String? {
        guard message.fromSelf, message.isMention else { return nil }
        var text: String
        if let plain = message.textPlain {
            text = plain
            if let me = message.userName, !me.isEmpty { text = text.replacingOccurrences(of: "@" + me, with: "") }
        } else {
            // 没有可读正文时只去掉开头的 @（后面的是指令里提到的别人）。
            text = message.text.replacingOccurrences(of: #"^\s*(<@[A-Z0-9]+>\s*)+"#, with: "", options: .regularExpression)
        }
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    /// 做事的会话在 thread 里说的话以它开头：CC Desk 靠它认出那是会话发的（都是用你的账号发的），不当成你的话转回去。
    public static let agentMark = "🤖"
    public static func isAgentMessage(_ text: String) -> Bool {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.hasPrefix(agentMark) || t.hasPrefix(":robot_face:")
    }

    /// 交代过的事（收件箱条目 id），用来认出你在它的 thread 里接着说的话。
    public static let commandItemsKey = "slackCommandItems"

    /// 交代的事所在的 thread → 条目 id。交代本身就是别人 thread 里的一条回复时，thread 不是它自己的 ts，
    /// 只靠条目 id 认不出之后在同一 thread 里说的话，所以另记这张表。
    public static let commandThreadsKey = "slackCommandThreads"

    /// 一条消息所在的 thread（不在 thread 里就是它自己开的 thread）。
    public static func threadKey(_ message: Message) -> String { "slack:\(message.channel):\(message.threadTS ?? message.ts)" }

    /// 某个 thread 属于哪件交代的事：先查 thread 表，再按旧记录（交代是频道里的顶层消息，thread 就是它自己）。
    public static func commandItem(inThread key: String, commands: [String], threads: [String: String]) -> String? {
        threads[key] ?? (commands.contains(key) ? key : nil)
    }

    /// 你自己在某条交代的 thread 里说的话：返回那件事的条目 id；会话自己发的、不在 thread 里、不是交代过的事时 nil。
    public static func commandThread(of message: Message, among commands: [String], threads: [String: String] = [:]) -> String? {
        guard message.fromSelf, let thread = message.threadTS, thread != message.ts,
              let id = commandItem(inThread: "slack:\(message.channel):\(thread)", commands: commands, threads: threads),
              !isAgentMessage(message.textPlain ?? message.text) else { return nil }
        return id
    }

    /// 交代的这件事记进收件箱的条目：处理它的会话随后接上；做完 / 卡住时由会话改状态、写汇报。
    public static func commandItem(for message: Message, command: String, now: Date = Date()) -> InboxItem {
        let firstLine = command.split(separator: "\n").first.map(String.init) ?? command
        let conversation = message.isDM ? L("slack.listen.dm") : (message.channelName.map { "#\($0)" } ?? message.channel)
        return InboxItem(id: itemID(message), source: "Slack", status: .done, title: String(firstLine.prefix(60)),
                         body: entry(message, text: command), link: message.permalink, platform: "slack",
                         conversation: conversation, sender: L("slack.listen.me"), createdAt: now)
    }

    // MARK: 在 Slack 里确认（手机上也能点）

    public static let confirmKey = "slackConfirmEnabled"
    /// 发出去还没回的确认：`[那条私信的 ts: 收件箱条目 id]`。
    public static let confirmPendingKey = "slackConfirmPending"

    /// 发给你自己的那条私信：谁在哪问了什么、原消息链接、怎么回。
    public static func confirmText(for item: InboxItem) -> String {
        let from = [item.sender, item.conversation].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
        let head = from.isEmpty ? item.title : L("slack.confirm.head", from, item.title)
        return ([head] + [item.link].compactMap { $0 } + [L("slack.confirm.how")]).joined(separator: "\n")
    }

    public enum ConfirmChoice: Equatable, Sendable { case auto, draft, skip }

    /// 你在那条私信下面回的话：1 / 自动 = AI 自动回复，2 / 拟 = AI 拟回复，3 / 忽略 = 不处理；别的不算。
    public static func confirmChoice(_ text: String) -> ConfirmChoice? {
        switch text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "1", "自动", "自动回复", "auto": return .auto
        case "2", "拟", "拟回复", "draft": return .draft
        case "3", "忽略", "skip", "ignore": return .skip
        default: return nil
        }
    }

    /// 挂在确认私信下面当按钮用的表情（按这个顺序）：你点一下（点掉）就是选了它。
    public static let confirmReactions: [(name: String, choice: ConfirmChoice)] =
        [("robot_face", .auto), ("memo", .draft), ("no_bell", .skip)]

    /// 被点掉的表情选的是哪个：🤖 = AI 自动回复，📝 = AI 拟回复，🔕 = 忽略；别的不算。
    public static func confirmChoice(reaction: String) -> ConfirmChoice? {
        confirmReactions.first { $0.name == reaction }?.choice
    }

    /// `slackeye message send` 的输出里那条消息在哪。
    public static func sentMessage(output: String) -> (channel: String, ts: String)? {
        guard let object = (try? JSONSerialization.jsonObject(with: Data(output.utf8))) as? [String: Any],
              let channel = object["channel"] as? String, let ts = object["ts"] as? String,
              !channel.isEmpty, !ts.isEmpty else { return nil }
        return (channel, ts)
    }

    /// `slackeye auth test` 的输出里你自己的用户 ID 和工作区地址。
    public static func identity(authTest output: String) -> (userID: String, workspace: String?)? {
        guard let object = (try? JSONSerialization.jsonObject(with: Data(output.utf8))) as? [String: Any],
              let user = object["user_id"] as? String, !user.isEmpty else { return nil }
        return (user, object["url"] as? String)
    }

    /// 那条私信的链接（手机推送点开直接到它）。
    public static func permalink(workspace: String, channel: String, ts: String) -> String {
        (workspace.hasSuffix("/") ? workspace : workspace + "/") + "archives/\(channel)/p" + ts.replacingOccurrences(of: ".", with: "")
    }

    /// 记下一条新发出的确认；只留最近 50 条（ts 是时间，按它排）。
    public static func pending(_ pending: [String: String], adding ts: String, itemID: String) -> [String: String] {
        var all = pending
        all[ts] = itemID
        for old in all.keys.sorted().dropLast(50) { all[old] = nil }
        return all
    }

    public static func executable(home: String = NSHomeDirectory(), fileManager: FileManager = .default) -> String? {
        ["\(home)/.local/bin/slackeye", "/opt/homebrew/bin/slackeye", "/usr/local/bin/slackeye"]
            .first { fileManager.isExecutableFile(atPath: $0) }
    }
}
