import Foundation

/// 从你开着的会话里把活派给机器人，做完自动回到这个会话。
///
/// `ccdesk item add --to 查问题 --title … --wait` 开单、叫醒机器人，然后一直等到有结果才退出，结果打印在输出里。
/// 会话把它放在后台跑：命令一退出，Claude Code 会自己叫醒会话接着做，不用往输入框里打字，也不碰你没发完的话。
/// 会话关了、没有人在等时，机器人做完的那一刻把结果放进收件箱的「需要你」。
extension BotCLI {
    /// 单子上记「哪个会话派的」：value 是 CC Desk 的终端 id（不在 CC Desk 里时为 `-`），state 是正在等结果的进程号。
    public static let sessionKind = "session"

    /// 在会话里（不是机器人运行里）时，这个会话的终端 id。
    var sessionTerminal: String? {
        guard currentBot == nil, let id = env["CC_DESK_TERMINAL_ID"], !id.isEmpty else { return nil }
        return id
    }

    static func sessionLink(_ item: BotItem) -> BotItem.Link? { item.links.first { $0.kind == sessionKind } }

    func sessionBrief(_ item: BotItem, _ db: BotDatabase, followUp: Bool) -> String {
        """
        [单子 #\(item.id) \(followUp ? "派活的会话回复了" : "派给你了")] 派活的：主人开着的一个会话（里面的 agent 按主人的意思派的，不等于主人本人的原话）
        标题：\(item.title)
        完成标准：\(item.doneMeans ?? "（没写，按标题理解）")
        \(item.source.from == Self.ownerFrom ? Self.ownerOrderNote + "\n" : "")单子上的评论：
        \(recentComments(item.id, db))

        按你的职责做，不用派给别人转述。结论和证据写进单子再关单：`ccdesk item done \(item.id) --note '<结论、证据、建议的下一步>'`，会自动送回那个会话。
        缺信息、要拍板：`ccdesk item ask \(item.id) --question '<要问什么>'`，也会送回去。只写评论不会送回。
        做不了：`ccdesk item cancel \(item.id) --reason '<为什么>'`。
        """
    }

    /// 送回会话的内容（等结果的命令打印这个）。
    func sessionReport(_ item: BotItem, _ db: BotDatabase) -> String {
        let head: String, next: String
        switch item.status {
        case .done:
            (head, next) = ("做完了", "接着做派它之前要做的事；结论先自己核对一下再用。单子已关，要追问就开一张新的，写上「接着 #\(item.id)」。")
        case .canceled:
            (head, next) = ("没做", "看原因再决定换个办法，还是告诉主人。")
        default:
            (head, next) = ("有问题要问：\(item.question ?? "")",
                            "你能确定的就直接答，要主人拍板的先问主人；答复：`ccdesk item comment \(item.id) --text '…' --wait`（同样放后台跑，它会接着做）。")
        }
        return "[单子 #\(item.id)] \(item.bot) \(head)\n标题：\(item.title)\n单子上的评论：\n\(recentComments(item.id, db))\n\n\(next)"
    }

    /// 等到做完 / 不做了 / 有问题要问。派活的会话没了就不再等（结果走收件箱）。
    func watchItem(_ db: BotDatabase, _ id: Int64) throws -> Output {
        guard let first = db.item(id) else { return fail("没有 #\(id)") }
        if !first.status.isClosed {
            try db.link(id, BotItem.Link(kind: Self.sessionKind, value: Self.sessionLink(first)?.value ?? sessionTerminal ?? "-",
                                         state: String(getpid())), actor: actor)
        }
        while true {
            guard let item = db.item(id) else { return fail("没有 #\(id)") }
            if item.status.isClosed || item.status == .needsYou { return ok(sessionReport(item, db)) }
            guard sessionAlive() else { return fail("派活的会话已经不在了，不再等") }
            pause(2)
        }
    }

    /// 机器人对会话派的单有了结果：有人在等就什么都不用做（它自己会看到）；没人等了，做完 / 不做了的放进收件箱。
    /// 要问的本来就在「需要你」里，不重复放。
    func reportToSession(_ item: BotItem, _ db: BotDatabase, event: String) -> String? {
        guard let me = currentBot, me == item.bot || me == item.assignee, let link = Self.sessionLink(item), ["done", "canceled", "needs_you"].contains(event) else { return nil }
        if let pid = link.state.flatMap({ Int32($0) }), isAlive(pid) { return "结果会送回派活的会话" }
        guard event != "needs_you" else { return "派活的会话没在等，已放进「需要你」" }
        let title = (try? BotHome.named(item.bot, root: root))??.config.title ?? item.bot
        postInbox(InboxItem(id: "item:\(item.id)", source: title, status: .needsYou,
                            title: "\(title)\(event == "done" ? "做完了" : "没做")：\(item.title)",
                            body: recentComments(item.id, db), terminalID: link.value == "-" ? nil : link.value, createdAt: now()))
        return "派活的会话没在等，结果已放进收件箱"
    }

    /// 从自己往上的进程（会话的 shell、claude、tmux）都还在。少了一个就说明会话关了。
    public static func ancestorsAliveCheck() -> () -> Bool {
        let parents = Dictionary((NativeProcessReader.kernelProcesses() ?? []).map { ($0.pid, $0.ppid) }, uniquingKeysWith: { a, _ in a })
        var chain: [Int32] = [], pid = getppid()
        while pid > 1, !chain.contains(pid) { chain.append(pid); pid = parents[pid] ?? 0 }
        return { getppid() > 1 && chain.allSatisfy(isAliveDefault) }
    }

    public static func isAliveDefault(_ pid: Int32) -> Bool { kill(pid, 0) == 0 || errno == EPERM }

    public static func postInboxDefault(_ item: InboxItem) {
        let path = ProcessInfo.processInfo.environment["CC_DESK_INBOX_DB"] ?? ""
        _ = try? (path.isEmpty ? InboxDatabase() : InboxDatabase(url: URL(fileURLWithPath: path))).save(item)
    }
}
