import XCTest
@testable import CCDeskCore

final class ActivityTests: XCTestCase {
    private func line(_ obj: [String: Any]) -> String {
        String(data: (try? JSONSerialization.data(withJSONObject: obj)) ?? Data(), encoding: .utf8) ?? ""
    }

    func testOnlyTheDaysUserMessagesAndTurnConclusionsAreKept() {
        let day = DateInterval(start: Date(timeIntervalSince1970: 1_793_116_800), duration: 86400) // 2026-10-27T16:00Z
        let inDay = "2026-10-28T02:00:00.000Z"
        let lines = [
            line(["type": "user", "timestamp": "2026-10-27T10:00:00.000Z", "message": ["content": "昨天的问题"]]),
            line(["type": "user", "timestamp": inDay, "message": ["content": "把登录页的报错修一下"]]),
            line(["type": "assistant", "timestamp": inDay, "message": ["content": [
                ["type": "text", "text": "我先看看代码"],
                ["type": "tool_use", "name": "Bash", "input": ["command": "ls"]],
            ]]]),
            line(["type": "user", "timestamp": inDay, "message": ["content": [
                ["type": "tool_result", "content": "一大段工具输出"],
            ]]]),
            line(["type": "assistant", "timestamp": inDay, "message": ["content": [
                ["type": "tool_use", "name": "Edit", "input": ["file_path": "/w/app/Login.swift"]],
                ["type": "text", "text": "修好了：空密码时不再崩溃"],
            ]]]),
        ].joined(separator: "\n")
        let entries = Activity.entries(kind: .claude, data: Data(lines.utf8), range: day)
        XCTAssertEqual(Activity.condense(entries), [
            "- 用户：把登录页的报错修一下",
            "- Agent：修好了：空密码时不再崩溃",
            "- 改动文件：/w/app/Login.swift",
        ], "别的日子、中间过程、命令和工具输出都不要")
    }

    func testMessagesSentWhileTheAgentWasBusyCount() {
        let day = DateInterval(start: Date(timeIntervalSince1970: 1_793_116_800), duration: 86400)
        let queued: (String, String) -> String = { prompt, origin in
            self.line(["type": "attachment", "timestamp": "2026-10-28T03:00:00.000Z",
                       "attachment": ["type": "queued_command", "prompt": prompt, "origin": ["kind": origin]]])
        }
        let data = Data([queued("时间要能自己设置", "human"), queued("来自别的会话", "peer")].joined(separator: "\n").utf8)
        XCTAssertEqual(Activity.condense(Activity.entries(kind: .claude, data: data, range: day)), ["- 用户：时间要能自己设置"])
    }

    func testScreenshotPlaceholdersAreDropped() {
        XCTAssertEqual(Activity.condense([.user("[Image #55] 为什么有个(2)"), .user("[Image #3]")]), ["- 用户：为什么有个(2)"])
    }

    func testOnlyRealDeliverablesOfTheDayAreListedAsDocuments() {
        let home = "/Users/me"
        XCTAssertTrue(Activity.isWorthListing("/Users/me/work/app/output/图表样例.html", home: home))
        XCTAssertTrue(Activity.isWorthListing("/Users/me/work/app/docs/方案.md", home: home))
        XCTAssertFalse(Activity.isWorthListing("/Users/me/work/app/Sources/App.swift", home: home), "代码不是文档")
        XCTAssertFalse(Activity.isWorthListing("/private/tmp/x/shot.png", home: home), "临时目录")
        XCTAssertFalse(Activity.isWorthListing("/Users/me/.claude/plans/a.md", home: home), "agent 自己的目录")
        XCTAssertFalse(Activity.isWorthListing("/Users/me/work/app/node_modules/x/README.md", home: home))
        XCTAssertFalse(Activity.isWorthListing("/Users/me/Desktop/Screenshot 2026-10-28.png", home: home), "截图")
        XCTAssertFalse(Activity.isWorthListing("/Users/me/work/app/requirements.txt", home: home), "依赖清单")
        let day = Date(timeIntervalSince1970: 1_793_116_800)
        let info: (String) -> Activity.FileInfo? = { path in
            switch path {
            case "/w/new.html": return Activity.FileInfo(isFile: true, modified: day.addingTimeInterval(3600), size: 2048)
            case "/w/old.pdf": return Activity.FileInfo(isFile: true, modified: day.addingTimeInterval(-86400), size: 10)
            default: return nil
            }
        }
        let docs = Activity.documents(edited: ["/w/new.html"], mentioned: ["/w/new.html", "/w/old.pdf", "/w/gone.md"],
                                     since: day, info: info)
        XCTAssertEqual(docs, [Activity.Document(path: "/w/new.html", size: 2048)], "当天改过、确实存在，且不重复")
    }

    func testLongSessionsKeepTheLatestPart() {
        let lines = (1...10).map { "- 用户：第 \($0) 条" }
        let clipped = Activity.clipLines(lines, limit: 40)
        XCTAssertEqual(clipped.first, "- （较早的 7 条省略）")
        XCTAssertEqual(clipped.last, "- 用户：第 10 条")
    }

    func testRenderGroupsByProjectAndRedactsSecrets() {
        let project = Activity.Project(
            root: "/w/app", name: "app",
            sessions: [Activity.Session(kind: .claude, title: "修登录", cwd: "/w/app",
                                               lines: ["- 用户：用 token=abcd1234efgh 调接口", "- Agent：好了，key 是 sk-abcdefghijklmnopqrstuv"])],
            commits: ["a1b2c3d fix: login crash"])
        let text = Activity.render(day: Date(timeIntervalSince1970: 1_793_116_800), projects: [project])
        XCTAssertTrue(text.contains("## 项目：app（/w/app）"))
        XCTAssertTrue(text.contains("### 会话：修登录（Claude）"))
        XCTAssertTrue(text.contains("- a1b2c3d fix: login crash"))
        XCTAssertFalse(text.contains("abcd1234efgh"), "token 打码")
        XCTAssertFalse(text.contains("sk-abcdefghijklmnopqrstuv"), "API key 打码")
        XCTAssertTrue(text.contains("token=***"))
    }

    func testRedactionLeavesOrdinaryTextAlone() {
        XCTAssertEqual(Activity.redact("把 token 过期的问题修了"), "把 token 过期的问题修了")
        XCTAssertEqual(Activity.redact("Authorization: Bearer abcdefghijklmnop1234"), "Authorization: Bearer ***")
    }

    func testDaysRunOldestFirstWithinTheRange() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Shanghai") ?? .current
        let at = { (d: Int) in calendar.date(from: DateComponents(year: 2026, month: 10, day: d, hour: 9)) ?? Date() }
        XCTAssertEqual(Activity.days(from: at(23), to: at(27), calendar: calendar).map { Activity.dayKey($0, calendar: calendar) },
                       ["20261023", "20261024", "20261025", "20261026", "20261027"])
        XCTAssertTrue(Activity.days(from: at(28), to: at(27), calendar: calendar).isEmpty)
        XCTAssertEqual(Activity.days(from: at(1), to: at(28), limit: 3, calendar: calendar).count, 3)
    }

    func testArchivedCopiesOnlyStandInForDeletedOriginals() {
        XCTAssertTrue(Activity.usesArchivedCopy(name: "abc.jsonl", originalExists: false))
        XCTAssertFalse(Activity.usesArchivedCopy(name: "abc.jsonl", originalExists: true), "原文件还在，不重复算")
        XCTAssertFalse(Activity.usesArchivedCopy(name: "abc.20261020-101500.jsonl", originalExists: false), "变短前留下的旧版本")
    }

    func testExcludedDirectoriesMatchByDirectoryBoundary() {
        let excluded = ["/w/private/", "/w/secret"]
        XCTAssertTrue(Activity.isExcluded("/w/private/app", by: excluded))
        XCTAssertTrue(Activity.isExcluded("/w/secret", by: excluded))
        XCTAssertFalse(Activity.isExcluded("/w/secretary", by: excluded), "按目录边界匹配")
        XCTAssertEqual(Activity.list(from: "a b\nc,d"), ["a", "b", "c", "d"])
    }

    func testJSONOutputIsRedactedFieldByField() throws {
        let project = Activity.Project(root: "/w/app", name: "app",
                                       sessions: [Activity.Session(kind: .claude, title: "t", cwd: "/w/app",
                                                                   lines: [#"- 用户：token="abcd1234efgh""#])],
                                       commits: ["a1 add key sk-abcdefghijklmnopqrstuv"])
        let data = try JSONEncoder().encode(Activity.redacted([project]))
        let decoded = try JSONDecoder().decode([Activity.Project].self, from: data)
        XCTAssertFalse(decoded[0].sessions[0].lines[0].contains("abcd1234efgh"))
        XCTAssertFalse(decoded[0].commits[0].contains("sk-abcdefghijklmnopqrstuv"))
    }
}
