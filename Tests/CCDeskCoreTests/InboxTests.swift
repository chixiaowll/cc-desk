import XCTest
@testable import CCDeskCore

final class InboxTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_793_116_800)

    private func item(_ id: String, _ status: InboxItem.Status, at offset: TimeInterval = 0, body: String = "") -> InboxItem {
        InboxItem(id: id, source: "Slack 值守", status: status, title: "问题 \(id)", body: body, createdAt: t0.addingTimeInterval(offset))
    }

    func testLogRoundTripsAndLaterRecordsWin() {
        var log = Data()
        log.append(Inbox.line(.upsert(item("a", .draft))))
        log.append(Data("not json\n".utf8))
        log.append(Inbox.line(.upsert(item("b", .skipped))))
        log.append(Inbox.line(.upsert(item("a", .replied, at: 60))))
        log.append(Inbox.line(.notify(Inbox.Notice(title: "提醒"))))
        log.append(Inbox.line(.delete("b")))
        let records = Inbox.records(in: log)
        XCTAssertEqual(records.count, 5, "坏行跳过")
        var items: [String: InboxItem] = [:]
        Inbox.apply(records, to: &items)
        XCTAssertEqual(Array(items.keys), ["a"])
        XCTAssertEqual(items["a"]?.status, .replied)
    }

    func testUpdatesKeepWhatTheyDoNotMention() {
        var old = item("a", .draft, body: "排查结论")
        old.reply = "拟回复"
        old.link = "https://example.com/m/1"
        old.terminalID = "T1"
        let update = InboxItem(id: "a", source: "", status: .replied, title: "", createdAt: t0.addingTimeInterval(300))
        let merged = Inbox.merged(update, over: old)
        XCTAssertEqual(merged.status, .replied)
        XCTAssertEqual(merged.body, "排查结论")
        XCTAssertEqual(merged.reply, "拟回复")
        XCTAssertEqual(merged.link, "https://example.com/m/1")
        XCTAssertEqual(merged.terminalID, "T1")
        XCTAssertEqual(merged.title, "问题 a")
        XCTAssertEqual(merged.createdAt, t0, "保留创建时间")
        XCTAssertEqual(merged.updatedAt, t0.addingTimeInterval(300))
    }

    func testOnlyNewlyActionableItemsRemindYou() {
        XCTAssertTrue(Inbox.becameActionable(item("a", .draft), old: nil))
        XCTAssertTrue(Inbox.becameActionable(item("a", .needsYou), old: item("a", .skipped)))
        XCTAssertFalse(Inbox.becameActionable(item("a", .draft), old: item("a", .draft)), "草稿改了一版不再提醒")
        XCTAssertFalse(Inbox.becameActionable(item("a", .needsYou), old: item("a", .draft)))
        XCTAssertFalse(Inbox.becameActionable(item("a", .replied), old: nil))
    }

    func testNewestFirstAndOldItemsExpire() {
        let items = [item("old", .done, at: -40 * 86400), item("a", .draft, at: 10), item("b", .replied, at: 20)]
        XCTAssertEqual(Inbox.sorted(items).map(\.id), ["b", "a", "old"])
        XCTAssertEqual(Inbox.retained(items, now: t0).map(\.id), ["a", "b"])
    }

    func testResponsesTellTheSessionWhatToDo() {
        var it = item("slack:C1:1730.1", .draft)
        it.link = "https://slack.example/p1"
        let send = Inbox.message(.send("先别回滚\n我十分钟内回你"), for: it)
        XCTAssertTrue(send.hasPrefix("[CC Desk"))
        XCTAssertTrue(send.contains("slack:C1:1730.1") && send.contains("https://slack.example/p1"))
        XCTAssertTrue(send.hasSuffix("先别回滚\n我十分钟内回你"), "回复原文放在最后、保留换行")
        let instruct = Inbox.message(.instruct("再查一下 10 点后的日志"), for: it)
        XCTAssertTrue(instruct.contains("--status draft"), "指示之后只更新草稿，等审批")
    }
}
