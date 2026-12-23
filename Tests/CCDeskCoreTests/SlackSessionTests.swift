import XCTest
@testable import CCDeskCore

/// 你在 Mac 上开的会话 ↔ Slack 的纯逻辑。
final class SlackSessionTests: ZhHansTestCase {
    private let rule = String(repeating: "─", count: 60)
    private let dashes = String(repeating: "╌", count: 60)

    /// 2.1.357 实际画面。
    private var approvalScreen: String {
        ["❯ 执行命令", "⏺ 执行", rule, " Bash command", " 写一个文件", dashes, " python3 -c \"x<1 && y\"   ", dashes,
         " Do you want to proceed?", " ❯ 1. Yes", "   2. Yes, and don’t ask again for: python3 *", "   3. No", " esc to cancel"].joined(separator: "\n")
    }

    func testDialogKeepsTheCommandAndDropsOptions() {
        XCTAssertEqual(SlackSession.dialog(screen: approvalScreen), "Bash command\n 写一个文件\n python3 -c \"x<1 && y\"\n Do you want to proceed?")
        XCTAssertNil(SlackSession.dialog(screen: "往上翻着的旧内容\n没有选项"))
    }

    func testApprovalTextShowsTheCommandEscaped() {
        let text = SlackSession.text(name: "攻略", project: "poems", stop: .approval(dialog: SlackSession.dialog(screen: approvalScreen)))
        XCTAssertTrue(text.hasPrefix("🤖 poems · 攻略 等你批准"))
        XCTAssertTrue(text.contains("x&lt;1 &amp;&amp; y"))
        XCTAssertTrue(text.contains("「批准」"))
        XCTAssertTrue(SlackListen.isAgentMessage(text), "监听不能把它当成你说的话")
    }

    func testUnseenApprovalAsksToUseTheMac() {
        let text = SlackSession.text(name: "攻略", project: "攻略", stop: .approval(dialog: nil))
        XCTAssertTrue(text.contains("请到电脑上批准"))
        XCTAssertTrue(text.hasPrefix("🤖 攻略 等你批准"))
    }

    func testOnlyFixedWordsApprove() {
        for yes in ["批准", " 批准。", "1", "同意", "YES"] { XCTAssertEqual(SlackSession.approvalAnswer(yes), .approve, yes) }
        for no in ["拒绝", "2", "不批准", "no"] { XCTAssertEqual(SlackSession.approvalAnswer(no), .deny, no) }
        for words in ["批准之前先备份", "不要批准", "换个目录写"] { XCTAssertEqual(SlackSession.approvalAnswer(words), .words(words)) }
    }

    private let ask = #"{"type":"assistant","message":{"content":[{"type":"tool_use","name":"AskUserQuestion","input":{"questions":[{"question":"红色还是蓝色？","options":[{"label":"红色","description":"热烈"},{"label":"蓝色"}]}]}}]}}"#

    func testQuestionListsNumberedOptions() {
        XCTAssertEqual(SlackSession.question(tail: Data((ask + "\n").utf8)), "**红色还是蓝色？**\n1. 红色：热烈\n2. 蓝色")
        let answered = ask + "\n" + #"{"type":"user","message":{"content":[{"type":"tool_result","content":"蓝色"}]}}"# + "\n"
        XCTAssertNil(SlackSession.question(tail: Data(answered.utf8)), "答过的不再拿出来")
    }

    func testLastWordsAreFromThisTurn() {
        let user = #"{"type":"user","message":{"content":"继续"}}"#
        let said = #"{"type":"assistant","message":{"content":[{"type":"text","text":"做完了"}]}}"#
        XCTAssertEqual(SlackSession.lastWords(kind: .claude, tail: Data("\(user)\n\(said)\n".utf8)), "做完了")
        XCTAssertNil(SlackSession.lastWords(kind: .claude, tail: Data("\(said)\n\(user)\n".utf8)))
    }

    func testMarkdownBecomesSlackMarkup() {
        XCTAssertEqual(SlackSession.mrkdwn("## 结论\n**好** [链接](https://a.b/c)\n```swift\n**x**\n```"),
                       "*结论*\n*好* <https://a.b/c|链接>\n```\n**x**\n```")
        XCTAssertEqual(SlackSession.mrkdwn("<!channel>"), "&lt;!channel&gt;")
    }

    func testLongTextIsClippedAndSaysSo() {
        let text = SlackSession.text(name: "a", project: "", stop: .finished(String(repeating: "字", count: 5000)))
        XCTAssertLessThan(text.count, 3200)
        XCTAssertTrue(text.contains("到电脑上看"))
    }

    func testEachTerminalKeepsItsThread() {
        let a = UUID(), b = UUID()
        var all = SlackSession.threads([:], adding: "D1:100.5", terminal: a)
        all = SlackSession.threads(all, adding: "D1:200.5", terminal: b)
        XCTAssertEqual(SlackSession.thread(of: a, in: all)?.ts, "100.5")
        XCTAssertEqual(SlackSession.thread(of: b, in: all)?.channel, "D1")
        for i in 0..<100 { all = SlackSession.threads(all, adding: "D1:\(300 + i).5", terminal: UUID()) }
        XCTAssertEqual(all.count, 100)
        XCTAssertNil(SlackSession.thread(of: a, in: all), "先丢最旧的")
    }

    func testStillStopped() {
        let t = Date(timeIntervalSince1970: 0)
        XCTAssertTrue(SlackSession.stillStopped(.needsInput, status: .waiting("permission prompt"), since: t, now: t.addingTimeInterval(9999)))
        XCTAssertFalse(SlackSession.stillStopped(.needsInput, status: .working, since: t, now: t))
        XCTAssertTrue(SlackSession.stillStopped(.finished, status: .idle, since: t, now: t.addingTimeInterval(200)))
        XCTAssertFalse(SlackSession.stillStopped(.finished, status: .idle, since: t, now: t.addingTimeInterval(601)))
    }
}
