import XCTest
@testable import CCDeskCore

final class InboxTodoTests: XCTestCase {
    private let now = InboxTodo.date(ofDay: "2026-11-19")!.addingTimeInterval(11 * 3600)

    private func item(_ id: String, todo: String? = nil, due: String? = nil, done: String? = nil) -> InboxItem {
        var item = InboxItem(id: id, source: "Slack", status: .replied, title: id, createdAt: now)
        item.todo = todo
        item.todoDue = due
        item.todoDoneAt = done
        return item
    }

    func testParsesTheModelAnswer() {
        let found = InboxTodo.parse(#"{"todo": "把分桶方案发给小周", "due": "2026-11-20"}"#)
        XCTAssertEqual(found?.todo, "把分桶方案发给小周")
        XCTAssertEqual(found?.due, "2026-11-20")
        XCTAssertEqual(InboxTodo.parse("好的：\n```json\n{\"todo\": \"回电话\", \"due\": null}\n```")?.todo, "回电话")
        XCTAssertNil(InboxTodo.parse(#"{"todo": "回电话", "due": "周五"}"#)?.due, "不是日期的期限丢掉")
        XCTAssertNil(InboxTodo.parse(#"{"todo": null, "due": null}"#))
        XCTAssertNil(InboxTodo.parse(#"{"todo": "", "due": null}"#))
        XCTAssertNil(InboxTodo.parse("没有待办"))
    }

    func testATodoStaysOpenUntilDoneWhateverTheMessageStatus() {
        XCTAssertTrue(item("a", todo: "发方案").hasOpenTodo, "回复过了，事情还没做")
        XCTAssertFalse(item("b", todo: "发方案", done: "2026-11-19T03:00:00Z").hasOpenTodo)
        XCTAssertFalse(item("c").hasOpenTodo)
        XCTAssertFalse(item("d", todo: "").hasOpenTodo)
    }

    func testAnotherRequestInTheSameConversationIsAppended() {
        let first = InboxTodo.adding("发方案", due: "2026-11-25", to: item("a"))
        XCTAssertEqual(first.todo, "发方案")
        let second = InboxTodo.adding("约评审", due: "2026-11-21", to: first)
        XCTAssertEqual(second.todo, "发方案；约评审")
        XCTAssertEqual(second.todoDue, "2026-11-21", "取较早的期限")
        XCTAssertEqual(InboxTodo.adding("发方案", due: nil, to: first).todo, "发方案", "同一件事不重复记")
        let reopened = InboxTodo.adding("新的事", due: nil, to: item("b", todo: "旧的事", done: "x"))
        XCTAssertEqual(reopened.todo, "新的事")
        XCTAssertTrue(reopened.hasOpenTodo)
    }

    func testOpenTodosSortByDueDateThenRecency() {
        let items = [item("none", todo: "t"), item("late", todo: "t", due: "2026-11-30"), item("soon", todo: "t", due: "2026-11-20"),
                     item("done", todo: "t", due: "2026-11-01", done: "x")]
        XCTAssertEqual(InboxTodo.open(items).map(\.id), ["soon", "late", "none"])
    }

    func testDueLabels() {
        XCTAssertEqual(InboxTodo.daysLeft(item("a", todo: "t", due: "2026-11-19"), now: now), 0)
        XCTAssertEqual(InboxTodo.daysLeft(item("a", todo: "t", due: "2026-11-17"), now: now), -2)
        XCTAssertEqual(InboxTodo.daysLeft(item("a", todo: "t", due: "2026-11-22"), now: now), 3)
        XCTAssertNil(InboxTodo.dueLabel(item("a", todo: "t"), now: now))
    }

    func testDailyDigestFiresOnceAfterNineThirty() {
        let items = [item("a", todo: "发方案", due: "2026-11-19"), item("b", todo: "约评审")]
        XCTAssertNotNil(InboxTodo.digest(items, now: now, lastDay: "2026-11-18"))
        XCTAssertNil(InboxTodo.digest(items, now: now, lastDay: "2026-11-19"), "今天提醒过了")
        XCTAssertNil(InboxTodo.digest(items, now: now.addingTimeInterval(-3 * 3600), lastDay: nil), "还没到 9:30")
        XCTAssertNil(InboxTodo.digest([item("c")], now: now, lastDay: nil), "没有待办")
    }

    func testTodoFieldsSurviveUpdatesThatDoNotMentionThem() {
        let old = item("a", todo: "发方案", due: "2026-11-20")
        let update = InboxItem(id: "a", source: "", status: .replied, title: "")
        XCTAssertEqual(Inbox.merged(update, over: old).todo, "发方案")
        var clear = update
        clear.todo = ""
        XCTAssertFalse(Inbox.merged(clear, over: old).hasOpenTodo)
    }

    func testTheDatabaseKeepsTodoFields() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("inbox-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: url) }
        let db = try InboxDatabase(url: url)
        try db.save(item("a", todo: "发方案", due: "2026-11-20"))
        XCTAssertEqual(db.item("a")?.todo, "发方案")
        XCTAssertEqual(db.item("a")?.todoDue, "2026-11-20")
        XCTAssertEqual(db.changes(after: 0).items.first?.item.todo, "发方案")
        XCTAssertEqual(db.changes(after: 0).items.first?.deleted, false)
    }
}
