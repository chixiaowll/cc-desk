import AppKit
import SwiftUI
import CCDeskCore

/// 收件箱（设计 §39）：每 2 秒看一次数据库里有没有新变化（只读 seq 更大的）；新的「待审批 / 需要你决定」弹通知并推送到
/// 手机。你的处理（批准回复、改过再回复、指示）转交给写入那一条的会话（还开着的终端会话；后台跑的定时任务就接着它那一轮的
/// 会话再跑一次），由它去真正回复；「不回复 / 标记已处理」只改本地状态。
/// 搜索查全部历史。只在主线程使用。
final class InboxModel: ObservableObject {
    enum Filter: String, CaseIterable {
        /// 要你出手的：待审批、需要你决定，以及等批准的会话。
        case attention
        /// 还没做完的待办（和消息回没回无关）。
        case todo
        case replied, skipped, all
        /// 助理处理过的（有分类的），方便随时翻看它替你做了什么。
        case ai
    }

    @Published private(set) var items: [InboxItem] = []
    @Published var filter: Filter = .attention
    /// 按来源筛选（`Inbox.origin`：消息按平台，其余按写入它的）；nil 是全部。
    @Published var origin: String?
    @Published var selection: String?
    /// 搜索框里的词（非空时列表显示全部历史里的搜索结果）。
    @Published var query = "" {
        didSet { searchResults = query.trimmingCharacters(in: .whitespaces).isEmpty ? [] : (db?.search(query) ?? []) }
    }
    @Published private(set) var searchResults: [InboxItem] = []
    /// 已经转交给会话、等它处理的条目（这次运行期间）。
    @Published private(set) var handedOff: [String: Date] = [:]
    /// 各条的对话（看过的才读进来）。
    @Published private(set) var conversations: [String: [InboxMessage]] = [:]
    /// 交给后台任务、还在等它回答的条目 → 是否排在别的处理后面。
    @Published private(set) var awaiting: [String: Bool] = [:]

    weak var model: AppModel?
    private(set) var db: InboxDatabase?
    private var byID: [String: InboxItem] = [:]
    private var seq: Int64 = 0
    private var noticeID: Int64 = 0
    private var timer: Timer?
    private var window: NSWindow?

    var attentionCount: Int { items.filter { Inbox.needsAttention($0.status) }.count }
    var todoCount: Int { items.filter(\.hasOpenTodo).count }

    // MARK: 待办

    /// 记成待办（手动，或改它的内容 / 期限）。
    func setTodo(_ item: InboxItem, text: String, due: Date?) {
        var updated = item
        updated.todo = text.trimmingCharacters(in: .whitespacesAndNewlines)
        updated.todoDue = due.map(InboxTodo.day) ?? ""
        updated.todoDoneAt = ""
        add(updated)
    }

    func completeTodo(_ item: InboxItem, done: Bool = true) {
        var updated = item
        updated.todoDoneAt = done ? ISO8601DateFormatter().string(from: Date()) : ""
        add(updated)
    }

    /// 不是待办（识别错了，或不用做了）。
    func clearTodo(_ item: InboxItem) {
        var updated = item
        updated.todo = ""
        updated.todoDue = ""
        updated.todoDoneAt = ""
        add(updated)
    }

    /// 每天早上提醒一次还没做完的待办。
    private func remindTodos() {
        let key = "inboxTodoDigestDay"
        guard let digest = InboxTodo.digest(items, now: Date(), lastDay: UserDefaults.standard.string(forKey: key)) else { return }
        UserDefaults.standard.set(InboxTodo.day(Date()), forKey: key)
        model?.notifier.postInbox(title: digest.title, body: digest.body, itemID: InboxTodo.open(items).first?.id)
    }
    var origins: [String] { Array(Set(items.map(Inbox.origin))).sorted() }

    func start() {
        do {
            db = try InboxStore.open()
        } catch {
            AssistantDiag.log("inbox: cannot open the database: \(error)")
            return
        }
        reload()
        guard timer == nil else { return }
        let t = Timer(timeInterval: 2, repeats: true) { [weak self] _ in self?.poll() }
        t.tolerance = 0.5
        RunLoop.main.add(t, forMode: .common)
        timer = t
        let c = Timer(timeInterval: 30 * 60, repeats: true) { [weak self] _ in self?.compactIdleSessions() }
        c.tolerance = 60
        RunLoop.main.add(c, forMode: .common)
        compactTimer = c
    }

    private var compactTimer: Timer?
    private static let compactedKey = "inboxSessionsCompactedAt"

    /// 每天压缩一次（设计：一个人 / 一个线程一个长期会话，定期整理）：今天有过新消息、已经空闲半小时以上、
    /// 今天还没压缩过的会话，发一条 /compact（说明保留什么）。要点另有这个人的笔记，压缩丢不了。
    func compactIdleSessions(now: Date = Date()) {
        guard let model, let db else { return }
        var done = UserDefaults.standard.dictionary(forKey: Self.compactedKey) as? [String: Double] ?? [:]
        let today = Calendar.current.startOfDay(for: now)
        for item in db.list(source: "Slack", since: today) where item.terminalID != nil {
            guard let terminal = terminal(for: item), let row = model.row(forTerminal: terminal.id),
                  row.session.status == .idle, now.timeIntervalSince(row.session.statusChangedAt) > 30 * 60,
                  item.updatedAt >= today else { continue }
            let key = item.terminalID ?? item.id
            if let last = done[key], Date(timeIntervalSince1970: last) >= today { continue }
            terminal.send(text: Inbox.compactCommand, submit: true)
            done[key] = now.timeIntervalSince1970
            AssistantDiag.log("inbox: compacted the session of \(item.id)")
        }
        UserDefaults.standard.set(done.filter { now.timeIntervalSince1970 - $0.value < 7 * 86400 }, forKey: Self.compactedKey)
    }

    /// 从头读一遍（启动时）：不提醒已经在的。
    private func reload() {
        guard let db else { return }
        byID = Dictionary(db.list().map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        seq = db.latestSeq
        noticeID = db.latestNoticeID
        publish()
    }

    private func poll() {
        guard let db else { return }
        let changes = db.changes(after: seq)
        seq = changes.seq
        for (item, deleted) in changes.items {
            let old = byID[item.id]
            if deleted {
                byID[item.id] = nil
                continue
            }
            byID[item.id] = item
            // 别的进程（处理它的会话用 `ccdesk inbox update --note`）可能往对话里加了话：下次看时重新读。
            if conversations[item.id] != nil { conversations[item.id] = nil }
            if Inbox.becameActionable(item, old: old) { remind(item) }
            // AI 自动回复发出去了：告诉你一声发了什么（拿不准改成草稿的走上面的提醒）。
            if item.status == .replied, old?.status != .replied, autoRequested.remove(item.id) != nil { remindSent(item) }
            if item.status != old?.status { handedOff[item.id] = nil }
        }
        remindTodos()
        let notices = db.notices(after: noticeID)
        noticeID = notices.last?.id ?? noticeID
        for (_, notice) in notices where Date().timeIntervalSince(notice.at) < 600 { remind(notice) }
        if !changes.items.isEmpty {
            publish()
            if !query.isEmpty { searchResults = db.search(query) }
        }
    }

    private func publish() {
        items = Inbox.sorted(Array(byID.values))
        if let selection, byID[selection] == nil, !selection.hasPrefix("session:") { self.selection = nil }
    }

    // MARK: 提醒

    private func remind(_ item: InboxItem, force: Bool = false) {
        // 新消息会自动交给助理分类：先不提醒，等它判断完（需要你 / 拟了稿的再提醒）
        if !force, Self.autoMode != .off, item.status == .needsYou, item.platform != nil, item.terminalID == nil,
           item.taskID == nil || autoTriaged.contains(item.id), Self.assistantHome() != nil { return }
        // 「Slack · 张三：拟好了回复」；不是消息的按写入它的。
        let from = ([Inbox.origin(item)] + (item.platform != nil ? [item.sender].compactMap { $0 } : [])).joined(separator: " · ")
        let title = item.status == .draft ? L("inbox.notify.draft", from) : L("inbox.notify.needsYou", from)
        model?.notifier.postInbox(title: title, body: item.title, itemID: item.id, aiActions: Self.offersAI(item))
        // 手机上（ntfy）也能直接点 AI 自动回复 / AI 拟回复。
        let actions = Self.offersAI(item) ? [
            PushAction(label: L("inbox.action.aiAuto"), command: PushReply.Command(auto: true, itemID: item.id).text),
            PushAction(label: L("inbox.action.aiDraft"), command: PushReply.Command(auto: false, itemID: item.id).text),
        ] : []
        let push: (String?) -> Void = { [weak self] link in
            self?.model?.push.notice(.notice(title: title, body: item.title, source: Inbox.origin(item), url: link ?? item.link,
                                             actions: actions), key: item.id)
        }
        // 要往手机推送时，先在 Slack 里给自己发一条确认私信（开了的话），推送点开直接到它，回 1 / 2 就行。
        if Self.offersAI(item), let model, model.slack.confirmsInSlack, model.push.wouldNotify() {
            model.slack.confirm(item, completion: push)
        } else {
            push(nil)
        }
        AssistantDiag.log("inbox: \(item.status.rawValue) from \(item.source)")
    }

    /// 你点了「AI 自动回复」、还没有结果的条目（只记在内存里）。
    private var autoRequested: Set<String> = []

    private func remindSent(_ item: InboxItem) {
        let from = ([Inbox.origin(item)] + [item.sender].compactMap { $0 }).joined(separator: " · ")
        let title = L("inbox.notify.autoSent", from)
        let body = String((item.reply?.isEmpty == false ? item.reply ?? "" : item.title).prefix(300))
        model?.notifier.postInbox(title: title, body: body, itemID: item.id)
        model?.push.notice(.notice(title: title, body: body, source: Inbox.origin(item), url: item.link), key: item.id + ":sent")
        AssistantDiag.log("inbox: auto reply sent for \(item.id)")
    }

    private func remind(_ notice: Inbox.Notice) {
        model?.notifier.postInbox(title: notice.title, body: notice.body, itemID: nil)
        model?.push.notice(.notice(title: notice.title, body: notice.body, source: "CC Desk", url: notice.link),
                           key: notice.title)
    }

    // MARK: 写入（CC Desk 自己的条目，如定时任务）

    func add(_ item: InboxItem) {
        do {
            try db?.save(item)
        } catch {
            AssistantDiag.log("inbox: write failed: \(error)")
        }
        poll()
    }

    // MARK: 你的处理

    /// 写入它的会话还在（或是后台任务写的）：可以把回复 / 指示交给它。
    func canRespond(_ item: InboxItem) -> Bool {
        assumeRespondable || terminal(for: item) != nil || model?.scheduler.canHandOff(item) == true
            || Self.botHandling(item) != nil  // 在机器人手里（助理 / 开发）：批准 / 插话叫醒它
    }

    /// 截图检查界面时（`--inbox-snapshot`）当作会话都还在。
    var assumeRespondable = false

    /// 截图检查界面时直接读一遍数据库。
    func loadForSnapshot() {
        db = try? InboxStore.open()
        reload()
    }

    private func terminal(for item: InboxItem) -> EmbeddedTerminal? {
        guard let id = item.terminalID.flatMap(UUID.init(uuidString:)) else { return nil }
        return model?.pool.terminal(id)
    }

    /// 把回复（批准 / 改过的）或你的话交给那个会话：开着的终端会话直接发进去（它正忙时排在它的输入队列里）；
    /// 后台任务写的接着那个会话再跑一次，它的回答回到这一条的对话里。你说的也记进对话。
    func respond(_ item: InboxItem, _ response: Inbox.Response) {
        let text = Inbox.message(response, for: item)
        if let bot = Self.botHandling(item) {
            awaiting[item.id] = true
            // 你的话（批准、指示、thread 里接着说的）算主人本人叫醒；别人在线程里又说的不算。
            let fromOwner: Bool
            if case .incoming = response { fromOwner = false } else { fromOwner = true }
            wakeAssistant(item, text: text, bot: bot, fromOwner: fromOwner)
        } else if let terminal = terminal(for: item) {
            // 那个会话休眠 / 已结束了（终端里只剩 shell）：先接上，等它起来再把话发进去。
            if let model, let row = model.row(forTerminal: terminal.id), row.session.status == .ended {
                model.resumeEnded(row)
                DispatchQueue.main.asyncAfter(deadline: .now() + 10) { terminal.send(text: text, submit: true) }
            } else {
                terminal.send(text: text, submit: true)
            }
        } else if let handOff = model?.scheduler.handOff(item, message: text) {
            awaiting[item.id] = handOff == .queued
        } else {
            return
        }
        switch response {
        case .send(let reply): addMessage(InboxMessage(itemID: item.id, role: .you, text: L("inbox.chat.approved", reply)))
        case .instruct(let words), .followUp(let words): addMessage(InboxMessage(itemID: item.id, role: .you, text: words))
        case .incoming: break  // 对方的话已经并进正文，对话里照常显示
        }
        handedOff[item.id] = Date()
        AssistantDiag.log("inbox: handed \(response.isSend ? "reply" : "instruction") to session for \(item.source)")
    }

    /// 这一条交给过的会话还在（开着，或休眠了能接上），或者在助理手里：新消息可以直接交给它。
    func hasSession(_ item: InboxItem) -> Bool { terminal(for: item) != nil || Self.botHandling(item) != nil }

    // MARK: 助理（机器人）

    /// 在对方最新那条 Slack 消息上加 / 去表情（用你的账号，和你自己点的一样）。条目的链接指向最新那条。
    static func react(_ item: InboxItem, remove: String? = nil, add: String? = nil) {
        guard (item.platform ?? item.source).lowercased() == "slack", let tool = SlackListen.executable(),
              let (channel, ts) = slackTarget(item) else { return }
        DispatchQueue.global(qos: .utility).async {
            if let remove { _ = ProcessRunner.capture(tool, ["message", "react", "remove", channel, ts, remove], environment: nil, cwd: nil, timeout: 30, maxOutputBytes: 20_000) }
            if let add { _ = ProcessRunner.capture(tool, ["message", "react", "add", channel, ts, add], environment: nil, cwd: nil, timeout: 30, maxOutputBytes: 20_000) }
        }
    }

    /// 链接 …/archives/<频道>/p<16 位> → (频道, ts)；没有链接用条目 id（slack:<频道>:<ts>）。
    static func slackTarget(_ item: InboxItem) -> (String, String)? {
        if let link = item.link, let r = link.range(of: "/archives/") {
            let parts = link[r.upperBound...].split(separator: "/")
            if parts.count >= 2, parts[1].hasPrefix("p") {
                let digits = parts[1].dropFirst().prefix { $0.isNumber }
                if digits.count > 6 {
                    return (String(parts[0]), String(digits.dropLast(6)) + "." + String(digits.suffix(6)))
                }
            }
        }
        let p = item.id.split(separator: ":")
        return p.count == 3 && p[0] == "slack" ? (String(p[1]), String(p[2])) : nil
    }

    /// 别人发来的新消息要不要自动交给助理：关 / 只分类拟稿（能回的也不发）/ 自动回复（有把握的直接回，标「AI 代回」）。
    enum AutoMode: String { case off, draft, auto }
    static let autoModeKey = "inboxAssistantAuto"
    static var autoMode: AutoMode { AutoMode(rawValue: UserDefaults.standard.string(forKey: autoModeKey) ?? "") ?? .off }

    /// 自动交给助理、还没判断完的条目（判断完再决定提不提醒）。
    private var autoTriaged: Set<String> = []

    /// 新消息（对方说完以后）：开了自动的就交给助理分类处理。
    func autoTriage(_ item: InboxItem) {
        guard Self.autoMode != .off, Self.assistantHome() != nil, Self.offersAI(item) else { return }
        autoTriaged.insert(item.id)
        askAI(item, Self.autoMode == .auto ? .autoReply : .draft, triage: true)
    }

    static let assistantName = "助理"
    /// 条目在助理手里（taskID 上的标记）。
    static let assistantTag = "bot:助理"

    static func assistantHome() -> BotHome? { botHome(assistantName) }

    static func botHome(_ name: String) -> BotHome? { (try? BotHome.named(name, root: BotPaths.root())) ?? nil }

    /// 条目在哪个机器人手里（taskID 是 `bot:<名字>`，且这个机器人还在）。
    static func botHandling(_ item: InboxItem) -> String? {
        guard let tag = item.taskID, tag.hasPrefix("bot:") else { return nil }
        let name = String(tag.dropFirst(4))
        return botHome(name) != nil ? name : nil
    }

    /// 后台叫醒助理：对话键 inbox:<条目 id>（同一线程 / 同一个人的消息是同一条，接着同一个会话）。
    /// 它跑完的结论回到这一条的对话里。回复是它用 slackeye / ccdesk inbox 发的，所以带 --replies-via-tool。
    private func wakeAssistant(_ item: InboxItem, text: String, bot: String = InboxModel.assistantName, fromOwner: Bool = false) {
        guard let home = Self.botHome(bot) else {
            agentReplied(item.id, text: L("inbox.ai.assistant.missing"), failed: true)
            return
        }
        let tmp = home.directory.appendingPathComponent("tmp", isDirectory: true)
        try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        let safe = item.id.replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: ":", with: "_")
        let file = tmp.appendingPathComponent("inbox-\(safe)-\(Int(Date().timeIntervalSince1970 * 1000)).md")
        do { try text.write(to: file, atomically: true, encoding: .utf8) } catch {
            agentReplied(item.id, text: "\(error)", failed: true)
            return
        }
        var args = ["bot", "wake", bot, "--key", "inbox:" + item.id, "--source", (item.platform ?? "inbox").lowercased(),
                    "--text-file", file.path, "--replies-via-tool"]
        if let link = item.link { args += ["--source-url", link] }
        if fromOwner {
            args += ["--from", BotCLI.ownerFrom, "--from-name", L("inbox.ai.owner")]
        } else if let sender = item.sender {
            args += ["--from-name", sender]
        }
        let cli = CLICommand.binDirectory.appendingPathComponent("ccdesk").path
        let id = item.id
        // 不点表情（12-18 主人：开始的 👀、做完的 ✅ 都去掉）。
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = ProcessRunner.capture(cli, args, environment: nil, cwd: nil, timeout: 2 * 3600, maxOutputBytes: 400_000)
            var final = "", failed = true
            if case .exited(let out) = result {
                let last = out.stdout.split(separator: "\n").last.map(String.init) ?? ""
                if let data = last.data(using: .utf8), let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                    failed = (obj["ok"] as? Bool) != true
                    final = (obj["final"] as? String) ?? ""
                    if failed { final = (obj["error"] as? String) ?? out.stderr }
                } else {
                    final = out.stderr.isEmpty ? out.stdout : out.stderr
                }
            } else {
                final = L("inbox.ai.assistant.timeout")
            }
            try? FileManager.default.removeItem(at: file)
            DispatchQueue.main.async {
                guard let self else { return }
                let quiet = self.autoTriaged.remove(id) != nil
                self.agentReplied(id, text: String(final.suffix(6000)), failed: failed, quiet: quiet)
                // 自动分类的：判断完只在需要你（拟了稿 / 要你定）时提醒；直接回了的告诉一声；不用回的不打扰
                // 不在别人的消息上点表情（12-18 主人：👀、✅ 都去掉，看起来像你本人点的）；只顺手去掉以前点过的 👀
                if let latest = self.db?.item(id), [.replied, .done, .skipped].contains(latest.status) {
                    Self.react(latest, remove: "eyes")
                }
                if quiet, let latest = self.db?.item(id) {
                    if failed || latest.status == .needsYou || latest.status == .draft { self.remind(latest, force: true) }
                    else if latest.status == .replied { self.remindSent(latest) }
                }
            }
        }
    }

    /// 能不能在这里直接回复（Slack 的消息，且装了 slackeye）。
    func canReplyDirectly(_ item: InboxItem) -> Bool {
        SlackListen.replyArguments(for: item, text: "x") != nil && SlackListen.executable() != nil
    }

    /// 直接回复：你打的字原样用 slackeye 发到 Slack，不经过任何模型。发出去的这句由实时消息带回来显示在对话里。
    /// `completion` 在主线程：nil 为成功，否则是出错信息。
    func replyDirectly(_ item: InboxItem, text: String, completion: @escaping (String?) -> Void) {
        guard let args = SlackListen.replyArguments(for: item, text: text), let tool = SlackListen.executable() else {
            return completion(L("inbox.direct.unavailable"))
        }
        DispatchQueue.global(qos: .userInitiated).async {
            let result = ProcessRunner.capture(tool, args, environment: nil, cwd: nil, timeout: 30, maxOutputBytes: 20_000)
            var failure: String?
            if case .exited(let out) = result {
                if out.status != 0 {
                    let detail = (out.stderr.isEmpty ? out.stdout : out.stderr).trimmingCharacters(in: .whitespacesAndNewlines)
                    failure = detail.isEmpty ? L("inbox.direct.failed") : String(detail.suffix(200))
                }
            } else {
                failure = L("inbox.direct.failed")
            }
            AssistantDiag.log("inbox: direct reply to \(item.id) \(failure == nil ? "sent" : "failed")")
            DispatchQueue.main.async { completion(failure) }
        }
    }

    /// 让 AI 处理这一条：新开一个 Claude 会话（侧栏里看得到，可以随时进去干预），把这一条交给它，
    /// 并把会话记在条目上——之后的「批准并回复」「和它对话」「转到会话」都走这个会话。
    func askAI(_ item: InboxItem, _ request: Inbox.AIRequest, extra: String? = nil, triage: Bool = false) {
        guard let model, let db else { return }
        // 有「助理」机器人时一律先交给它（后台叫醒，同一条接着同一个会话）：它是总调度，要查的派「查问题」，要改代码的派「开发」，
        // 简单的自己做。你自己 @自己交代的事（.command）也一样，只是不用请示、你点了名的交给点名的那个（12-18 主人定）。
        // 没有助理时照旧开交互式会话。
        // 你自己 @自己交代时点了本地机器人的名字（「鲁班做一下…」）：直接交给它，它自己在 thread 里回你，
        // 后续 thread 里的话也直接给它，不经过助理。没点名的才交给助理调度。12-18 主人定。
        if request == .command, let bot = BotNaming.named(in: item.title + "\n" + item.body) {
            let prompt = L("inbox.ai.bot.command") + "\n\n"
                + Inbox.aiPrompt(request, for: item, cli: CLICommand.binDirectory.appendingPathComponent("ccdesk").path)
                + (extra.map { "\n" + L("inbox.ai.extra", $0) } ?? "")
            var owned = item
            owned.taskID = "bot:" + bot
            _ = try? db.save(owned)
            autoRequested.remove(item.id)
            handedOff[item.id] = Date()
            awaiting[item.id] = true
            addMessage(InboxMessage(itemID: item.id, role: .you, text: L("inbox.ai.asked.bot", bot)))
            wakeAssistant(owned, text: prompt, bot: bot, fromOwner: true)
            AssistantDiag.log("inbox: handed command \(item.id) to bot \(bot)")
            return
        }
        if Self.assistantHome() != nil {
            let prompt = L("inbox.ai.assistant.head") + (request == .command ? "\n" + L("inbox.ai.assistant.command") : "")
                + (triage ? "\n" + (request == .autoReply ? L("inbox.ai.assistant.triage.auto", item.id) : L("inbox.ai.assistant.triage.draft", item.id)) : "") + "\n\n"
                + Inbox.aiPrompt(request, for: item, cli: CLICommand.binDirectory.appendingPathComponent("ccdesk").path)
                + (extra.map { "\n" + L("inbox.ai.extra", $0) } ?? "")
            var owned = item
            owned.taskID = Self.assistantTag
            _ = try? db.save(owned)
            if request == .autoReply { autoRequested.insert(item.id) } else { autoRequested.remove(item.id) }
            handedOff[item.id] = Date()
            awaiting[item.id] = true
            addMessage(InboxMessage(itemID: item.id, role: .you,
                                    text: request == .draft ? L("inbox.ai.asked.draft")
                                        : request == .command ? L("inbox.ai.asked.command") : L("inbox.ai.asked.auto")))
            wakeAssistant(owned, text: prompt, fromOwner: request == .command)
            AssistantDiag.log("inbox: asked assistant bot to \(request) \(item.id)")
            return
        }
        let directory = request == .command ? Inbox.commandDirectory() : Inbox.aiDirectory()
        try? FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        let prompt = Inbox.aiPrompt(request, for: item, cli: CLICommand.binDirectory.appendingPathComponent("ccdesk").path)
            + (extra.map { "\n" + L("inbox.ai.extra", $0) } ?? "")
        let launch = Inbox.aiLaunchCommand(prompt: prompt, model: request == .command ? Inbox.commandModel : Inbox.aiModel)
        guard let tid = model.newSession(cwd: directory, kind: .claude, command: launch, select: false) else { return }
        var owned = item
        owned.terminalID = tid.uuidString
        _ = try? db.save(owned)
        if request == .autoReply { autoRequested.insert(item.id) } else { autoRequested.remove(item.id) }
        handedOff[item.id] = Date()
        addMessage(InboxMessage(itemID: item.id, role: .you,
                                text: request == .draft ? L("inbox.ai.asked.draft")
                                    : request == .command ? L("inbox.ai.asked.command") : L("inbox.ai.asked.auto")))
        AssistantDiag.log("inbox: asked AI to \(request) \(item.id) in \(tid.uuidString)")
    }

    /// 通知上点的「AI 自动回复 / AI 拟回复」：条目还在、还没交给别的会话时才处理。
    /// 返回 false：这一条已经不在等你（处理过了、已经有会话在管）。
    @discardableResult
    func askAI(id: String, _ request: Inbox.AIRequest) -> Bool {
        guard let item = db?.item(id), Self.offersAI(item) else { return false }
        askAI(item, request)
        return true
    }

    /// 可以交给 AI 处理：别人从某个平台发来、还在等你、没有会话或定时任务在管的。
    static func offersAI(_ item: InboxItem) -> Bool {
        item.platform != nil && item.status == .needsYou && item.terminalID == nil && item.taskID == nil
    }

    /// 这一条的对话（第一次看时从数据库读）。
    func messages(for id: String) -> [InboxMessage] {
        if let cached = conversations[id] { return cached }
        let loaded = db?.messages(for: id) ?? []
        DispatchQueue.main.async { [weak self] in
            if self?.conversations[id] == nil { self?.conversations[id] = loaded }
        }
        return loaded
    }

    private func addMessage(_ message: InboxMessage) {
        var saved = message
        do {
            if let db { saved = try db.addMessage(message) }
        } catch {
            AssistantDiag.log("inbox: cannot save a message: \(error)")
        }
        if conversations[message.itemID] != nil {
            conversations[message.itemID]?.append(saved)
        } else {
            conversations[message.itemID] = db?.messages(for: message.itemID) ?? [saved]
        }
    }

    /// 后台任务处理完你的话：回答记进对话；你没在看这一条时提醒一下。
    func agentReplied(_ id: String, text: String, failed: Bool, quiet: Bool = false) {
        awaiting[id] = nil
        let body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        addMessage(InboxMessage(itemID: id, role: failed ? .error : .agent,
                                text: failed ? L("inbox.chat.failed", body) : (body.isEmpty ? L("inbox.chat.empty") : body)))
        poll()
        let viewing = window?.isKeyWindow == true && selection == id
        if !viewing, !quiet, let item = byID[id] {
            model?.notifier.postInbox(title: L("inbox.chat.notify", item.source), body: String(body.prefix(200)), itemID: id)
        }
    }

    func setStatus(_ item: InboxItem, _ status: InboxItem.Status) {
        var updated = item
        updated.status = status
        updated.updatedAt = Date()
        add(updated)
    }

    func delete(_ item: InboxItem) {
        try? db?.delete(item.id)
        poll()
    }

    func open(_ item: InboxItem) {
        guard let link = item.link, let url = URL(string: link) else { return }
        NSWorkspace.shared.open(url)
    }

    /// 转到写入它的会话（主窗口里选中）。
    func goToSession(_ item: InboxItem) {
        guard let id = item.terminalID.flatMap(UUID.init(uuidString:)), let model, let row = model.row(forTerminal: id) else { return }
        model.revealMainWindow?()
        model.activateRevealing(row)
    }

    // MARK: 窗口

    func showWindow(select id: String? = nil) {
        if let id, !id.isEmpty {
            selection = id
            if let item = byID[id] { filter = Inbox.needsAttention(item.status) ? .attention : .all }
        }
        if let window {
            if window.isMiniaturized { window.deminiaturize(nil) }
            window.makeKeyAndOrderFront(nil)
        } else if let model {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1120, height: 680),
                                  styleMask: [.titled, .closable, .miniaturizable, .resizable],
                                  backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.isRestorable = false
            window.tabbingMode = .disallowed
            window.identifier = NSUserInterfaceItemIdentifier("inbox")
            window.title = L("inbox.title")
            window.minSize = NSSize(width: 960, height: 480)
            let content = NSHostingView(rootView: InboxWindowContent(inbox: self, model: model).uiScaleRoot())
            content.sizingOptions = []
            window.contentView = content
            if !window.setFrameUsingName("CCDeskInbox") { window.center() }
            window.setFrameAutosaveName("CCDeskInbox")
            self.window = window
            window.makeKeyAndOrderFront(nil)
        }
        NSApp.activate(ignoringOtherApps: true)
    }
}

extension Inbox.Response {
    var isSend: Bool {
        if case .send = self { return true }
        return false
    }
}
