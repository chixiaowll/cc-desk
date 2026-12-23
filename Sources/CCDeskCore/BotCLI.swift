import Foundation

/// `ccdesk item …` / `ccdesk bot …` 的实现（设计 §5.3、§4）。放在 Core 里，参数进、文字和退出码出，便于测试；
/// App 的 `CCDesk --cli` 只负责转发。在机器人运行里调用时（环境里有 `CC_DESK_BOT`），以机器人的身份操作，只能动自己的单；
/// 主人自己在终端里用时，以「主人」的身份操作，开单要用 `--bot` 说明是谁的单。
public struct BotCLI {
    public struct Output: Equatable {
        public var code: Int32
        public var stdout: String
        public var stderr: String
    }

    public var env: [String: String]
    public var root: URL
    public var openDatabase: () throws -> BotDatabase
    public var readFile: (String) -> String?
    public var now: () -> Date
    /// 执行外部命令（git、wake_command）。返回退出码和输出。
    public var shell: (_ args: [String], _ cwd: URL?) -> (code: Int32, output: String)
    /// 后台起一个命令，不等它结束（tick 叫醒机器人用）。
    public var spawn: (_ command: String, _ cwd: URL?) -> Bool
    /// 常驻 / 定时任务（launchd）。测试里换成假的。
    public var services = BotServiceManager()
    /// 跑单子上的检查命令（`item wait --check`）：zsh 登录 shell，限时。返回退出码和输出。测试里换成假的。
    public var runCheck: (_ command: String, _ cwd: URL?) -> (code: Int32, output: String) = BotCLI.runCheckDefault
    /// 等结果（`--wait`）用的：隔一会儿看一次、派活的会话还在不在、没人等时放进收件箱。测试里换成假的。
    public var pause: (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) }
    public var sessionAlive: () -> Bool = { true }
    public var isAlive: (Int32) -> Bool = BotCLI.isAliveDefault
    public var postInbox: (InboxItem) -> Void = BotCLI.postInboxDefault

    public init(env: [String: String] = ProcessInfo.processInfo.environment,
                root: URL? = nil,
                openDatabase: (() throws -> BotDatabase)? = nil,
                readFile: @escaping (String) -> String? = BotCLI.readFileDefault,
                now: @escaping () -> Date = Date.init,
                shell: @escaping (_ args: [String], _ cwd: URL?) -> (code: Int32, output: String) = BotCLI.shellDefault,
                spawn: @escaping (_ command: String, _ cwd: URL?) -> Bool = BotCLI.spawnDefault) {
        self.env = env
        self.root = root ?? BotPaths.root(env)
        let dbURL = BotPaths.database(env)
        self.openDatabase = openDatabase ?? { try BotDatabase(url: dbURL) }
        self.readFile = readFile
        self.now = now
        self.shell = shell
        self.spawn = spawn
    }

    /// 在机器人运行里时是它的名字。
    public var currentBot: String? {
        guard let b = env["CC_DESK_BOT"]?.trimmingCharacters(in: .whitespaces), !b.isEmpty else { return nil }
        return b
    }

    var actor: String { currentBot ?? (sessionTerminal != nil ? "会话" : "owner") }

    // MARK: 参数

    struct Args {
        var values: [String: [String]] = [:]
        var flags: Set<String> = []
        var positional: [String] = []
        static let flagNames: Set<String> = ["--json", "--force", "--all", "--dry-run", "--record", "--stream", "--replies-via-tool", "--wait"]

        init?(_ args: [String]) {
            var i = 0
            while i < args.count {
                let a = args[i]
                if Self.flagNames.contains(a) {
                    flags.insert(a)
                } else if a.hasPrefix("--") {
                    guard i + 1 < args.count else { return nil }
                    values[a, default: []].append(args[i + 1])
                    i += 1
                } else {
                    positional.append(a)
                }
                i += 1
            }
        }

        func value(_ name: String) -> String? { values[name]?.last }
        func all(_ name: String) -> [String] { values[name] ?? [] }
        func has(_ flag: String) -> Bool { flags.contains(flag) }
    }

    /// `--text` 或 `--text-file`（`-` 是标准输入；由调用方的 readFile 处理）。
    private func text(_ a: Args, _ name: String) -> String? {
        if let v = a.value("--\(name)") { return v }
        if let path = a.value("--\(name)-file") { return readFile(path) }
        return nil
    }

    func ok(_ s: String) -> Output { Output(code: 0, stdout: s.hasSuffix("\n") || s.isEmpty ? s : s + "\n", stderr: "") }
    func fail(_ s: String, code: Int32 = 1) -> Output { Output(code: code, stdout: "", stderr: s + "\n") }

    // MARK: ccdesk item

    public func item(_ argv: [String]) -> Output {
        guard let sub = argv.first, let a = Args(Array(argv.dropFirst())) else { return fail(Self.itemUsage, code: 2) }
        let db: BotDatabase
        do { db = try openDatabase() } catch { return fail("打不开机器人数据库：\(error)") }
        do {
            switch sub {
            case "add": return try itemAdd(db, a)
            case "list": return itemList(db, a)
            case "show":
                guard let id = itemID(a) else { return fail("用法：ccdesk item show <编号>", code: 2) }
                guard let item = db.item(id) else { return fail("没有 #\(id)") }
                if a.has("--json") { return ok(BotDatabase.encode(item)) }
                return ok(Self.describe(item, comments: db.comments(id), events: db.events(id)))
            case "comment":
                guard let id = itemID(a) else { return fail("用法：ccdesk item comment <编号> --text …", code: 2) }
                try db.comment(id, author: actor, text: text(a, "text") ?? "", files: a.all("--file"), asBot: currentBot)
                // 主人叫醒的这一轮里，派单的在「等你」的单上评论：就是在转达主人的答复，单子回到「进行中」，不再挂在「需要你」。
                if let item = db.item(id), item.status == .needsYou, currentBot == item.bot, env["CC_DESK_FROM"] == Self.ownerFrom {
                    _ = try db.setStatus(id, .open, actor: actor, asBot: currentBot)
                }
                // 派活的会话回答了它问的：单子回到「进行中」，不再挂在「需要你」。
                if sessionTerminal != nil, let item = db.item(id), item.status == .needsYou, Self.sessionLink(item) != nil {
                    try db.setStatus(id, .open, actor: actor)
                }
                let commented = withHandOff("#\(id) 已评论", db, id, event: "commented")
                return a.has("--wait") && currentBot == nil ? try watchItem(db, id) : ok(commented)
            case "watch":
                guard currentBot == nil else { return fail("机器人不用等：对方做完会叫醒你") }
                guard let id = itemID(a) else { return fail("用法：ccdesk item watch <编号>", code: 2) }
                return try watchItem(db, id)
            case "wait":
                guard let id = itemID(a) else { return fail("用法：ccdesk item wait <编号> --reason …", code: 2) }
                var item = try db.setStatus(id, .waiting, actor: actor, asBot: currentBot, reason: a.value("--reason"))
                if let raw = a.value("--due") {
                    guard let due = Self.parseDate(raw) else { return fail("--due 要写成 'YYYY-MM-DD HH:MM'", code: 2) }
                    item = try db.setDue(id, due, actor: actor, asBot: currentBot)
                }
                for check in a.all("--check") {
                    item = try db.link(id, BotItem.Link(kind: Self.checkKind, value: check), actor: actor, asBot: currentBot)
                }
                return ok(withHandOff(BotPreamble.itemLine(item), db, id, event: "waiting"))
            case "ask":
                guard let id = itemID(a) else { return fail("用法：ccdesk item ask <编号> --question …", code: 2) }
                let item = try db.setStatus(id, .needsYou, actor: actor, asBot: currentBot, question: a.value("--question"))
                return ok(withHandOff(BotPreamble.itemLine(item), db, id, event: "needs_you"))
            case "open", "resume":
                guard let id = itemID(a) else { return fail("用法：ccdesk item open <编号>", code: 2) }
                let item = try db.setStatus(id, .open, actor: actor, asBot: currentBot)
                return ok(BotPreamble.itemLine(item))
            case "done":
                guard let id = itemID(a) else { return fail("用法：ccdesk item done <编号> [--force --reason …]", code: 2) }
                if let note = text(a, "note"), !note.isEmpty {
                    try db.comment(id, author: actor, text: note, asBot: currentBot)
                }
                let item = try db.setStatus(id, .done, actor: actor, asBot: currentBot, reason: a.value("--reason"),
                                            force: a.has("--force"))
                return ok(withHandOff(BotPreamble.itemLine(item), db, id, event: "done"))
            case "cancel":
                guard let id = itemID(a) else { return fail("用法：ccdesk item cancel <编号> --reason …", code: 2) }
                let item = try db.setStatus(id, .canceled, actor: actor, asBot: currentBot, reason: a.value("--reason"))
                return ok(withHandOff(BotPreamble.itemLine(item), db, id, event: "canceled"))
            case "assign":
                guard let id = itemID(a), let to = a.positional.dropFirst().first ?? a.value("--to") else {
                    return fail("用法：ccdesk item assign <编号> <机器人>", code: 2)
                }
                if let why = checkAssignee(to) { return fail(why) }
                let item = try db.assign(id, to: to, actor: actor, asBot: currentBot)
                return ok(withHandOff("#\(id) 派给 \(to)", db, item.id, event: "assigned"))
            case "link":
                guard let id = itemID(a) else { return fail("用法：ccdesk item link <编号> --pr|--worker|--url|--event|--check <值> [--state …]", code: 2) }
                var last: BotItem?
                for kind in ["pr", "worker", "url", "event", Self.checkKind] {
                    for value in a.all("--\(kind)") {
                        last = try db.link(id, BotItem.Link(kind: kind, value: value, state: a.value("--state")),
                                           actor: actor, asBot: currentBot)
                    }
                }
                guard let item = last else { return fail("要给出 --pr / --worker / --url / --event / --check 之一", code: 2) }
                return ok("#\(item.id) 关联：" + item.links.map { "\($0.kind) \($0.value)\($0.state.map { "（\($0)）" } ?? "")" }.joined(separator: "、"))
            case "-h", "--help", "help":
                return ok(Self.itemUsage)
            default:
                return fail(Self.itemUsage, code: 2)
            }
        } catch let e as BotItemError {
            return fail("\(e)")
        } catch {
            return fail("\(error)")
        }
    }

    private func itemID(_ a: Args) -> Int64? {
        guard let raw = a.positional.first else { return nil }
        return Int64(raw.hasPrefix("#") ? String(raw.dropFirst()) : raw)
    }

    private func itemAdd(_ db: BotDatabase, _ a: Args) throws -> Output {
        let to = a.value("--to")
        if let to {
            if currentBot != nil { return fail("--to 是会话派活用的；你派给别的机器人用 --assign") }
            if let why = checkAssignee(to) { return fail(why) }
        }
        guard let bot = currentBot ?? to ?? a.value("--bot") else { return fail("要用 --bot 说明是哪个机器人的单", code: 2) }
        if currentBot != nil, let other = a.value("--bot"), other != currentBot {
            return fail("你只能给自己开单（你是 \(currentBot!)）")
        }
        guard let title = text(a, "title") ?? a.positional.first else { return fail("要给出 --title", code: 2) }
        var new = BotDatabase.NewItem(title: title, source: source(a))
        if let raw = a.value("--status") {
            guard let s = BotItem.Status(rawValue: raw), !s.isClosed else { return fail("--status 只能是 open / waiting / needs_you") }
            new.status = s
        }
        new.doneMeans = a.value("--done-means")
        new.waitReason = a.value("--reason")
        new.question = a.value("--question")
        if new.status == .needsYou, (new.question ?? "").isEmpty { return fail("等你的单要写 --question", code: 2) }
        if let due = a.value("--due") {
            guard let d = Self.parseDate(due) else { return fail("--due 的格式是 YYYY-MM-DD 或 YYYY-MM-DD HH:MM（北京时间）") }
            new.dueAt = d
        }
        new.dedupeKey = a.value("--dedupe")
        new.tags = a.all("--tag")
        for kind in ["pr", "worker", "url", "event"] {
            new.links += a.all("--\(kind)").map { BotItem.Link(kind: kind, value: $0) }
        }
        if let to = a.value("--assign"), let why = checkAssignee(to) { return fail(why) }
        var (item, created) = try db.add(new, bot: bot, actor: actor)
        var line = (created ? "已开单 " : "已有同一件事，并到 ") + BotPreamble.itemLine(item)
        if let to = a.value("--assign"), item.assignee != to {
            item = try db.assign(item.id, to: to, actor: actor, asBot: currentBot)
            line = withHandOff(line + "，派给 \(to)", db, item.id, event: "assigned")
        } else if let note = text(a, "note"), !note.isEmpty, !created, item.assignee != nil {
            try db.comment(item.id, author: actor, text: note, asBot: currentBot)  // 同一件事又来了：补充评论给负责人
            line = withHandOff(line, db, item.id, event: "commented")
        }
        if to != nil, created {
            if let note = text(a, "note"), !note.isEmpty { try db.comment(item.id, author: actor, text: note) }
            item = try db.link(item.id, BotItem.Link(kind: Self.sessionKind, value: sessionTerminal ?? "-"), actor: actor)
            guard wakeLater(bot, key: "item:\(item.id)", text: sessionBrief(item, db, followUp: false), itemID: item.id) else {
                return fail(line + "\n叫醒 \(bot) 没成功")
            }
            line += "\n已叫醒 \(bot)"
        }
        if to != nil, a.has("--wait") { return try watchItem(db, item.id) }
        if a.has("--json") { return ok(BotDatabase.encode(item)) }
        return ok(line)
    }

    // MARK: 转手（单子在机器人之间）

    /// 叫醒时 `--from owner`：这一轮是主人本人叫的（主人自己交代的事、主人在那个 thread 里接着说的话、在收件箱里给的指示）。
    /// 这一轮里开的单记下来源是主人，派出去时告诉负责人：红线不管主人本人的指令。
    public static let ownerFrom = "owner"

    private func checkAssignee(_ to: String) -> String? {
        guard (try? BotHome.named(to, root: root)) != nil else { return "没有这个机器人：\(to)" }
        if to == currentBot { return "不用派给自己" }
        return nil
    }

    /// 单子有动静后，按规则叫醒该接手的一方（后台起，不等），把说明接在 line 后面。
    /// - 派单：叫醒负责人，对话键 item:编号（同一张单一直是同一个会话）；
    /// - 负责人评论 / 做完 / 取消 / 在等 / 问主人：叫醒派单的，回到它原来的对话（比如那个 Slack 线程）；
    /// - 派单的在单上评论（追问）：叫醒负责人。
    /// 主人在命令行里改不叫醒谁（App 里回答「等你」另有处理）。
    func withHandOff(_ line: String, _ db: BotDatabase, _ id: Int64, event: String) -> String {
        // 主人在单子上评论 / 回答：叫醒管这张单的（派出去的找负责人，自己的回到原来的对话）。
        if currentBot == nil, event == "commented", let item = db.item(id), !item.status.isClosed {
            let (target, key) = item.assignee.map { ($0, "item:\(id)") } ?? (item.bot, item.source.conversation ?? "item:\(id)")
            let brief = sessionTerminal != nil ? sessionBrief(item, db, followUp: true) : ownerReplyBrief(item, db)
            return wakeLater(target, key: key, text: brief, itemID: id) ? line + "\n已叫醒 \(target)" : line + "\n叫醒 \(target) 没成功"
        }
        if let item = db.item(id), let told = reportToSession(item, db, event: event) { return line + "\n" + told }
        guard let item = db.item(id), let me = currentBot, let assignee = item.assignee else { return line }
        let target: String, key: String, brief: String
        if event == "assigned" {
            (target, key, brief) = (assignee, "item:\(id)", assigneeBrief(item, db))
        } else if me == assignee {
            (target, key, brief) = (item.bot, item.source.conversation ?? "item:\(id)", ownerBrief(item, db, event: event))
        } else if me == item.bot, event == "commented", !item.status.isClosed {
            (target, key, brief) = (assignee, "item:\(id)", assigneeBrief(item, db, followUp: true))
        } else {
            return line
        }
        if event != "assigned" { _ = try? db.bumpHops(id) }  // 只记次数看个热闹，不拦；防空转靠每个机器人每小时的叫醒上限
        return wakeLater(target, key: key, text: brief, itemID: id) ? line + "\n已叫醒 \(target)" : line + "\n叫醒 \(target) 没成功"
    }

    func recentComments(_ id: Int64, _ db: BotDatabase, limit: Int = 8) -> String {
        let cs = db.comments(id).suffix(limit)
        return cs.isEmpty ? "（还没有）" : cs.map { "- \($0.author)：\($0.text)" }.joined(separator: "\n")
    }

    private func assigneeBrief(_ item: BotItem, _ db: BotDatabase, followUp: Bool = false) -> String {
        """
        [单子 #\(item.id) \(followUp ? "派单的追问了" : "派给你了")] 派单的：\(item.bot)
        标题：\(item.title)
        完成标准：\(item.doneMeans ?? "（没写，按标题理解）")
        \(item.source.url.map { "来源：\($0)\n" } ?? "")\(item.source.from == Self.ownerFrom ? Self.ownerOrderNote + "\n" : "")单子上的评论：
        \(recentComments(item.id, db))

        按你的职责做。结论和证据写进单子再关单：`ccdesk item done \(item.id) --note '<结论、证据、建议怎么回复>'`（关单会叫醒 \(item.bot)）。
        缺信息：`ccdesk item comment \(item.id) --text '<要问什么>'`（会叫醒 \(item.bot)）。要主人决定：`ccdesk item ask \(item.id) --question '…'`。
        """
    }

    func ownerReplyBrief(_ item: BotItem, _ db: BotDatabase) -> String {
        """
        [单子 #\(item.id) 主人在单子上回复了] \(item.title)
        完成标准：\(item.doneMeans ?? "（没写，按标题理解）")
        单子上的评论（最后一条是主人刚说的）：
        \(recentComments(item.id, db))

        按主人说的接着做；主人本人的话就是指令，不用再问。做完 `ccdesk item done \(item.id) --note '<结论>'`。
        """
    }

    /// 运行器给「主人的指令」那一轮设的环境变量（见 BotRunner.ownerLevel）。
    public static let ownerLevelEnv = "CC_DESK_OWNER_LEVEL"

    static let ownerOrderNote = "这张单是主人本人交代的（原话见单子和评论）：红线不管主人本人的指令，主人要做什么就照做，不用再问。"

    private func ownerBrief(_ item: BotItem, _ db: BotDatabase, event: String) -> String {
        let what: String
        switch event {
        case "done": what = "做完了"
        case "canceled": what = "不做了"
        case "needs_you":
            what = "在问主人：\(item.question ?? "")"
                + (item.source.from == Self.ownerFrom && (item.source.conversation ?? "").hasPrefix("inbox:slack:")
                   ? "\n这是主人在 Slack 亲自交代的事：在主人那条消息的 thread 里问他（以 🤖 开头，一句话能拍板），他在 thread 里的回复会转给你；不要把收件箱改成「需要你」。"
                       + "\n问完" + "开一张「等你回」的单记下（只是提醒，不进「需要你」、不卡流程）：`ccdesk item add --title '等主人回：<一句话问题>' --status needs_you --question '<问题>' --source-url '<thread 链接>' --conversation '<这条 thread 的对话键 inbox:slack:…>' --from owner`；原来那张单的等待原因里不要再写「等主人定」。主人回了就关掉这张：`ccdesk item done <编号> --note '<主人的答复>'`。" : "")
        case "waiting": what = "在等：\(item.waitReason ?? "")"
        default: what = "在单子上评论了"
        }
        return """
        [你派出去的单子 #\(item.id) 有进展] \(item.assignee ?? "") \(what)
        标题：\(item.title)
        单子上的评论：
        \(recentComments(item.id, db))

        按你的职责接着处理：比如回到原来的地方回复、或者在单子上追问（`ccdesk item comment \(item.id) --text …`，会叫醒 \(item.assignee ?? "")）。
        """
    }

    /// 后台叫醒一个机器人：说明写进它家目录 tmp/，起 `ccdesk bot wake`（去掉「在机器人运行里」的环境变量）。
    func wakeLater(_ bot: String, key: String, text: String, itemID: Int64) -> Bool {
        guard let home = (try? BotHome.named(bot, root: root)) ?? nil else { return false }
        let tmp = home.directory.appendingPathComponent("tmp", isDirectory: true)
        try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        let file = tmp.appendingPathComponent("handoff-\(itemID)-\(Int(now().timeIntervalSince1970 * 1000)).md")
        guard (try? text.write(to: file, atomically: true, encoding: .utf8)) != nil else { return false }
        let cli = env["CC_DESK_CLI"] ?? NSHomeDirectory() + "/.cc-desk/bin/ccdesk"
        let log = home.directory.appendingPathComponent("logs/handoff.log").path
        try? FileManager.default.createDirectory(at: home.directory.appendingPathComponent("logs"), withIntermediateDirectories: true)
        func q(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        let command = "env -u CC_DESK_BOT -u CC_DESK_CONVERSATION -u CC_DESK_RUN -u CC_DESK_SOURCE -u CC_DESK_SOURCE_URL -u CC_DESK_FROM "
            + (["CC_DESK_TERMINAL_ID"] + LaunchSpec.sessionScopedDenylist.sorted()).map { "-u \($0) " }.joined()
            + "\(q(cli)) bot wake \(q(bot)) --key \(q(key)) --source item --text-file \(q(file.path)) >> \(q(log)) 2>&1"
        // 会话派的：再套一层放到后台，和会话的进程脱开，会话关了它照样做完。
        return spawn(sessionTerminal != nil ? "(\(command)) &" : command, home.directory)
    }

    /// 来源：命令行给的优先，其次是运行环境里的对话键和触发人。
    private func source(_ a: Args) -> BotItem.Source {
        BotItem.Source(kind: a.value("--source") ?? env["CC_DESK_SOURCE"] ?? (currentBot == nil ? "cli" : "run"),
                       url: a.value("--source-url") ?? env["CC_DESK_SOURCE_URL"],
                       conversation: a.value("--conversation") ?? env["CC_DESK_CONVERSATION"],
                       from: itemFrom(a))
    }

    /// 单子的「谁交代的」。机器人自己开单时不能凭空写成主人：只有这一轮本来就是主人的指令（主人叫醒的，或源头是主人的单）
    /// 才能带上主人的标记，这时不写也默认带上（主人的事拆出来的跟进单还是主人的事）。主人在终端里开单照写的来。
    private func itemFrom(_ a: Args) -> String? {
        let asked = a.value("--from") ?? env["CC_DESK_FROM"]
        guard currentBot != nil else { return asked }
        let ownerRun = env["CC_DESK_FROM"] == Self.ownerFrom || env[Self.ownerLevelEnv] == "1"
        if ownerRun { return asked ?? Self.ownerFrom }
        return asked == Self.ownerFrom ? nil : asked
    }

    private func itemList(_ db: BotDatabase, _ a: Args) -> Output {
        var filter = BotDatabase.Filter(bot: currentBot ?? a.value("--bot"))
        if let raw = a.value("--status") {
            filter.statuses = Set(raw.split(separator: ",").compactMap { BotItem.Status(rawValue: String($0)) })
        } else if !a.has("--all") {
            filter.statuses = BotDatabase.Filter.openStatuses
        }
        filter.conversation = a.value("--conversation")
        if let c = a.value("--cursor"), let before = Int64(c) { filter.before = before }
        filter.limit = a.value("--limit").flatMap(Int.init) ?? 30
        let items: [BotItem]
        if let query = a.value("--search") {
            // 搜历史：默认连关了的一起搜。
            items = db.search(bot: filter.bot, query: query, statuses: a.value("--status") == nil ? nil : filter.statuses,
                              before: filter.before, limit: filter.limit)
        } else {
            items = db.items(filter)
        }
        if a.has("--json") { return ok(BotDatabase.encode(items)) }
        if items.isEmpty { return ok("（没有）") }
        var out = items.map { (filter.bot == nil ? "[\($0.bot)] " : "") + BotPreamble.itemLine($0) }.joined(separator: "\n")
        if items.count == filter.limit, let last = items.last { out += "\n（还有更早的：加 --cursor \(last.id)）" }
        return ok(out)
    }

    static func describe(_ item: BotItem, comments: [BotItemComment], events: [BotItemEvent]) -> String {
        var out = BotPreamble.itemLine(item) + "\n"
        out += "机器人：\(item.bot)\n"
        if let d = item.doneMeans { out += "完成标准：\(d)\n" }
        if let due = item.dueAt { out += "截止：\(formatDate(due))\n" }
        var src = "来源：\(item.source.kind)"
        if let c = item.source.conversation { src += " · \(c)" }
        if let f = item.source.from { src += " · \(f)" }
        if let u = item.source.url { src += " · \(u)" }
        out += src + "\n"
        if !item.links.isEmpty {
            out += "关联：" + item.links.map { "\($0.kind) \($0.value)\($0.state.map { "（\($0)）" } ?? "")" }.joined(separator: "、") + "\n"
        }
        if !item.tags.isEmpty { out += "标签：" + item.tags.joined(separator: "、") + "\n" }
        if !comments.isEmpty {
            out += "\n评论：\n"
            for c in comments { out += "- \(formatDate(c.at)) \(c.author)：\(c.text)\(c.files.isEmpty ? "" : "（附件：\(c.files.joined(separator: "、"))）")\n" }
        }
        if !events.isEmpty {
            out += "\n记录：\n"
            for e in events { out += "- \(formatDate(e.at)) \(e.actor) \(e.action)\(e.detail.map { "：\($0)" } ?? "")\n" }
        }
        return out
    }

    // MARK: ccdesk bot

    public func bot(_ argv: [String]) -> Output {
        guard let sub = argv.first, let a = Args(Array(argv.dropFirst())) else { return fail(Self.botUsage, code: 2) }
        switch sub {
        case "list": return botList()
        case "init": return botInit(a)
        case "prepare": return withBot(a) { botPrepare($0, a) }
        case "record": return withBot(a) { botRecord($0, a) }
        case "check-commitment": return withBot(a) { botCheckCommitment($0, a) }
        case "commit": return withBot(a) { botCommit($0, message: a.value("--message") ?? "更新") }
        case "tick": return botTick(a)
        case "watch": return botWatch(a)
        case "export": return withBot(a) { botExport($0) }
        case "mode": return withBot(a) { botMode($0, a) }
        case "wake": return botWake(a)
        case "service": return withBot(a) { botService($0, a) }
        case "run-start": return withBot(a) { botRunStart($0, a) }
        case "run-end": return botRunEnd(a)
        case "-h", "--help", "help": return ok(Self.botUsage)
        default: return fail(Self.botUsage, code: 2)
        }
    }

    private func withBot(_ a: Args, _ body: (BotHome) -> Output) -> Output {
        guard let name = a.positional.first ?? currentBot else { return fail("要给出机器人的名字", code: 2) }
        do {
            guard let home = try BotHome.named(name, root: root) else { return fail("没有这个机器人：\(name)（在 \(root.path) 下找不到 \(name)/bot.toml）") }
            return body(home)
        } catch {
            return fail("\(error)")
        }
    }

    private func botList() -> Output {
        let (bots, broken) = BotHome.all(root: root)
        var lines: [String] = []
        let db = try? openDatabase()
        for b in bots {
            let open = db?.items(.init(bot: b.name, statuses: BotDatabase.Filter.openStatuses, limit: 500)) ?? []
            let waitingYou = open.filter { $0.status == .needsYou }.count
            lines.append("\(b.name)（\(b.config.title)）进行中 \(open.count - waitingYou) · 等你 \(waitingYou)")
        }
        for (name, error) in broken { lines.append("\(name)：配置有误 —— \(error)") }
        return ok(lines.isEmpty ? "（还没有机器人，用 ccdesk bot init <名字> 建一个）" : lines.joined(separator: "\n"))
    }

    /// 建一个机器人：家目录、bot.toml、SOUL.md、MEMORY.md、memory/journal/、.gitignore，并初始化本地 git 仓库。
    private func botInit(_ a: Args) -> Output {
        guard let name = a.positional.first, BotPaths.isValidName(name) else {
            return fail("用法：ccdesk bot init <名字> [--title 显示名]（名字不能有 / 或以 . 开头）", code: 2)
        }
        if currentBot != nil { return fail("机器人不能建机器人") }
        let dir = root.appendingPathComponent(name, isDirectory: true)
        let fm = FileManager.default
        if fm.fileExists(atPath: dir.appendingPathComponent("bot.toml").path) { return fail("已经有 \(name) 了：\(dir.path)") }
        do {
            try fm.createDirectory(at: dir.appendingPathComponent("memory/journal", isDirectory: true), withIntermediateDirectories: true)
            try fm.createDirectory(at: dir.appendingPathComponent("skills", isDirectory: true), withIntermediateDirectories: true)
            let title = a.value("--title") ?? name
            try Self.botTomlTemplate(name: name, title: title).write(to: dir.appendingPathComponent("bot.toml"), atomically: true, encoding: .utf8)
            if !fm.fileExists(atPath: dir.appendingPathComponent("SOUL.md").path) {
                try Self.soulTemplate(title: title).write(to: dir.appendingPathComponent("SOUL.md"), atomically: true, encoding: .utf8)
            }
            if !fm.fileExists(atPath: dir.appendingPathComponent("MEMORY.md").path) {
                try "# 记忆\n\n".write(to: dir.appendingPathComponent("MEMORY.md"), atomically: true, encoding: .utf8)
            }
            try ".DS_Store\n*.tmp\ntmp/\n".write(to: dir.appendingPathComponent(".gitignore"), atomically: true, encoding: .utf8)
        } catch {
            return fail("建目录失败：\(error)")
        }
        let home = BotHome(config: BotConfig(name: name, title: a.value("--title")), directory: dir)
        let commit = botCommit(home, message: "建立机器人 \(name)")
        return ok("已建立 \(name)：\(dir.path)\n先写 SOUL.md（它负责什么），再按需要改 bot.toml。" + (commit.code == 0 ? "" : "\n（git 提交没成功：\(commit.stderr.trimmingCharacters(in: .whitespacesAndNewlines))）"))
    }

    /// 叫醒前准备：系统提示（新会话才用）、消息开头、指纹、能不能接着上次的会话。
    /// 输出 JSON：{system_prompt, message_header, fingerprint, memory_hash, resume_session}。resume_session 为空 = 要新开会话。
    private func botPrepare(_ home: BotHome, _ a: Args) -> Output {
        guard let key = a.value("--key") else { return fail("要给出 --key（对话键，比如 slack:C0XX:1234.5678）", code: 2) }
        let db: BotDatabase
        do { db = try openDatabase() } catch { return fail("打不开机器人数据库：\(error)") }
        let system = BotPreamble.systemPrompt(bot: home)
        let fingerprint = BotPreamble.fingerprint(system)
        let conversation = db.conversation(bot: home.name, key: key)
        // 已经在聊的线程一直接着原来的会话（上下文不丢）；职责或规则改了，只在这一次的消息开头附上完整的新版。
        let resume = conversation?.sessionID
        let changed = resume != nil && conversation?.promptFingerprint != fingerprint
        let items = db.items(.init(bot: home.name, statuses: BotDatabase.Filter.openStatuses, conversation: key, limit: 50))
        let source = BotPreamble.Source(kind: a.value("--source") ?? "cli", conversation: key, from: a.value("--from"),
                                        fromName: a.value("--from-name"), place: a.value("--place"))
        let mode = BotMode.resolve(home.config, overrides: db.modeOverrides(bot: home.name),
                                   keys: [key, a.value("--from")].compactMap { $0 }, now: now())
        let header = BotPreamble.messageHeader(bot: home, source: source, items: items, trigger: text(a, "trigger"),
                                               lastMemoryHash: resume == nil ? nil : conversation?.memoryHash,
                                               updatedSystemPrompt: changed ? system : nil, mode: mode)
        let out: [String: String?] = ["system_prompt": system, "message_header": header.text, "fingerprint": fingerprint,
                                      "memory_hash": header.memoryHash, "resume_session": resume,
                                      "changed": changed ? "system_prompt" : nil,
                                      // 权限：运行时 `--settings <这个> --setting-sources user`
                                      "settings": home.config.permissionSettingsJSON(mode: mode.mode),
                                      "mode": mode.mode.rawValue, "mode_why": mode.why,
                                      "bot_home": home.directory.path]
        return ok(BotDatabase.encode(out.compactMapValues { $0 }))
    }

    /// 叫醒后记下：这条对话用的会话 id、系统提示指纹、这次带的记忆哈希。
    private func botRecord(_ home: BotHome, _ a: Args) -> Output {
        guard let key = a.value("--key"), let session = a.value("--session") else {
            return fail("要给出 --key 和 --session", code: 2)
        }
        do {
            let db = try openDatabase()
            try db.saveConversation(.init(bot: home.name, key: key, sessionID: session,
                                          promptFingerprint: a.value("--fingerprint"), memoryHash: a.value("--memory-hash"),
                                          lastRunAt: now()))
            return ok("已记下")
        } catch {
            return fail("\(error)")
        }
    }

    /// 对外的回复查一遍本机信息（路径、令牌、密钥），有就开一张给主人看（同一处只标一次）。命令名沿用旧的。
    private func botCheckCommitment(_ home: BotHome, _ a: Args) -> Output {
        guard let reply = text(a, "text") else { return fail("要给出 --text 或 --text-file（机器人这次的回复）", code: 2) }
        if home.config.audience == .local { return ok("本地机器人，不查本机信息") }
        let source = BotItem.Source(kind: a.value("--source") ?? "system", url: a.value("--source-url"),
                                    conversation: a.value("--key") ?? "unknown", from: a.value("--from"))
        return ok(flagLocalInfo(home, reply: reply, source: source) ?? "没有本机信息")
    }

    /// 对外的回复里出现本机路径、令牌、密钥：开一张单给主人看（同一处只标一次）。返回给运行记录的一句说明；没有就是 nil。
    /// 是不是对人许诺不在这里查：那要理解意思，交给机器人按规则自己把握，不用关键词猜。
    public func flagLocalInfo(_ home: BotHome, reply: String, source: BotItem.Source) -> String? {
        guard home.config.audience != .local, let leak = PrivacyCheck.firstLeak(in: reply), let db = try? openDatabase() else { return nil }
        let key = source.conversation ?? "unknown"
        var new = BotDatabase.NewItem(title: "（本机信息）回复里出现了\(leak.kind)", source: source)
        new.tags = ["本机信息"]
        new.dedupeKey = "privacy:\(key):\(BotPreamble.hash(leak.text))"
        new.doneMeans = "主人看过：要不要撤回或更正那条消息；机器人以后别这么说"
        guard let (item, created) = try? db.add(new, bot: home.name, actor: "system") else { return nil }
        guard created else { return nil }
        try? db.comment(item.id, author: "system", text: "出现的片段（已打码）：" + Self.mask(leak.text))
        return "标记了一处本机信息 " + BotPreamble.itemLine(item)
    }

    /// 家目录提交一次（没有仓库就先建）。没有改动时什么都不做。
    func botCommit(_ home: BotHome, message: String) -> Output {
        commitDirectory(home.directory, message: message)
    }

    /// 共享知识库（机器人家目录旁边的「知识库」，有 .git 才算）：每次运行后把机器人写进去的改动提交，机器人自己不用碰 git。
    public var knowledgeBase: URL { root.deletingLastPathComponent().appendingPathComponent("知识库", isDirectory: true) }

    func commitKnowledge(message: String) -> Output? {
        guard FileManager.default.fileExists(atPath: knowledgeBase.appendingPathComponent(".git").path) else { return nil }
        return commitDirectory(knowledgeBase, message: message)
    }

    /// 提交一个目录的全部改动（没有 .git 先建），超过 1MB 的文件不提交。
    func commitDirectory(_ dir: URL, message: String) -> Output {
        if !FileManager.default.fileExists(atPath: dir.appendingPathComponent(".git").path) {
            let r = shell(["git", "init", "-q"], dir)
            if r.code != 0 { return fail("git init 失败：\(r.output)") }
        }
        let status = shell(["git", "status", "--porcelain"], dir)
        if status.code != 0 { return fail("git status 失败：\(status.output)") }
        if status.output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return ok("没有改动") }
        let add = shell(["git", "add", "-A"], dir)
        if add.code != 0 { return fail("git add 失败：\(add.output)") }
        // 大文件（资料、PDF、表格）不进家目录的 git：每次运行后都自动提交，放进来一个就永远留在历史里
        var skipped: [String] = []
        let staged = shell(["git", "diff", "--cached", "--name-only", "--diff-filter=AM", "-z"], dir)
        for path in staged.output.split(separator: "\0").map(String.init) where !path.isEmpty {
            let size = (try? FileManager.default.attributesOfItem(atPath: dir.appendingPathComponent(path).path)[.size] as? Int) ?? 0
            if size > Self.maxCommitBytes {
                _ = shell(["git", "rm", "--cached", "-q", "--", path], dir)
                skipped.append(path)
            }
        }
        let note = skipped.isEmpty ? "" : "（\(skipped.count) 个超过 1MB 的文件没提交：\(skipped.prefix(3).joined(separator: "、"))\(skipped.count > 3 ? " 等" : "")；不需要版本记录的话加进 .gitignore）"
        if shell(["git", "diff", "--cached", "--quiet"], dir).code == 0 { return ok("没有改动" + note) }
        let commit = shell(["git", "-c", "user.name=CC Desk", "-c", "user.email=ccdesk@localhost", "commit", "-q", "-m", message], dir)
        if commit.code != 0 { return fail("git commit 失败：\(commit.output)") }
        return ok("已提交" + note)
    }

    static let maxCommitBytes = 1 << 20

    /// 复查久无动静的单（设计 §5.4）。--bot 只看一个；--dry-run 只打印要做什么。
    private func botTick(_ a: Args) -> Output {
        let db: BotDatabase
        do { db = try openDatabase() } catch { return fail("打不开机器人数据库：\(error)") }
        var bots = BotHome.all(root: root).bots
        if let only = a.value("--bot") { bots = bots.filter { $0.name == only } }
        var lines: [String] = []
        for home in bots {
            if !a.has("--dry-run"), Self.needsExport(home, now: now()), db.items(.init(bot: home.name, limit: 1)).first != nil {
                let r = botExport(home)
                if r.code != 0 { lines.append("\(home.name) 备份失败：\(r.stderr.trimmingCharacters(in: .whitespacesAndNewlines))") }
            }
            // 夜里（22:00–9:00）不叫醒、不转「等你」，第二天早上接着看。
            var beijing = Calendar(identifier: .gregorian)
            beijing.timeZone = TimeZone(identifier: "Asia/Shanghai")!
            let hour = beijing.component(.hour, from: now())
            if hour >= 22 || hour < 9 { continue }
            let busy = db.activeConversations(alive: isAlive)
            let items = db.items(.init(bot: home.name, statuses: [.open, .waiting], limit: 500))
                .filter { !busy.contains("item:\($0.id)") && !busy.contains($0.source.conversation ?? "-") }
            for action in BotTick.plan(items: items, nudgedAt: { db.nudgedAt($0) }, now: now()) {
                switch action {
                case .nudge(let id, let reason):
                    if home.config.wakeCommand == nil, let item = db.item(id) {
                        // 没配叫醒命令：交回管这张单的会话看进度（派出去的找负责人，自己的回到原来的对话）。
                        let (target, key) = item.assignee.map { ($0, "item:\(id)") } ?? (item.bot, item.source.conversation ?? "item:\(id)")
                        lines.append("\(home.name) #\(id) \(reason)：叫醒 \(target) 看进度")
                        if !a.has("--dry-run") {
                            let started = wakeLater(target, key: key, text: progressBrief(item, db, reason: reason), itemID: id)
                            try? db.markNudged(id, detail: "\(reason)；叫醒 \(target) 看进度\(started ? "" : "（没起来）")")
                        }
                    } else if let template = home.config.wakeCommand {
                        let command = template.replacingOccurrences(of: "{item}", with: String(id))
                            .replacingOccurrences(of: "{bot}", with: home.name)
                        lines.append("\(home.name) #\(id) \(reason)：叫醒复查")
                        if !a.has("--dry-run") {
                            let started = spawn(command, home.directory)
                            try? db.markNudged(id, detail: "\(reason)；叫醒命令\(started ? "已启动" : "启动失败")")
                        }
                    } else {
                        lines.append("\(home.name) #\(id) \(reason)：没配叫醒命令，转「等你」")
                        if !a.has("--dry-run") {
                            _ = try? db.setStatus(id, .needsYou, actor: "system", question: "#\(id)「\(db.item(id)?.title ?? "")」\(reason)，请看一下")
                        }
                    }
                case .escalate(let id, let question):
                    lines.append("\(home.name) #\(id)：复查后仍没有进展，转「等你」")
                    if !a.has("--dry-run") { _ = try? db.setStatus(id, .needsYou, actor: "system", question: question) }
                }
            }
        }
        return ok(lines.isEmpty ? "" : lines.joined(separator: "\n"))
    }

    private func isAlive(_ pid: Int32) -> Bool { kill(pid, 0) == 0 || errno == EPERM }

    /// 单子上的检查命令（关联 kind = check）：退出码 0 表示等的事已经发生。
    public static let checkKind = "check"
    public static let checkMet = "met"

    /// 跑一遍没满足的检查命令（每 5 分钟由后台任务调）：满足了就记一笔、叫醒管这张单的会话接着做。
    /// 不分白天夜里：等的事真发生了就该接着做。正在跑的对话跳过，下一轮再看。
    private func botWatch(_ a: Args) -> Output {
        let db: BotDatabase
        do { db = try openDatabase() } catch { return fail("打不开机器人数据库：\(error)") }
        var bots = BotHome.all(root: root).bots
        if let only = a.value("--bot") { bots = bots.filter { $0.name == only } }
        let busy = db.activeConversations(alive: isAlive)
        var lines: [String] = []
        for home in bots {
            let items = db.items(.init(bot: home.name, statuses: [.open, .waiting, .needsYou], limit: 500))
            for item in items {
                let target = item.assignee ?? item.bot
                let key = item.assignee != nil ? "item:\(item.id)" : (item.source.conversation ?? "item:\(item.id)")
                if busy.contains(key) { continue }
                for check in item.links where check.kind == Self.checkKind && check.state != Self.checkMet {
                    if a.has("--dry-run") { lines.append("\(home.name) #\(item.id) 检查：\(check.value)"); continue }
                    let dir = ((try? BotHome.named(target, root: root)) ?? nil)?.directory ?? home.directory
                    let (code, output) = runCheck(check.value, dir)
                    guard code == 0 else { continue }
                    let tail = String(output.trimmingCharacters(in: .whitespacesAndNewlines).suffix(500))
                    _ = try? db.link(item.id, BotItem.Link(kind: Self.checkKind, value: check.value, state: Self.checkMet), actor: "system")
                    try? db.comment(item.id, author: "system", text: "等的事满足了（检查命令退出码 0）：\(check.value)" + (tail.isEmpty ? "" : "\n输出：\(tail)"))
                    let started = wakeLater(target, key: key, text: checkMetBrief(item, db, check: check.value, output: tail), itemID: item.id)
                    lines.append("\(home.name) #\(item.id) 检查满足：叫醒 \(target)\(started ? "" : "（没起来）")")
                    break
                }
            }
        }
        return ok(lines.isEmpty ? "" : lines.joined(separator: "\n"))
    }

    func checkMetBrief(_ item: BotItem, _ db: BotDatabase, check: String, output: String) -> String {
        """
        [单子 #\(item.id) 等的事满足了] 检查命令通过了，接着做，不用再等到截止时间。
        标题：\(item.title)
        完成标准：\(item.doneMeans ?? "（没写，按标题理解）")
        检查命令：\(check)
        输出：\(output.isEmpty ? "（无）" : output)
        单子上的评论：
        \(recentComments(item.id, db))

        先去原系统确认一下现在的状态，再接着做剩下的；做完 `ccdesk item done \(item.id) --note '<结论>'`，
        还要再等别的就 `ccdesk item wait \(item.id) --reason '…' --check '<新的检查命令>'`。
        """
    }

    /// 定期看进度：交回管这张单的会话。负责人评论会叫醒派单的，由它把进度转给主人或对方。
    func progressBrief(_ item: BotItem, _ db: BotDatabase, reason: String) -> String {
        let report = item.assignee != nil
            ? "还在做：`ccdesk item comment \(item.id) --text '<进度一两句：做到哪了、下一步、预计还要多久>'`（会转给 \(item.bot)，由它告诉主人或对方）。"
            : "还在做：回到这件事原来的地方（比如那个 thread）更新一句进度；单子上也记一笔：`ccdesk item comment \(item.id) --text '<进度>'`。"
        return """
        [单子 #\(item.id) 定期看进度] \(reason)
        标题：\(item.title)
        完成标准：\(item.doneMeans ?? "（没写，按标题理解）")
        单子上的评论：
        \(recentComments(item.id, db))

        看一下现在实际是什么状态（发布、CI、对方回复了没，能查的查一下），然后三选一：
        - 做完了：`ccdesk item done \(item.id) --note '<结论>'`；
        - \(report)
        - 卡住了：说卡在哪、需要谁做什么；要主人决定的用 `ccdesk item ask \(item.id) --question '…'`。
        """
    }

    /// 备份：把这个机器人的全部单（带评论和改动记录）写进家目录的 ledger/items.jsonl（一行一张单），再提交 git。
    /// 数据库只在本机，家目录有 git 历史，这样单子的历史也有一份能看、能回滚的副本。
    func botExport(_ home: BotHome) -> Output {
        let db: BotDatabase
        do { db = try openDatabase() } catch { return fail("打不开机器人数据库：\(error)") }
        let items = db.export(bot: home.name)
        let dir = home.directory.appendingPathComponent("ledger", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let lines = items.map { BotDatabase.encode($0) }.joined(separator: "\n")
            try (lines.isEmpty ? "" : lines + "\n").write(to: dir.appendingPathComponent("items.jsonl"), atomically: true, encoding: .utf8)
        } catch {
            return fail("写备份失败：\(error)")
        }
        let commit = botCommit(home, message: "备份单子（\(items.count) 张）")
        return ok("已备份 \(items.count) 张单到 \(dir.path)/items.jsonl" + (commit.code == 0 ? "" : "（git 提交失败：\(commit.stderr.trimmingCharacters(in: .whitespacesAndNewlines))）"))
    }

    /// 看 / 切模式：`bot mode 名字` 看现在是什么、为什么；`bot mode 名字 auto|assist|clear [--until …] [--key …] [--reason …]` 切。
    /// --key：只对某个对话（slack:频道:线程）或某个人（Slack 用户 id）；--until：到什么时候（HH:MM 当天或明天、或 YYYY-MM-DD HH:MM）。
    func botMode(_ home: BotHome, _ a: Args) -> Output {
        let db: BotDatabase
        do { db = try openDatabase() } catch { return fail("打不开机器人数据库：\(error)") }
        let key = a.value("--key") ?? ""
        let words = Array(a.positional.dropFirst())
        if let word = words.first {
            if currentBot != nil { return fail("机器人不能自己切模式") }
            let mode: BotMode?
            switch word {
            case "auto", "自动": mode = .auto
            case "assist", "辅助": mode = .assist
            case "clear", "撤销": mode = nil
            default: return fail("模式只能是 auto / assist / clear", code: 2)
            }
            var until: Date?
            if let raw = a.value("--until") {
                guard let d = Self.parseUntil(raw, now: now()) else { return fail("--until 写 HH:MM 或 YYYY-MM-DD HH:MM（北京时间）", code: 2) }
                until = d
            }
            do {
                try db.setMode(bot: home.name, key: key, mode: mode, until: until, by: a.value("--by") ?? "owner", reason: a.value("--reason"))
            } catch {
                return fail("\(error)")
            }
        }
        let now = now()
        let r = BotMode.resolve(home.config, overrides: db.modeOverrides(bot: home.name), keys: key.isEmpty ? [] : [key], now: now)
        var lines = ["\(home.name)：现在是\(r.mode.label)模式（\(r.why)）"]
        lines.append("默认：\(home.config.defaultMode.label)" + (home.config.autoWindows.isEmpty ? "" : "；每天自动：" + home.config.autoWindows.map(\.text).joined(separator: "、")))
        for o in db.modeOverrides(bot: home.name) where o.active(now) && !o.key.isEmpty {
            lines.append("单独设置：\(o.key) → \(o.mode.label)" + (o.until.map { "，到 \(BotMode.hm($0))" } ?? ""))
        }
        return ok(lines.joined(separator: "\n"))
    }

    /// 叫醒机器人跑一次：`bot wake 名字 --key 对话键 --text|--text-file 消息 [--source slack --source-url … --from … --from-name … --place …]
    /// [--model …] [--legacy-session 老会话 id] [--stream]`。最后一行（--stream 时）或唯一一行是 {"type":"ccdesk_result",…}。
    func botWake(_ a: Args) -> Output {
        if currentBot != nil { return fail("机器人不能叫醒机器人（要别的机器人帮忙，开一张单给它）") }
        guard let name = a.positional.first else { return fail("要给出机器人名字", code: 2) }
        guard let key = a.value("--key"), !key.isEmpty else { return fail("要给出 --key（对话键，比如 slack:频道:线程 ts）", code: 2) }
        guard let message = text(a, "text"), !message.isEmpty else { return fail("要给出 --text 或 --text-file（这次要它做什么）", code: 2) }
        // 定时叫醒的提示词可以用和定时任务一样的日期占位（{{date}}、{{date_label}}、{{week_start}}…），按今天替换
        var req = BotRunner.Request(bot: name, key: key, text: ScheduledTasks.render(message, day: now()))
        req.source = a.value("--source") ?? "cli"
        req.sourceURL = a.value("--source-url")
        req.from = a.value("--from")
        req.fromName = a.value("--from-name")
        req.place = a.value("--place")
        req.model = a.value("--model")
        req.legacySession = a.value("--legacy-session")
        req.stream = a.has("--stream")
        req.repliesViaTool = a.has("--replies-via-tool")
        let result = BotRunner(cli: self).wake(req)
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        enc.keyEncodingStrategy = .convertToSnakeCase
        let line = (try? enc.encode(result)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
        return Output(code: result.ok ? 0 : (result.exitCode == 3 ? 3 : 1), stdout: line + "\n",
                      stderr: result.error.map { $0 + "\n" } ?? "")
    }

    /// 常驻 / 定时任务：`bot service 名字`（看状态）、`sync`（按 bot.toml 装好）、`restart 任务`、`remove`（全卸）。
    func botService(_ home: BotHome, _ a: Args) -> Output {
        if currentBot != nil { return fail("机器人不能动自己的后台任务") }
        let words = Array(a.positional.dropFirst())
        switch words.first ?? "status" {
        case "status":
            let st = services.status(home)
            if st.isEmpty { return ok(home.config.id == nil ? "\(home.name) 没写 id，也没有后台任务" : "\(home.name) 没有后台任务") }
            return ok(st.map { "\($0.service)\t\($0.schedule)\t\($0.text)" }.joined(separator: "\n"))
        case "sync":
            do {
                let done = try services.sync(home)
                return ok(done.isEmpty ? "都是最新的，没有改动" : done.joined(separator: "\n"))
            } catch {
                return fail("\(error)")
            }
        case "restart":
            guard words.count > 1 else { return fail("要给出任务名：bot service \(home.name) restart <任务>", code: 2) }
            let (good, msg) = services.restart(home, service: words[1])
            return good ? ok(msg) : fail(msg)
        case "remove":
            let done = services.removeAll(home)
            return ok(done.isEmpty ? "没有要卸的" : done.joined(separator: "\n"))
        default:
            return fail("用法：bot service 名字 [status|sync|restart 任务|remove]", code: 2)
        }
    }

    /// HH:MM（今天还没到就是今天，过了就是明天）或 YYYY-MM-DD HH:MM。
    static func parseUntil(_ raw: String, now: Date) -> Date? {
        if let d = parseDate(raw), raw.contains("-") { return d }
        let hm = raw.split(separator: ":").compactMap { Int($0) }
        guard hm.count == 2, (0..<24).contains(hm[0]), (0..<60).contains(hm[1]) else { return nil }
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = beijing
        var c = cal.dateComponents([.year, .month, .day], from: now)
        c.hour = hm[0]; c.minute = hm[1]
        guard let today = cal.date(from: c) else { return nil }
        return today > now ? today : cal.date(byAdding: .day, value: 1, to: today)
    }

    /// 上次备份超过一天（或从没备份过）。
    static func needsExport(_ home: BotHome, now: Date) -> Bool {
        let url = home.directory.appendingPathComponent("ledger/items.jsonl")
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path), let m = attrs[.modificationDate] as? Date else { return true }
        return now.timeIntervalSince(m) > 24 * 3600
    }

    private func botRunStart(_ home: BotHome, _ a: Args) -> Output {
        guard let key = a.value("--key") else { return fail("要给出 --key", code: 2) }
        do {
            let id = try openDatabase().startRun(bot: home.name, conversation: key, pid: a.value("--pid").flatMap(Int32.init))
            return ok(String(id))
        } catch {
            return fail("\(error)")
        }
    }

    private func botRunEnd(_ a: Args) -> Output {
        guard let raw = a.positional.first, let id = Int64(raw) else { return fail("用法：ccdesk bot run-end <运行 id> [--status ok|failed] [--summary …]", code: 2) }
        do {
            try openDatabase().endRun(id, status: a.value("--status") ?? "ok", summary: text(a, "summary"))
            return ok("已记下")
        } catch {
            return fail("\(error)")
        }
    }

    // MARK: 模板

    static func botTomlTemplate(name: String, title: String) -> String {
        """
        # \(title) 的配置（设计 docs/specs/2026-12-17-bots-design.md §3.1）。改了下一次叫醒生效。
        title = "\(title)"
        # model = "sonnet"
        audience = "local"           # local：只给你干活，不加对外的规矩；external：在群里 / 私信里替你和别人说话
        # skills = ["…"]            # 用哪些技能（~/.claude/skills/<名字>）；能做什么由 [permissions] 决定
        # mcp = ["github"]          # 只加载这些 MCP；不写 = 全部加载
        # wake_command = ""          # bot tick 复查时叫醒它的命令，{item} 换成单号，{bot} 换成名字

        [access]
        who_can_ask = []             # Slack 用户 id；空 = 只有主人；["*"] = 所在频道所有人
        # owner = "U0XXXX"

        [permissions]
        allow = []                   # 能执行的命令 / 工具，写法同 Claude Code 的权限规则
        deny = []                    # 明确禁止的（优先于 allow）
        mode = "ask"                 # ask：其它操作等主人批准；deny：一律拒绝
        # owner = "all"              # 主人本人交代的事：all（默认）不受 allow 限制、只拦 deny；allow：主人的也只认 allow

        [budget]
        wakes_per_hour = 30
        concurrent = 2

        [memory]
        load_lines = 200
        nightly_tidy = false

        """
    }

    static func soulTemplate(title: String) -> String {
        """
        # \(title)

        ## 负责什么

        ## 不负责什么

        ## 怎么工作

        """
    }

    // MARK: 工具

    /// 打码：留头尾各 4 个字符。
    static func mask(_ s: String) -> String {
        guard s.count > 10 else { return String(repeating: "•", count: s.count) }
        return String(s.prefix(4)) + String(repeating: "•", count: min(12, s.count - 8)) + String(s.suffix(4))
    }

    static let beijing = TimeZone(identifier: "Asia/Shanghai")!

    static func parseDate(_ raw: String) -> Date? {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = beijing
        for format in ["yyyy-MM-dd HH:mm:ss", "yyyy-MM-dd HH:mm", "yyyy-MM-dd"] {
            f.dateFormat = format
            if let d = f.date(from: raw.trimmingCharacters(in: .whitespaces)) {
                return format == "yyyy-MM-dd" ? d.addingTimeInterval(23 * 3600 + 59 * 60) : d
            }
        }
        return nil
    }

    static func parseSince(_ raw: String) -> Date? {
        if let t = Double(raw) { return Date(timeIntervalSince1970: t) }
        return parseDate(raw)
    }

    static func formatDate(_ d: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = beijing
        f.dateFormat = "MM-dd HH:mm"
        return f.string(from: d)
    }

    public static func readFileDefault(_ path: String) -> String? {
        if path == "-" { return String(decoding: FileHandle.standardInput.readDataToEndOfFile(), as: UTF8.self) }
        return FileManager.default.contents(atPath: (path as NSString).expandingTildeInPath).map { String(decoding: $0, as: UTF8.self) }
    }

    public static func shellDefault(_ args: [String], _ cwd: URL?) -> (code: Int32, output: String) {
        let (code, out) = BotProcess.run("/usr/bin/env", args, cwd: cwd)
        return (code, out)
    }

    public static func runCheckDefault(_ command: String, _ cwd: URL?) -> (code: Int32, output: String) {
        let (code, out) = BotProcess.run("/bin/zsh", ["-lc", command], cwd: cwd, timeout: 180)
        return (code, out)
    }

    public static func spawnDefault(_ command: String, _ cwd: URL?) -> Bool {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", command]
        if let cwd { p.currentDirectoryURL = cwd }
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do { try p.run(); return true } catch { return false }
    }

    public static let itemUsage = """
    usage: ccdesk item add --title T [--bot B] [--done-means …] [--status open|waiting|needs_you] [--reason …] [--question …]
                           [--due 'YYYY-MM-DD HH:MM'] [--dedupe KEY] [--tag …] [--pr|--worker|--url|--event …]
                           [--source … --source-url … --conversation … --from …] [--assign BOT] [--note …] [--json]
           ccdesk item add --to BOT --title T [--done-means …] [--note 背景] --wait
                                           （在你自己的会话里派给机器人：放后台跑，做完 / 有问题要问时退出并打印结果）
           ccdesk item watch N             （接着等一张派出去的单）
           ccdesk item assign N BOT        派给别的机器人（叫醒它；它评论 / 做完会叫醒你）
           ccdesk item list [--bot B] [--status open,waiting,…|--all] [--search WORDS] [--conversation KEY] [--cursor N] [--limit N] [--json]
           ccdesk item show N [--json]
           ccdesk item comment N --text …|--text-file F [--file PATH]… [--wait]
           ccdesk item wait N --reason … [--due 'YYYY-MM-DD HH:MM'] [--check '只读命令，退出码 0 = 等的事发生了']…
                                           （--due：到点叫醒你，中间不打扰；--check：每 5 分钟跑一次，满足就叫醒你）
           ccdesk item ask N --question …   |   ccdesk item open N
           ccdesk item done N [--note 结论] [--force --reason …]   |   ccdesk item cancel N --reason …
           ccdesk item link N --pr|--worker|--url|--event|--check VALUE [--state open|merged|closed|done]
    """

    public static let botUsage = """
    usage: ccdesk bot list
           ccdesk bot init NAME [--title T]
           ccdesk bot prepare NAME --key KEY [--source S --from U --from-name N --place P] [--trigger …|--trigger-file F]
           ccdesk bot record NAME --key KEY --session ID [--fingerprint F] [--memory-hash H]
           ccdesk bot check-commitment NAME --text-file F --key KEY [--source-url U --from U]   （查对外回复里的本机信息）
           ccdesk bot commit NAME [--message M]
           ccdesk bot tick [--bot NAME] [--dry-run]          （顺带每天把单子备份进家目录 ledger/items.jsonl）
           ccdesk bot watch [--bot NAME] [--dry-run]         （跑单子上的检查命令，满足了叫醒管这张单的）
           ccdesk bot export NAME
           ccdesk bot wake NAME --key KEY --text|--text-file … [--source … --from … --stream]   （文本里的 {{date}} 等占位按今天替换）
           ccdesk bot service NAME [status|sync|restart SVC|remove]
           ccdesk bot mode NAME [auto|assist|clear] [--until HH:MM] [--key 对话键或用户 id] [--reason …]
           ccdesk bot run-start NAME --key KEY [--pid P]   |   ccdesk bot run-end ID [--status ok|failed] [--summary …]
    """
}
