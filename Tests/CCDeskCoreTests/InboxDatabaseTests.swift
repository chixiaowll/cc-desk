import XCTest
import SQLite3
@testable import CCDeskCore

final class InboxDatabaseTests: XCTestCase {
    private var url: URL!

    override func setUp() {
        url = FileManager.default.temporaryDirectory.appendingPathComponent("inbox-\(UUID().uuidString).sqlite")
    }

    override func tearDown() {
        for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: url.path + suffix) }
    }

    private let t0 = Date(timeIntervalSince1970: 1_793_116_800)

    private func item(_ id: String, _ status: InboxItem.Status, source: String = "Slack 值守", title: String? = nil,
                      body: String = "", at offset: TimeInterval = 0) -> InboxItem {
        InboxItem(id: id, source: source, status: status, title: title ?? "问题 \(id)", body: body, createdAt: t0.addingTimeInterval(offset))
    }

    func testSaveMergesWithWhatIsAlreadyThere() throws {
        let db = try InboxDatabase(url: url)
        var first = item("a", .draft, body: "排查结论")
        first.reply = "拟回复"
        first.link = "https://example.com/1"
        try db.save(first)
        let update = InboxItem(id: "a", source: "", status: .replied, title: "", createdAt: t0.addingTimeInterval(60))
        let saved = try db.save(update)
        XCTAssertEqual(saved.status, .replied)
        XCTAssertEqual(saved.body, "排查结论")
        XCTAssertEqual(saved.reply, "拟回复")
        XCTAssertEqual(saved.createdAt, t0, "保留创建时间")
        XCTAssertEqual(db.item("a"), saved)
    }

    func testListFiltersAndSearchFindsChineseSubstrings() throws {
        let db = try InboxDatabase(url: url)
        try db.save(item("a", .draft, title: "张三问：推荐接口超时", body: "网关日志 p99 2.3s", at: 10))
        try db.save(item("b", .replied, title: "李四问：SG 新用户口径", at: 20))
        try db.save(item("c", .done, source: "定时任务", title: "工作小结做完了", at: 30))
        XCTAssertEqual(db.list().map(\.id), ["c", "b", "a"], "最近更新的在前")
        XCTAssertEqual(db.list(status: .draft).map(\.id), ["a"])
        XCTAssertEqual(db.list(source: "定时任务").map(\.id), ["c"])
        XCTAssertEqual(db.list(since: t0.addingTimeInterval(15)).map(\.id), ["c", "b"])
        XCTAssertEqual(db.search("接口超时").map(\.id), ["a"], "中文子串")
        XCTAssertEqual(db.search("p99").map(\.id), ["a"], "正文里的")
        XCTAssertEqual(db.search("问 口径").map(\.id), ["b"], "几个词都要包含")
        XCTAssertEqual(db.search("100%").map(\.id), [], "通配符按字面")
    }

    func testPlatformConversationAndSenderAreStoredAndSearchable() throws {
        let db = try InboxDatabase(url: url)
        var slack = item("s", .draft, title: "推荐接口超时", at: 10)
        slack.platform = " Slack "
        slack.conversation = "#backend"
        slack.sender = "张三"
        try db.save(slack)
        var wechat = item("w", .needsYou, source: "微信值守", title: "周五能上线吗", at: 20)
        wechat.platform = "wechat"
        wechat.conversation = "项目群"
        wechat.sender = "李四"
        try db.save(wechat)
        try db.save(item("t", .done, source: "定时任务", title: "工作小结做完了", at: 30))

        XCTAssertEqual(db.item("s")?.platform, "slack", "统一成小写")
        XCTAssertEqual(db.list(platform: "Slack").map(\.id), ["s"])
        XCTAssertEqual(db.list(platform: "wechat").map(\.id), ["w"])
        XCTAssertEqual(db.search("张三").map(\.id), ["s"], "按发送人")
        XCTAssertEqual(db.search("backend").map(\.id), ["s"], "按会话")
        XCTAssertEqual(db.search("微信").map(\.id), ["w"], "按平台显示的名字")
        XCTAssertEqual(db.search("slack 超时").map(\.id), ["s"])

        var background = item("b", .draft, at: 35)
        background.taskID = "TASK"
        background.sessionID = "SESSION"
        try db.save(background)
        XCTAssertEqual([db.item("b")?.taskID, db.item("b")?.sessionID], ["TASK", "SESSION"])

        let update = InboxItem(id: "s", source: "", status: .replied, title: "", createdAt: t0.addingTimeInterval(40))
        let saved = try db.save(update)
        XCTAssertEqual([saved.platform, saved.conversation, saved.sender], ["slack", "#backend", "张三"], "更新时没给的沿用")
        let backgroundUpdate = try db.save(InboxItem(id: "b", source: "", status: .replied, title: "",
                                                     createdAt: t0.addingTimeInterval(50)))
        XCTAssertEqual([backgroundUpdate.taskID, backgroundUpdate.sessionID], ["TASK", "SESSION"])
    }

    func testConversationsAreKeptPerItemInOrder() throws {
        let db = try InboxDatabase(url: url)
        let first = try db.addMessage(InboxMessage(itemID: "a", role: .you, text: "改短一点", at: t0))
        try db.addMessage(InboxMessage(itemID: "b", role: .you, text: "别的", at: t0))
        try db.addMessage(InboxMessage(itemID: "a", role: .agent, text: "已改，草稿更新了", at: t0.addingTimeInterval(9)))
        XCTAssertGreaterThan(first.id, 0)
        XCTAssertEqual(db.messages(for: "a").map(\.role), [.you, .agent])
        XCTAssertEqual(db.messages(for: "a").map(\.text), ["改短一点", "已改，草稿更新了"])
        XCTAssertEqual(try InboxDatabase(url: url).messages(for: "b").count, 1, "另一个连接也读得到")
    }

    func testOlderDatabasesGainTheNewColumns() throws {
        var handle: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &handle), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(handle, """
            CREATE TABLE items (
              id TEXT PRIMARY KEY, source TEXT NOT NULL, status TEXT NOT NULL, title TEXT NOT NULL, body TEXT NOT NULL,
              reply TEXT, link TEXT, terminal_id TEXT, created_at REAL NOT NULL, updated_at REAL NOT NULL,
              deleted INTEGER NOT NULL DEFAULT 0, seq INTEGER NOT NULL);
            INSERT INTO items VALUES ('old', 'Slack 值守', 'draft', '旧的一条', '', NULL, NULL, NULL, 0, 0, 0, 1);
            """, nil, nil, nil), SQLITE_OK)
        sqlite3_close(handle)

        let db = try InboxDatabase(url: url)
        XCTAssertEqual(db.item("old")?.title, "旧的一条")
        XCTAssertNil(db.item("old")?.platform)
        var new = item("new", .draft)
        new.platform = "lark"
        try db.save(new)
        XCTAssertEqual(db.list(platform: "lark").map(\.id), ["new"])
        XCTAssertEqual(db.changes(after: 0).items.map(\.deleted), [false, false])
    }

    func testDeleteHidesButChangesStillReportIt() throws {
        let db = try InboxDatabase(url: url)
        try db.save(item("a", .draft))
        let seq = db.latestSeq
        try db.save(item("b", .needsYou))
        try db.delete("a")
        let changes = db.changes(after: seq)
        XCTAssertEqual(changes.items.map(\.item.id), ["b", "a"])
        XCTAssertEqual(changes.items.map(\.deleted), [false, true])
        XCTAssertEqual(changes.seq, db.latestSeq)
        XCTAssertNil(db.item("a"))
        XCTAssertEqual(db.list().map(\.id), ["b"])
        XCTAssertTrue(db.changes(after: changes.seq).items.isEmpty)
    }

    func testNoticesComeOutInOrder() throws {
        let db = try InboxDatabase(url: url)
        let before = db.latestNoticeID
        try db.addNotice(Inbox.Notice(title: "一", at: t0))
        try db.addNotice(Inbox.Notice(title: "二", body: "正文", link: "https://example.com", at: t0))
        XCTAssertEqual(db.notices(after: before).map(\.notice.title), ["一", "二"])
        XCTAssertEqual(db.notices(after: db.latestNoticeID).count, 0)
    }

    func testTwoConnectionsWritingDoNotLoseEachOther() throws {
        let one = try InboxDatabase(url: url)
        let two = try InboxDatabase(url: url)
        for i in 0..<20 {
            try one.save(item("x\(i)", .draft))
            try two.save(item("y\(i)", .skipped))
        }
        XCTAssertEqual(one.list().count, 40)
        XCTAssertEqual(Set(two.changes(after: 0).items.map(\.item.id)).count, 40)
    }

    func testLegacyLogIsImportedOnce() throws {
        let log = url.deletingPathExtension().appendingPathExtension("jsonl")
        var data = Data()
        data.append(Inbox.line(.upsert(item("old", .draft))))
        data.append(Inbox.line(.upsert(item("old", .replied, at: 60))))
        try data.write(to: log)
        let db = try InboxDatabase(url: url)
        db.importLegacy(log: log)
        XCTAssertEqual(db.item("old")?.status, .replied)
        XCTAssertFalse(FileManager.default.fileExists(atPath: log.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: log.path + ".imported"))
        try? FileManager.default.removeItem(atPath: log.path + ".imported")
    }
}
