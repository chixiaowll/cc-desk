import XCTest
@testable import CCDeskCore

final class SlackListenTests: XCTestCase {
    private let dm = #"{"type":"message","channel":"D1","ts":"17.5","user":"U9","text":"在吗\n帮看下这个","from_self":false,"is_mention":false,"is_dm":true,"permalink":"https://x.slack.com/archives/D1/p175"}"#

    func testParsesMessagesAndControlLines() {
        guard case .message(let m) = SlackListen.parse(line: dm) else { return XCTFail("not a message") }
        XCTAssertEqual(m.channel, "D1")
        XCTAssertEqual(m.ts, "17.5")
        XCTAssertTrue(m.isDM)
        XCTAssertEqual(SlackListen.parse(line: #"{"type":"_connected","self":{"team":"acme"}}"#), .connected(workspace: "acme"))
        XCTAssertEqual(SlackListen.parse(line: #"{"type":"_reconnected"}"#), .connected(workspace: nil))
        XCTAssertEqual(SlackListen.parse(line: #"{"type":"_auth_error","error":"invalid_auth"}"#), .fatal("invalid_auth"))
        XCTAssertEqual(SlackListen.parse(line: #"{"type":"_connect_error"}"#), .fatal("_connect_error"))
        XCTAssertNil(SlackListen.parse(line: "not json"))
        XCTAssertNil(SlackListen.parse(line: #"{"type":"reaction_added"}"#))
        XCTAssertNil(SlackListen.parse(line: #"{"type":"message","channel":"","ts":""}"#))
    }

    func testInboxItemUsesTheSameIDAsSlackWatchAndNeedsYou() throws {
        guard case .message(let m) = SlackListen.parse(line: dm) else { return XCTFail("not a message") }
        let item = try XCTUnwrap(SlackListen.inboxItem(for: m))
        XCTAssertEqual(item.id, "slack:D1:17.5")
        XCTAssertEqual(item.status, .needsYou)
        XCTAssertEqual(item.title, "在吗")
        XCTAssertTrue(item.body.hasSuffix("在吗\n帮看下这个"))
        XCTAssertEqual(item.platform, "slack")
        XCTAssertEqual(item.link, "https://x.slack.com/archives/D1/p175")
        XCTAssertEqual(item.sender, "U9")
    }

    func testOwnMessagesAreNotRecorded() {
        guard case .message(var m) = SlackListen.parse(line: dm) else { return XCTFail("not a message") }
        m.fromSelf = true
        XCTAssertNil(SlackListen.inboxItem(for: m))
    }

    func testNamesAreUsedWhenSlackctlProvidesThem() {
        let line = #"{"type":"message","channel":"C1","ts":"1.2","user":"U9","user_name":"小周","channel_name":"dev","text":"<@U1> 看下","is_mention":true}"#
        guard case .message(let m) = SlackListen.parse(line: line) else { return XCTFail("not a message") }
        let item = SlackListen.inboxItem(for: m)
        XCTAssertEqual(item?.sender, "小周")
        XCTAssertEqual(item?.conversation, "#dev")
        XCTAssertEqual(item?.body.hasSuffix("<@U1> 看下"), true, "没有可读正文时用原文")
        XCTAssertEqual(item?.body.contains("小周"), true)
        let readable = #"{"type":"message","channel":"C1","ts":"1.3","user":"U9","text":"<@U1> 看下","text_plain":"@小明 看下"}"#
        guard case .message(let r) = SlackListen.parse(line: readable) else { return XCTFail("not a message") }
        XCTAssertEqual(SlackListen.inboxItem(for: r)?.body.hasSuffix("@小明 看下"), true)
        XCTAssertEqual(SlackListen.inboxItem(for: r)?.title, "@小明 看下")
    }

    private func message(_ json: String) -> SlackListen.Message {
        guard case .message(let m) = SlackListen.parse(line: json) else { fatalError("not a message") }
        return m
    }

    func testMessagesInTheSameConversationMergeIntoOneOpenItem() throws {
        let first = message(dm)
        let item = try XCTUnwrap(SlackListen.inboxItem(for: first))
        let second = message(#"{"type":"message","channel":"D1","ts":"18.5","user":"U9","text":"稍等","is_dm":true,"permalink":"https://x/p185"}"#)
        XCTAssertEqual(SlackListen.openItem(for: second, among: [item])?.id, item.id)
        let merged = try XCTUnwrap(SlackListen.merging(second, into: item))
        XCTAssertEqual(merged.id, "slack:D1:17.5", "还是原来那一条")
        XCTAssertEqual(merged.title, "稍等")
        XCTAssertEqual(merged.link, "https://x/p185")
        XCTAssertTrue(merged.body.contains("帮看下这个") && merged.body.hasSuffix("稍等"))

        // 别的对话、已处理的、agent 在处理的都不并。
        let other = message(#"{"type":"message","channel":"D2","ts":"19","user":"U8","text":"hi","is_dm":true}"#)
        XCTAssertNil(SlackListen.openItem(for: other, among: [item]))
        var done = item
        done.status = .done
        XCTAssertNil(SlackListen.openItem(for: second, among: [done]))
        var handled = item
        handled.terminalID = "t"
        XCTAssertNil(SlackListen.openItem(for: second, among: [handled]))
    }

    func testChannelMentionsMergeOnlyWithinAThread() throws {
        let root = message(#"{"type":"message","channel":"C1","ts":"10","user":"U9","text":"<@U1> a","is_mention":true}"#)
        let item = try XCTUnwrap(SlackListen.inboxItem(for: root))
        let unrelated = message(#"{"type":"message","channel":"C1","ts":"20","user":"U8","text":"<@U1> b","is_mention":true}"#)
        XCTAssertNil(SlackListen.openItem(for: unrelated, among: [item]))
        let reply = message(#"{"type":"message","channel":"C1","ts":"11","thread_ts":"10","user":"U8","text":"<@U1> c","is_mention":true}"#)
        XCTAssertEqual(SlackListen.openItem(for: reply, among: [item])?.id, item.id)
    }

    func testAIPromptsNameTheItemAndOnlyAutoReplyMaySend() {
        let item = InboxItem(id: "slack:D1:17.5", source: "Slack", status: .needsYou, title: "在吗", link: "https://x/p1")
        let draft = Inbox.aiPrompt(.draft, for: item, cli: "/bin/ccdesk")
        let auto = Inbox.aiPrompt(.autoReply, for: item, cli: "/bin/ccdesk")
        for prompt in [draft, auto] {
            XCTAssertTrue(prompt.contains("/bin/ccdesk inbox get slack:D1:17.5"))
            XCTAssertTrue(prompt.contains("https://x/p1"))
            XCTAssertTrue(prompt.contains("--status draft"))
        }
        XCTAssertFalse(draft.contains("--status replied"))
        XCTAssertTrue(auto.contains("--status replied"))
    }

    func testAIDirectoryCanBeOverridden() {
        let defaults = UserDefaults(suiteName: "SlackListenTests-\(UUID().uuidString)")!
        XCTAssertTrue(Inbox.aiDirectory(defaults, home: "/h").hasPrefix("/h/Documents/CC Desk/"))
        defaults.set("/work/watch", forKey: Inbox.aiDirectoryKey)
        XCTAssertEqual(Inbox.aiDirectory(defaults, home: "/h"), "/work/watch")
    }

    func testDownloadedAttachmentsBecomeLinksInTheBody() throws {
        let line = #"{"type":"message","channel":"D1","ts":"30","user":"U9","text":"","text_plain":"[image: a b.png]","is_dm":true,"files":[{"name":"a b.png","path":"/tmp/slack files/F1-a b.png"},{"name":"big.zip","error":"too large"}]}"#
        let item = try XCTUnwrap(SlackListen.inboxItem(for: message(line)))
        XCTAssertEqual(item.title, "[image: a b.png]", "只发图的消息也有标题")
        XCTAssertTrue(item.body.contains("](file:///tmp/slack%20files/F1-a%20b.png)"))
        XCTAssertFalse(item.body.contains("big.zip]("), "没下载下来的不给链接")
        XCTAssertEqual(SlackListen.arguments(downloadDirectory: "/d").suffix(2), ["--download-dir", "/d"])
    }

    func testBodySplitsIntoThreadEntriesWithAttachments() {
        let body = "**15:17 小周**　我看看\n\n**15:18 小周**　[image: a.png]\n[附件：a.png](file:///tmp/f/F1-a.png)\n\n**15:20**　稍等"
        let entries = Inbox.threadEntries(body)
        XCTAssertEqual(entries.map(\.head), ["15:17 小周", "15:18 小周", "15:20"])
        XCTAssertEqual(entries[0].text, "我看看")
        XCTAssertEqual(entries[1].text, "[image: a.png]")
        XCTAssertEqual(entries[1].files, [.init(name: "a.png", url: URL(string: "file:///tmp/f/F1-a.png")!)])
        XCTAssertEqual(Inbox.threadEntries("> 原消息\n**查到的**：没问题").first?.head, nil, "agent 写的正文不拆")
    }

    func testMyOwnRepliesJoinTheConversationAsMine() throws {
        let item = try XCTUnwrap(SlackListen.inboxItem(for: message(dm)))
        let own = message(#"{"type":"message","channel":"D1","ts":"19.5","user":"U1","text":"我看看","is_dm":true,"from_self":true}"#)
        XCTAssertNil(SlackListen.inboxItem(for: own), "自己说的不新建条目")
        XCTAssertEqual(SlackListen.openItem(for: own, among: [item])?.id, item.id)
        let merged = SlackListen.mergingOwn(own, into: item)
        XCTAssertEqual(merged.title, item.title)
        XCTAssertEqual(merged.status, .needsYou)
        let entries = Inbox.threadEntries(merged.body)
        XCTAssertEqual(entries.map(\.mine), [false, true])
        XCTAssertEqual(entries.last?.text, "我看看")
        XCTAssertEqual(entries.last?.head?.hasPrefix(Inbox.ownMark), false, "标记不显示出来")
        XCTAssertTrue(SlackListen.arguments.contains("--include-self"))
    }

    func testSlackAIPromptsTellTheAgentHowToFetchTheFullHistory() {
        let dmItem = InboxItem(id: "slack:D1:17.5", source: "Slack", status: .needsYou, title: "在吗", link: "https://x/p1", platform: "slack")
        XCTAssertTrue(Inbox.aiPrompt(.draft, for: dmItem, cli: "c").contains("message list D1"))
        let threadItem = InboxItem(id: "slack:C1:11", source: "Slack", status: .needsYou, title: "t",
                                   link: "https://x/archives/C1/p11?thread_ts=10&cid=C1", platform: "slack")
        XCTAssertTrue(Inbox.aiPrompt(.autoReply, for: threadItem, cli: "c").contains("--thread-ts 10"))
        let other = InboxItem(id: "task:1", source: "定时任务", status: .needsYou, title: "t")
        XCTAssertFalse(Inbox.aiPrompt(.draft, for: other, cli: "c").contains("message list"))
    }

    /// 同一个线程、同一个人的话回到原来那条（不管已经处理没有）：有会话在管的优先；私信 7 天没说话换新的一件事。
    func testNewMessagesGoBackToTheirThreadOrPerson() {
        let now = Date(timeIntervalSince1970: 2_000_000)
        func item(_ id: String, link: String? = nil, status: InboxItem.Status = .done, terminal: String? = nil, daysAgo: Double = 0) -> InboxItem {
            var i = InboxItem(id: id, source: "Slack", status: status, title: "t", link: link, platform: "slack",
                              createdAt: now.addingTimeInterval(-daysAgo * 86400))
            i.terminalID = terminal
            i.updatedAt = now.addingTimeInterval(-daysAgo * 86400)
            return i
        }
        func msg(_ channel: String, ts: String, thread: String? = nil, dm: Bool) -> SlackListen.Message {
            SlackListen.Message(channel: channel, ts: ts, threadTS: thread, user: "U1", userName: "小王", channelName: nil,
                                text: "x", textPlain: nil, isDM: dm, isMention: !dm, fromSelf: false, permalink: nil)
        }
        let threadRoot = item("slack:C1:10.0", terminal: "T1", daysAgo: 30)
        let threadReply = item("slack:C1:12.0", link: "https://x/archives/C1/p12?thread_ts=10.0&cid=C1", daysAgo: 1)
        let otherThread = item("slack:C1:20.0")
        let all = [threadRoot, threadReply, otherThread]
        XCTAssertEqual(SlackListen.homeItem(for: msg("C1", ts: "99.0", thread: "10.0", dm: false), among: all, now: now)?.id,
                       "slack:C1:10.0", "同一线程：不管多久、处理没有，回到有会话的那条")
        XCTAssertEqual(SlackListen.homeItem(for: msg("C1", ts: "99.0", dm: false), among: all, now: now)?.id,
                       "slack:C1:20.0", "群里不在线程中接着说的：10 分钟内回到同一条（线程里的不算）")
        var stale = otherThread
        stale.updatedAt = now.addingTimeInterval(-11 * 60)
        XCTAssertNil(SlackListen.homeItem(for: msg("C1", ts: "99.0", dm: false), among: [threadRoot, threadReply, stale], now: now),
                     "群里隔了 10 分钟以上：新的一件事")

        let dmRecent = item("slack:D1:50.0", status: .replied, terminal: "T2", daysAgo: 2)
        let dmThread = item("slack:D1:60.0", link: "https://x/archives/D1/p60?thread_ts=55.0&cid=D1", daysAgo: 0)
        XCTAssertEqual(SlackListen.homeItem(for: msg("D1", ts: "99.0", dm: true), among: [dmRecent, dmThread], now: now)?.id,
                       "slack:D1:50.0", "私信直接聊：同一个人，7 天内的那条（私信线程里的不算）")
        XCTAssertEqual(SlackListen.homeItem(for: msg("D1", ts: "99.0", thread: "55.0", dm: true), among: [dmRecent, dmThread], now: now)?.id,
                       "slack:D1:60.0", "私信里的线程按线程")
        let dmOld = item("slack:D2:50.0", terminal: "T3", daysAgo: 8)
        XCTAssertNil(SlackListen.homeItem(for: msg("D2", ts: "99.0", dm: true), among: [dmOld], now: now), "7 天没说话：新的一件事")
    }

    func testBurstWaitsUntilTheSenderStopsButNotForever() {
        let t0 = Date(timeIntervalSince1970: 1000)
        var b = SlackListen.Burst(text: "在吗", at: t0)
        XCTAssertEqual(b.dueAt, t0.addingTimeInterval(45), "停顿 45 秒")
        b.add("问个事", at: t0.addingTimeInterval(20))
        XCTAssertEqual(b.dueAt, t0.addingTimeInterval(65), "又说了一句：重新等 45 秒")
        b.add("首页卡片是不是灰度没开", at: t0.addingTimeInterval(160))
        XCTAssertEqual(b.dueAt, t0.addingTimeInterval(180), "最多从第一条算起等 3 分钟")
        XCTAssertEqual(b.joined, "在吗\n问个事\n首页卡片是不是灰度没开")
        var n = SlackListen.Burst(text: nil, at: t0)
        n.add(nil, at: t0.addingTimeInterval(10))
        XCTAssertEqual(n.texts, [], "只用来合并提醒时不攒文字")
    }

    func testAIReplySessionsRunOnTheCheaperModel() {
        let command = Inbox.aiLaunchCommand(prompt: "处理这一条\n第二行")
        XCTAssertTrue(command.hasPrefix(ClaudeAdapter().launchCommand() + " --model sonnet "))
        XCTAssertTrue(command.hasSuffix("'处理这一条 第二行'"))
    }

    func testConversationsAcrossDaysAreSplitByDay() {
        let dated = Inbox.threadEntries("**11-23 15:53 小周**　好\n\n**›11-24 11:52 我**　对\n\n**11-24 12:02 小周**　看了")
        XCTAssertEqual(dated.map(\.head), ["15:53 小周", "11:52 我", "12:02 小周"], "日期不显示在每句上")
        XCTAssertEqual(dated.map(\.day), ["11-23", "11-24", "11-24"])
        XCTAssertEqual(dated.map(\.startsDay), [true, true, false])
        XCTAssertEqual(dated[1].mine, true)
        // 早先记的没有日期：时间倒回去了就是另一天。
        let legacy = Inbox.threadEntries("**15:51 小周**　一\n\n**15:53 小周**　二\n\n**11:52 小周**　三")
        XCTAssertEqual(legacy.map(\.startsDay), [false, false, true])
        XCTAssertEqual(legacy.map(\.day), [nil, nil, nil])
    }

    func testDirectRepliesGoToTheConversationOrTheThread() {
        func item(_ id: String, link: String? = nil, platform: String? = "slack") -> InboxItem {
            var item = InboxItem(id: id, source: "Slack", status: .needsYou, title: "hi", createdAt: Date(timeIntervalSince1970: 0))
            item.link = link
            item.platform = platform
            return item
        }
        XCTAssertEqual(SlackListen.replyArguments(for: item("slack:D1:1.2"), text: " 好的 "), ["message", "send", "--", "D1", "好的"])
        XCTAssertEqual(SlackListen.replyArguments(for: item("slack:C1:1.2"), text: "-1"),
                       ["message", "send", "--thread-ts", "1.2", "--", "C1", "-1"], "频道里回到那条消息的线程")
        XCTAssertEqual(SlackListen.replyArguments(for: item("slack:C1:3.4", link: "https://x.slack.com/archives/C1/p34?thread_ts=1.2"), text: "a"),
                       ["message", "send", "--thread-ts", "1.2", "--", "C1", "a"])
        XCTAssertNil(SlackListen.replyArguments(for: item("slack:D1:1.2"), text: "  "))
        XCTAssertNil(SlackListen.replyArguments(for: item("lark:1", platform: "lark"), text: "a"))
    }
}

final class SlackConfirmTests: XCTestCase {
    func testConfirmationSaysWhoAskedWhatAndHowToAnswer() {
        var item = InboxItem(id: "slack:C1:170.5", source: "Slack", status: .needsYou, title: "这个接口上线了吗", createdAt: Date())
        item.sender = "张三"
        item.conversation = "#dev"
        item.link = "https://x.slack.com/archives/C1/p1705"
        let lines = SlackListen.confirmText(for: item).components(separatedBy: "\n")
        XCTAssertEqual(lines.count, 3)
        XCTAssertTrue(lines[0].contains("张三 · #dev") && lines[0].contains("这个接口上线了吗"))
        XCTAssertEqual(lines[1], "https://x.slack.com/archives/C1/p1705")
    }

    func testOnlyClearAnswersCount() {
        XCTAssertEqual(SlackListen.confirmChoice(" 1 "), .auto)
        XCTAssertEqual(SlackListen.confirmChoice("Auto"), .auto)
        XCTAssertEqual(SlackListen.confirmChoice("2"), .draft)
        XCTAssertEqual(SlackListen.confirmChoice("拟回复"), .draft)
        XCTAssertEqual(SlackListen.confirmChoice("忽略"), .skip)
        XCTAssertNil(SlackListen.confirmChoice("12"))
        XCTAssertNil(SlackListen.confirmChoice("好的，1 吧"))
    }

    func testTappedReactionIsAChoice() {
        let line = #"{"type":"reaction_removed","user":"U1","reaction":"robot_face","item":{"type":"message","channel":"D1","ts":"170.5"}}"#
        XCTAssertEqual(SlackListen.parse(line: line), .reactionRemoved(reaction: "robot_face", channel: "D1", ts: "170.5"))
        XCTAssertEqual(SlackListen.confirmChoice(reaction: "robot_face"), .auto)
        XCTAssertEqual(SlackListen.confirmChoice(reaction: "memo"), .draft)
        XCTAssertEqual(SlackListen.confirmChoice(reaction: "no_bell"), .skip)
        XCTAssertNil(SlackListen.confirmChoice(reaction: "eyes"))
        XCTAssertTrue(SlackListen.arguments.contains("message,reaction_removed"))
    }

    func testSelfMentionIsAnInstruction() {
        let line = #"{"type":"message","channel":"D1","ts":"170.5","user":"U1","user_name":"小李","text":"<@U1> 给搜索接口加个开关 <@U2>","text_plain":"@小李 给搜索接口加个开关 @小张","is_dm":true,"is_mention":true,"from_self":true}"#
        guard case .message(let m) = SlackListen.parse(line: line) else { return XCTFail("not a message") }
        XCTAssertEqual(SlackListen.command(in: m), "给搜索接口加个开关 @小张")
        var raw = m
        raw.textPlain = nil
        XCTAssertEqual(SlackListen.command(in: raw), "给搜索接口加个开关 <@U2>")
        var other = m
        other.fromSelf = false
        XCTAssertNil(SlackListen.command(in: other))
        var bare = m
        bare.textPlain = "@小李 "
        XCTAssertNil(SlackListen.command(in: bare))
        let item = SlackListen.commandItem(for: m, command: "给搜索接口加个开关")
        XCTAssertEqual(item.id, "slack:D1:170.5")
        XCTAssertNotEqual(item.status, .needsYou)
        let prompt = Inbox.aiPrompt(.command, for: item, cli: "ccdesk")
        XCTAssertTrue(prompt.contains("CLAUDE.md") && prompt.contains("slack:D1:170.5"))
        let defaults = UserDefaults(suiteName: "cmd-dir-test")!
        defaults.removePersistentDomain(forName: "cmd-dir-test")
        defaults.set("/x/reply", forKey: Inbox.aiDirectoryKey)
        XCTAssertNotEqual(Inbox.commandDirectory(defaults, home: "/h"), Inbox.aiDirectory(defaults, home: "/h"))
        XCTAssertTrue(Inbox.aiLaunchCommand(prompt: "x", model: Inbox.commandModel).contains("--model claude-opus-5-5"))
    }

    func testFollowUpsWhenTheInstructionWasItselfAThreadReply() {
        // 在别人的 thread（270.0）里 @自己 交代（271.0）：之后在这个 thread 里说的话都回到同一个会话。
        let cmd = #"{"type":"message","channel":"C9","ts":"271.0","thread_ts":"270.0","user":"U1","text":"改一下","from_self":true}"#
        guard case .message(let c) = SlackListen.parse(line: cmd) else { return XCTFail("not a message") }
        XCTAssertEqual(SlackListen.threadKey(c), "slack:C9:270.0")
        let threads = [SlackListen.threadKey(c): SlackListen.itemID(c)]
        let next = #"{"type":"message","channel":"C9","ts":"280.0","thread_ts":"270.0","user":"U1","text":"顺便发一版","from_self":true}"#
        guard case .message(let n) = SlackListen.parse(line: next) else { return XCTFail("not a message") }
        XCTAssertEqual(SlackListen.commandThread(of: n, among: ["slack:C9:271.0"], threads: threads), "slack:C9:271.0")
        XCTAssertNil(SlackListen.commandThread(of: n, among: ["slack:C9:271.0"]))
        // 另一个 thread 里的 @ 不算。
        var other = n
        other.threadTS = "300.0"
        XCTAssertNil(SlackListen.commandThread(of: other, among: ["slack:C9:271.0"], threads: threads))
    }

    func testFollowUpsInTheInstructionThreadGoBackToItsSession() {
        let mine = #"{"type":"message","channel":"D1","ts":"171.0","thread_ts":"170.5","user":"U1","text":"再加个单测","from_self":true,"is_dm":true}"#
        guard case .message(let m) = SlackListen.parse(line: mine) else { return XCTFail("not a message") }
        XCTAssertEqual(SlackListen.commandThread(of: m, among: ["slack:D1:170.5"]), "slack:D1:170.5")
        XCTAssertNil(SlackListen.commandThread(of: m, among: ["slack:D1:999.0"]))
        var echo = m
        echo.text = ":robot_face: 已经发到 staging"
        XCTAssertNil(SlackListen.commandThread(of: echo, among: ["slack:D1:170.5"]))
        echo.text = "🤖 好的"
        XCTAssertNil(SlackListen.commandThread(of: echo, among: ["slack:D1:170.5"]))
        let item = InboxItem(id: "slack:D1:170.5", source: "Slack", status: .done, title: "加开关", createdAt: Date())
        XCTAssertTrue(Inbox.message(.followUp("再加个单测"), for: item).hasSuffix("再加个单测"))
    }

    func testAutoRepliesCarryTheAIMark() {
        let item = InboxItem(id: "slack:C1:1.0", source: "Slack", status: .needsYou, title: "x", createdAt: Date())
        XCTAssertTrue(Inbox.aiPrompt(.autoReply, for: item, cli: "ccdesk").contains(L("inbox.ai.autoMark")))
        XCTAssertFalse(Inbox.aiPrompt(.draft, for: item, cli: "ccdesk").contains(L("inbox.ai.autoMark")))
    }

    func testSendOutputAndIdentityAreRead() {
        let sent = SlackListen.sentMessage(output: #"{"channel":"D1","message":{"text":"x"},"ok":true,"ts":"1795594740.751629"}"#)
        XCTAssertEqual(sent?.channel, "D1")
        XCTAssertEqual(sent?.ts, "1795594740.751629")
        XCTAssertNil(SlackListen.sentMessage(output: "error"))
        let me = SlackListen.identity(authTest: #"{"ok":true,"url":"https://x.slack.com/","user_id":"U1"}"#)
        XCTAssertEqual(me?.userID, "U1")
        XCTAssertEqual(SlackListen.permalink(workspace: "https://x.slack.com/", channel: "D1", ts: "1795594740.751629"),
                       "https://x.slack.com/archives/D1/p1795594740751629")
    }

    func testPendingKeepsOnlyRecentOnes() {
        var pending: [String: String] = [:]
        for i in 0..<60 { pending = SlackListen.pending(pending, adding: "17\(100 + i).0", itemID: "i\(i)") }
        XCTAssertEqual(pending.count, 50)
        XCTAssertNil(pending["17100.0"])
        XCTAssertEqual(pending["17159.0"], "i59")
    }
}

final class InlineMarkdownTests: XCTestCase {
    private func links(_ s: String) -> [String] {
        InlineMarkdown.parse(s).runs[\.link].compactMap { $0.0?.absoluteString }
    }

    /// 裸网址后面紧跟中文、全角标点：不算进链接。
    func testBareURLStopsAtChinese() {
        XCTAssertEqual(links("https://a.com/x看一下"), ["https://a.com/x"])
        XCTAssertEqual(links("看 https://a.com/x?y=1，然后再说"), ["https://a.com/x?y=1"])
        XCTAssertEqual(links("链接 https://a.com/x 后面"), ["https://a.com/x"])
        XCTAssertEqual(String(InlineMarkdown.parse("https://a.com/x看一下").characters), "https://a.com/x看一下", "文字不变")
    }

    /// 写明的链接不动（显示文字和网址不同）。
    func testExplicitLinksUntouched() {
        XCTAssertEqual(links("[附件 图](file:///tmp/a.png)"), ["file:///tmp/a.png"])
        XCTAssertEqual(links("[看这里](https://a.com/x)后面"), ["https://a.com/x"])
    }
}
