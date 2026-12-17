import Foundation

/// 收件箱的一条（设计 §39）：agent 交给用户的一件事——需要你拍板的问题、它已经替你回复的、看过后跳过的、做完的。
/// 谁写、写什么由各自的技能 / 定时任务决定（`ccdesk inbox add`），CC Desk 只负责收集、提醒和展示。
public struct InboxItem: Codable, Equatable, Identifiable, Sendable {
    public enum Status: String, Codable, Sendable, CaseIterable {
        /// 待审批：agent 拟好了回复（`reply`），等你批准（或改过）后再发。
        case draft
        /// 需要你决定：拿不准、要你拍板或亲自回复。
        case needsYou = "needs-you"
        /// agent 已经替你回复 / 处理了。
        case replied
        /// 看过，不需要处理（别人已经答了、和你无关…）。
        case skipped
        /// 已完成（你标记处理过的，或定时任务做完的）。
        case done
    }

    /// 写入方给的稳定 id（如 `slack:<频道>:<消息时间戳>`）；同一个 id 再写是更新。
    public var id: String
    /// 写入它的（如「Slack 值守」「定时任务」）。
    public var source: String
    /// 原消息来自哪个平台：小写的短名（`slack`、`wechat`、`wecom`、`lark`、`dingtalk`、`email`、`github`…，
    /// 认不出的照原样显示）；不是别人发来的消息（定时任务的结果等）时为空。
    public var platform: String?
    /// 在哪儿说的：频道 / 群名 / 私信 / 邮件主题。
    public var conversation: String?
    /// 谁发的。
    public var sender: String?
    public var status: Status
    public var title: String
    /// 详情（Markdown）：原消息、排查结论、证据。
    public var body: String
    /// 拟好的回复（待审批），或 agent 已经发出的回复。
    public var reply: String?
    /// 打开原处的链接（Slack 消息、PR、文档…）。
    public var link: String?
    /// 写入它的会话（终端 id），用来跳回那个会话、把你的回复交给它。
    public var terminalID: String?
    /// 在后台跑的定时任务写的：哪个任务、哪个 agent 会话（`claude --resume` 接着它处理你的回复）。
    public var taskID: String?
    public var sessionID: String?
    public var createdAt: Date
    public var updatedAt: Date
    /// 这条消息里要你去做的事（一句话）。和消息本身的状态无关：回复过了，事情也可能还没做。nil / 空 = 没有待办。
    public var todo: String?
    /// 待办的截止日（`yyyy-MM-dd`）；没有期限时为 nil / 空。
    public var todoDue: String?
    /// 待办做完的时间（ISO 8601）；nil / 空 = 还没做完。
    public var todoDoneAt: String?
    /// 助理分类：replied 已代回 / canreply 可直接回（只拟稿档）/ noreply 不用回 / needsyou 需要你。nil = 没经过助理。
    public var aiLabel: String?

    /// 有还没做完的待办。
    /// 助理分类的中文名（列表上的标签）。
    public static func aiLabelName(_ label: String?) -> String? {
        switch label {
        case "replied": return "AI 已代回"
        case "canreply": return "AI：可直接回"
        case "noreply": return "AI：不用回"
        case "needsyou": return "AI：需要你"
        default: return nil
        }
    }
    public var hasOpenTodo: Bool { todo?.isEmpty == false && (todoDoneAt ?? "").isEmpty }

    public init(id: String, source: String, status: Status, title: String, body: String = "", reply: String? = nil,
                link: String? = nil, terminalID: String? = nil, taskID: String? = nil, sessionID: String? = nil,
                platform: String? = nil, conversation: String? = nil, sender: String? = nil, createdAt: Date = Date(),
                updatedAt: Date? = nil) {
        self.taskID = taskID
        self.sessionID = sessionID
        self.id = id
        self.source = source
        self.platform = platform
        self.conversation = conversation
        self.sender = sender
        self.status = status
        self.title = title
        self.body = body
        self.reply = reply
        self.link = link
        self.terminalID = terminalID
        self.createdAt = createdAt
        self.updatedAt = updatedAt ?? createdAt
    }
}

/// 你和处理这一条的 agent 之间的一句话（收件箱里的对话）：你说的（指示、批准的回复）、它的回答、没能完成的原因。
public struct InboxMessage: Codable, Equatable, Identifiable, Sendable {
    public enum Role: String, Codable, Sendable {
        case you, agent, error
    }

    public var id: Int64
    public var itemID: String
    public var role: Role
    public var text: String
    public var at: Date

    public init(id: Int64 = 0, itemID: String, role: Role, text: String, at: Date = Date()) {
        self.id = id
        self.itemID = itemID
        self.role = role
        self.text = text
        self.at = at
    }
}

public enum Inbox {
    /// 旧版日志里的一行：写入（整条，同 id 覆盖）、删除，或一次性提醒（只用来导入旧数据）。
    public struct Record: Codable, Equatable, Sendable {
        public enum Op: String, Codable, Sendable { case upsert, delete, notify }
        public var op: Op
        public var item: InboxItem?
        public var id: String?
        public var notice: Notice?

        public static func upsert(_ item: InboxItem) -> Record { Record(op: .upsert, item: item) }
        public static func delete(_ id: String) -> Record { Record(op: .delete, id: id) }
        public static func notify(_ notice: Notice) -> Record { Record(op: .notify, notice: notice) }
    }

    public struct Notice: Codable, Equatable, Sendable {
        public var title: String
        public var body: String
        public var link: String?
        public var terminalID: String?
        public var at: Date

        public init(title: String, body: String = "", link: String? = nil, terminalID: String? = nil, at: Date = Date()) {
            self.title = title
            self.body = body
            self.link = link
            self.terminalID = terminalID
            self.at = at
        }
    }

    /// 旧版的日志（只追加的 JSON 行）；现在存在数据库里（`InboxDatabase`），旧日志第一次打开时导入。
    public static let defaultLog = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".cc-desk/inbox.jsonl")

    static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return e
    }()

    static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()

    /// 一行 JSON（带换行），写进日志用。
    public static func line(_ record: Record) -> Data {
        var data = (try? encoder.encode(record)) ?? Data()
        data.append(UInt8(ascii: "\n"))
        return data
    }

    /// 解析日志（坏行跳过）。
    public static func records(in data: Data) -> [Record] {
        data.split(separator: UInt8(ascii: "\n")).compactMap { try? decoder.decode(Record.self, from: Data($0)) }
    }

    /// 把记录依次应用到当前状态上（同 id 后写的覆盖前面的；删除就去掉）。
    public static func apply(_ records: [Record], to items: inout [String: InboxItem]) {
        for record in records {
            switch record.op {
            case .upsert:
                if let item = record.item { items[item.id] = item }
            case .delete:
                if let id = record.id { items[id] = nil }
            case .notify:
                break
            }
        }
    }

    /// 写入（或更新）一条：已有的保留创建时间，没给的字段沿用旧值。
    public static func merged(_ new: InboxItem, over old: InboxItem?) -> InboxItem {
        guard let old else { return new }
        var item = new
        item.createdAt = old.createdAt
        if item.body.isEmpty { item.body = old.body }
        if item.reply == nil { item.reply = old.reply }
        if item.link == nil { item.link = old.link }
        if item.terminalID == nil { item.terminalID = old.terminalID }
        if item.taskID == nil { item.taskID = old.taskID }
        if item.sessionID == nil { item.sessionID = old.sessionID }
        if item.title.isEmpty { item.title = old.title }
        if item.source.isEmpty { item.source = old.source }
        if item.platform == nil { item.platform = old.platform }
        if item.conversation == nil { item.conversation = old.conversation }
        if item.sender == nil { item.sender = old.sender }
        if item.aiLabel == nil { item.aiLabel = old.aiLabel }
        // 待办：没给（nil）时沿用旧的；给空字符串是清掉。
        if item.todo == nil { item.todo = old.todo }
        if item.todoDue == nil { item.todoDue = old.todoDue }
        if item.todoDoneAt == nil { item.todoDoneAt = old.todoDoneAt }
        return item
    }

    /// 常见平台的短名和它认的别名（各种写法、各种语言的叫法；搜索时也用）。
    static let knownPlatforms: [(id: String, aliases: [String])] = [
        ("slack", []), ("wechat", ["weixin", "微信"]), ("wecom", ["wxwork", "企业微信"]), ("lark", ["feishu", "飞书"]),
        ("dingtalk", ["钉钉"]), ("email", ["mail", "gmail", "邮件", "邮箱"]), ("github", []), ("gitlab", []),
        ("teams", []), ("discord", []), ("telegram", []),
    ]

    /// 平台短名的统一写法：小写、去空格，别名换成短名（`feishu` → `lark`）；空的当作没有。
    public static func normalizedPlatform(_ raw: String?) -> String? {
        guard let value = raw?.trimmingCharacters(in: .whitespaces).lowercased(), !value.isEmpty else { return nil }
        return knownPlatforms.first { $0.id == value || $0.aliases.contains(value) }?.id ?? value
    }

    /// 平台显示的名字（常见的几个有本地化名字，别的照原样）。
    public static func platformName(_ platform: String) -> String {
        switch normalizedPlatform(platform) ?? platform {
        case "slack": return "Slack"
        case "wechat": return L("inbox.platform.wechat")
        case "wecom": return L("inbox.platform.wecom")
        case "lark": return L("inbox.platform.lark")
        case "dingtalk": return L("inbox.platform.dingtalk")
        case "email": return L("inbox.platform.email")
        case "github": return "GitHub"
        case "gitlab": return "GitLab"
        case "teams": return "Teams"
        case "discord": return "Discord"
        case "telegram": return "Telegram"
        default: return platform
        }
    }

    /// 搜索词对应的平台短名：短名或别名以它开头（不管界面是什么语言，「微信」「wechat」都能搜到）。
    public static func platforms(matching word: String) -> [String] {
        let word = word.lowercased()
        return knownPlatforms.filter { ([$0.id] + $0.aliases).contains { $0.hasPrefix(word) } }.map(\.id)
    }

    /// 按来源筛选时用的名字：别人发来的消息按平台（「Slack」「微信」），其余按写入它的（「定时任务」）。
    public static func origin(_ item: InboxItem) -> String {
        item.platform.map(platformName) ?? item.source
    }

    /// 列表里「从哪来」的一行：平台之后的部分（会话 · 发送人）；没有平台时是写入它的。
    public static func originDetail(_ item: InboxItem) -> String {
        guard item.platform != nil else { return item.source }
        return [item.conversation, item.sender].compactMap { $0?.isEmpty == false ? $0 : nil }.joined(separator: " · ")
    }

    /// 要你出手的：待审批、需要你决定。
    public static func needsAttention(_ status: InboxItem.Status) -> Bool {
        status == .draft || status == .needsYou
    }

    /// 新变成要你出手的（之前没有，或之前不是这两种）：提醒用。草稿改了一版不再重复提醒。
    public static func becameActionable(_ new: InboxItem, old: InboxItem?) -> Bool {
        needsAttention(new.status) && !(old.map { needsAttention($0.status) } ?? false)
    }

    /// 你在收件箱里对一条的处理，转交给写入它的会话（它负责真正去回复 / 补查）。
    public enum Response: Equatable, Sendable {
        /// 批准（或改过后）回复：照原文发出，不改写。
        case send(String)
        /// 给 agent 的指示（再查一下…、以后忽略这类…）。
        case instruct(String)
        /// 你在 Slack 里交代事情的那个 thread 里接着说的话（交给做这件事的会话，它在 thread 里回你）。
        case followUp(String)
        /// 同一个线程 / 同一个人又发来的话（交给原来处理这件事的会话，上下文都在）。
        case incoming(from: String, text: String)
    }

    /// 发进那个会话的一句话：开头是固定标记 `[CC Desk 收件箱]` 和条目 id，技能据此认出来。
    public static func message(_ response: Response, for item: InboxItem) -> String {
        let link = item.link.map { "（\($0)）" } ?? ""
        switch response {
        case .send(let text):
            return L("inbox.message.send", item.id, item.title, link, item.id) + "\n" + text
        case .instruct(let text):
            return L("inbox.message.instruct", item.id, item.title, item.id) + "\n" + text
        case .followUp(let text):
            return L("inbox.message.followUp", item.id, item.title, SlackListen.agentMark) + "\n" + text
        case .incoming(let from, let text):
            return L("inbox.message.incoming", item.id, from) + "\n" + text
        }
    }

    /// 让 AI 处理一条还没有 agent 在处理的消息（如 Slack 实时消息记进来的）：新开一个会话，把这段话交给它。
    public enum AIRequest: Equatable, Sendable {
        /// 查清楚、拟好回复，写回收件箱等你批准。
        case draft
        /// 查清楚、拟好、自己检查，没问题就直接回复；有一点拿不准就改成草稿等你确认。
        case autoReply
        /// 我自己在 Slack 里 @自己 交代的事：按「开发助手」目录 CLAUDE.md 里的流程做，做完汇报。
        case command
    }

    /// AI 拟回复 / 自动回复的会话用的模型：查上下文、拟几句回复用不着最贵的模型。
    public static let aiModel = "sonnet"

    /// 启动处理消息的 Claude 会话的命令：平常的启动命令加上 `--model`，第一句话照旧作为位置参数。
    /// 交代的事（开发、发布、验证）固定用 Opus 5.5（写明型号，不随 `opus` 别名变）。
    public static let commandModel = "claude-opus-5-5"

    public static func aiLaunchCommand(prompt: String, model: String = aiModel, adapter: AgentAdapter = ClaudeAdapter()) -> String {
        let base = adapter.launchCommand()
        return base + " --model " + model + adapter.launchCommand(prompt: prompt).dropFirst(base.count)
    }

    public static let aiDirectoryKey = "inboxAIDirectory"
    public static let commandDirectoryKey = "inboxCommandDirectory"

    /// 你在 Slack 里交代的事（开发、发布）开在哪个目录：和回消息的目录分开——回消息的目录常配成只读
    /// （禁止 git push 等），开发流程在那里走不通。默认 `~/Documents/CC Desk/开发助手`。
    public static func commandDirectory(_ defaults: UserDefaults = .standard, home: String = NSHomeDirectory()) -> String {
        let custom = defaults.string(forKey: commandDirectoryKey).map { ($0 as NSString).expandingTildeInPath } ?? ""
        return custom.isEmpty ? home + "/Documents/CC Desk/" + L("inbox.command.folder") : custom
    }

    /// AI 处理消息的会话开在哪个目录（设置里可改；默认 `~/Documents/CC Desk/收件箱助手`）。
    public static func aiDirectory(_ defaults: UserDefaults = .standard, home: String = NSHomeDirectory()) -> String {
        let custom = defaults.string(forKey: aiDirectoryKey).map { ($0 as NSString).expandingTildeInPath } ?? ""
        return custom.isEmpty ? home + "/Documents/CC Desk/" + L("inbox.ai.folder") : custom
    }

    /// Slack 消息：告诉它在哪个频道 / 线程，以及怎么拉完整历史——收件箱里存的只是实时收到的那几句，
    /// App 没开、断线时的消息不在里面。别的平台为空。
    static func slackHistoryHint(_ item: InboxItem) -> String {
        let parts = item.id.split(separator: ":")
        guard item.platform == "slack", parts.count >= 3, parts[0] == "slack" else { return "" }
        let channel = String(parts[1])
        let thread = item.link.flatMap { URLComponents(string: $0)?.queryItems?.first { $0.name == "thread_ts" }?.value }
        return "\n" + (thread.map { L("inbox.ai.slack.thread", channel, $0) } ?? L("inbox.ai.slack.channel", channel))
    }

    /// 和这个人有关的长期笔记（会话会换新、会被压缩，笔记不会丢）：人名做文件名。没有发件人时为空。
    public static func personNoteHint(_ item: InboxItem) -> String {
        guard let sender = item.sender?.trimmingCharacters(in: .whitespacesAndNewlines), !sender.isEmpty else { return "" }
        let file = sender.replacingOccurrences(of: "/", with: "-")
        return L("inbox.ai.personNote", "people/\(file).md")
    }

    /// 每天压缩一次会话时发进去的话：保留什么。
    public static let compactCommand = "/compact " + L("inbox.ai.compactKeep")

    /// 新会话的第一句话。`cli` 是 ccdesk 命令的路径。
    public static func aiPrompt(_ request: AIRequest, for item: InboxItem, cli: String) -> String {
        let link = item.link.map { "（\($0)）" } ?? ""
        if request == .command {
            return [L("inbox.ai.command.head", item.id, item.title, link) + slackHistoryHint(item),
                    L("inbox.ai.command.steps", cli, item.id), L("inbox.ai.command.untrusted")].joined(separator: "\n")
        }
        let head = (request == .draft ? L("inbox.ai.draft.head", item.id, item.title, link) : L("inbox.ai.auto.head", item.id, item.title, link))
            + slackHistoryHint(item)
        let steps = request == .draft ? L("inbox.ai.draft.steps", cli, item.id) : L("inbox.ai.auto.steps", cli, item.id, L("inbox.ai.autoMark"))
        return [head, L("inbox.ai.common", cli, item.id), steps, personNoteHint(item), L("inbox.ai.untrusted")]
            .filter { !$0.isEmpty }.joined(separator: "\n")
    }

    /// 对话里的一句：时间和名字（`head`，没有时为 nil）、内容、下载到本地的附件。
    public struct ThreadEntry: Equatable, Sendable {
        public var head: String?
        public var text: String
        public var files: [File]
        /// 你自己说的（靠右显示）。
        public var mine = false
        /// 这一句是哪天说的（「11-24」）；早先记的没有日期，为 nil。
        public var day: String?
        /// 这一句开始了新的一天（界面在它前面画一条分隔）：日期变了；没有日期的旧记录按「时间倒回去了」判断。
        public var startsDay = false

        public struct File: Equatable, Sendable {
            public var name: String
            public var url: URL
        }

        public init(head: String?, text: String, files: [File]) {
            self.head = head
            self.text = text
            self.files = files
        }
    }

    /// 正文里标记「这句是你自己说的」的前缀（写在时间前面）。
    public static let ownMark = "›"

    /// 把正文拆成一句句：实时消息记的正文是「**15:17 名字**　内容」一段一句，附件是 `[附件：名字](file://…)`。
    /// 不是这种格式的段落（agent 写的排查结论等）head 为 nil。
    public static func threadEntries(_ body: String) -> [ThreadEntry] {
        var entries = body.components(separatedBy: "\n\n").compactMap { paragraph -> ThreadEntry? in
            var text = paragraph.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return nil }
            var head: String?
            if text.hasPrefix("**"), let end = text.range(of: "**　") {
                head = String(text[text.index(text.startIndex, offsetBy: 2)..<end.lowerBound])
                text = String(text[end.upperBound...])
            }
            var files: [ThreadEntry.File] = []
            let pattern = #"\[([^\]\n]*)\]\((file://[^)\s]+)\)"#
            if let regex = try? NSRegularExpression(pattern: pattern) {
                let whole = NSRange(text.startIndex..., in: text)
                for match in regex.matches(in: text, range: whole) {
                    guard let name = Range(match.range(at: 1), in: text), let link = Range(match.range(at: 2), in: text),
                          let url = URL(string: String(text[link])) else { continue }
                    // 「附件：a.png」→ a.png
                    let label = String(text[name])
                    files.append(.init(name: label.split(separator: "：", maxSplits: 1).last.map(String.init)
                                       ?? label.split(separator: ":", maxSplits: 1).last.map { $0.trimmingCharacters(in: .whitespaces) } ?? label,
                                       url: url))
                }
                text = regex.stringByReplacingMatches(in: text, range: whole, withTemplate: "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            }
            var entry = ThreadEntry(head: head, text: text, files: files)
            if let marked = head, marked.hasPrefix(ownMark) {
                entry.head = String(marked.dropFirst(ownMark.count))
                entry.mine = true
            }
            // 「11-24 15:17 名字」→ 日期单独记，头上只留时间和名字。
            if let marked = entry.head, marked.range(of: #"^\d{2}-\d{2} \d{2}:\d{2}"#, options: .regularExpression) != nil {
                entry.day = String(marked.prefix(5))
                entry.head = String(marked.dropFirst(6))
            }
            return entry
        }
        var previous: ThreadEntry?
        for index in entries.indices where entries[index].head != nil {
            let entry = entries[index]
            if let day = entry.day {
                entries[index].startsDay = day != previous?.day
            } else if let before = previous, let now = clock(entry.head), let then = clock(before.head) {
                entries[index].startsDay = now < then
            }
            previous = entry
        }
        return entries
    }

    /// 头上的「15:17」。
    private static func clock(_ head: String?) -> String? {
        guard let head, head.range(of: #"^\d{2}:\d{2}"#, options: .regularExpression) != nil else { return nil }
        return String(head.prefix(5))
    }

    /// 列表顺序：最近更新的在前。
    public static func sorted(_ items: [InboxItem]) -> [InboxItem] {
        items.sorted { $0.updatedAt != $1.updatedAt ? $0.updatedAt > $1.updatedAt : $0.id < $1.id }
    }
}
