import XCTest
@testable import CCDeskCore

final class TeamDatabaseTests: XCTestCase {
    private var url: URL!
    private let t0 = Date(timeIntervalSince1970: 1_793_800_000)

    override func setUp() {
        url = FileManager.default.temporaryDirectory.appendingPathComponent("team-\(UUID().uuidString).sqlite")
    }

    override func tearDown() {
        for s in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: url.path + s) }
    }

    private func group(_ id: String, at offset: TimeInterval = 0) -> TeamGroup {
        TeamGroup(id: id, name: "群 \(id)", template: "查问题", directory: "/tmp/\(id)", owner: "ops-expert",
                  status: .active, createdAt: t0.addingTimeInterval(offset))
    }

    func testGroupsMembersAndMessages() throws {
        let db = try TeamDatabase(url: url)
        try db.createGroup(group("a"))
        try db.createGroup(group("b", at: 10))
        XCTAssertEqual(db.groups().map(\.id), ["b", "a"], "最近有动静的在前")
        XCTAssertEqual(db.group("a")?.owner, "ops-expert")

        try db.addMember("ops-expert", to: "a", at: t0)
        try db.addMember("ops-expert", to: "a", at: t0.addingTimeInterval(5))
        try db.addMember("data-analyst", to: "a", at: t0.addingTimeInterval(1))
        XCTAssertEqual(db.members(of: "a").map(\.name), ["ops-expert", "data-analyst"], "重复拉人不重复")

        let first = try db.post(TeamMessage(groupID: "a", author: TeamAuthor.you, text: "@排障专家 看看",
                                            mentions: ["ops-expert"], at: t0.addingTimeInterval(20)))
        let second = try db.post(TeamMessage(groupID: "a", author: "ops-expert", text: "好", files: ["2-排查/x.csv"],
                                             at: t0.addingTimeInterval(30)))
        XCTAssertGreaterThan(second.id, first.id)
        XCTAssertEqual(db.messages(in: "a").map(\.text), ["@排障专家 看看", "好"])
        XCTAssertEqual(db.messages(in: "a", after: first.id).map(\.files), [["2-排查/x.csv"]])
        XCTAssertEqual(db.messages(after: 0).map(\.mentions), [["ops-expert"], []])
        XCTAssertEqual(db.latestMessageID, second.id)
        XCTAssertEqual(db.groups().first?.id, "a", "发言把群顶上来")

        try db.setSession("S1", member: "ops-expert", group: "a")
        try db.markRead(second.id, member: "ops-expert", group: "a")
        try db.markRead(first.id, member: "ops-expert", group: "a")
        let owner = db.members(of: "a").first
        XCTAssertEqual(owner?.sessionID, "S1")
        XCTAssertEqual(owner?.lastRead, second.id, "读到哪只往前走")

        try db.setStatus("a", .done, summary: "原因是缓存抖动")
        XCTAssertEqual(db.group("a")?.status, .done)
        XCTAssertEqual(db.group("a")?.summary, "原因是缓存抖动")
    }

    func testRunsAreRecorded() throws {
        let db = try TeamDatabase(url: url)
        try db.createGroup(group("a"))
        let run = try db.startRun(group: "a", member: "ops-expert", at: t0)
        XCTAssertEqual(db.runs(in: "a", since: t0.addingTimeInterval(-1)).map(\.status), [.running])
        try db.finishRun(run, status: .failed, detail: "超时", at: t0.addingTimeInterval(60))
        let done = db.runs(in: "a", since: t0.addingTimeInterval(-1))
        XCTAssertEqual(done.map(\.status), [.failed])
        XCTAssertEqual(done.first?.detail, "超时")
        XCTAssertEqual(done.first?.endedAt, t0.addingTimeInterval(60))
        XCTAssertEqual(db.runs(in: "a", since: t0.addingTimeInterval(1)).count, 0)
    }

    func testStaleRunsFailAndRoutingProgressPersists() throws {
        var db: TeamDatabase? = try TeamDatabase(url: url)
        try db?.createGroup(group("a"))
        let stale = try XCTUnwrap(db?.startRun(group: "a", member: "ops-expert", at: t0))
        let finished = try XCTUnwrap(db?.startRun(group: "a", member: "data-analyst", at: t0))
        try db?.finishRun(finished, status: .done, detail: nil, at: t0)
        XCTAssertNil(db?.routedMessageID)
        try db?.setRoutedMessageID(41)
        try db?.setRoutedMessageID(42)

        try db?.setRunPID(stale, pid: 4242)
        db = nil

        let reopened = try TeamDatabase(url: url)
        XCTAssertEqual(reopened.routedMessageID, 42, "重开后接着处理")
        let failed = try reopened.failRunningRuns(detail: "App 退出了", at: t0.addingTimeInterval(5))
        XCTAssertEqual(failed.map(\.id), [stale])
        XCTAssertEqual(failed.first?.pid, 4242, "记下的进程，启动时用来结束它")
        let runs = reopened.runs(in: "a", since: t0.addingTimeInterval(-1))
        XCTAssertEqual(runs.map(\.status), [.failed, .done])
        XCTAssertEqual(runs.first?.detail, "App 退出了")
        XCTAssertEqual(try reopened.failRunningRuns(detail: "x").count, 0)
    }

    func testRecentMessagesAreTheNewestInOrder() throws {
        let db = try TeamDatabase(url: url)
        try db.createGroup(group("a"))
        try db.createGroup(group("b"))
        var ids: [Int64] = []
        for i in 0..<5 {
            ids.append(try db.post(TeamMessage(groupID: "a", author: "you", text: "\(i)", at: t0)).id)
            try db.post(TeamMessage(groupID: "b", author: "you", text: "b\(i)", at: t0))
        }
        XCTAssertEqual(db.recentMessages(in: "a", limit: 2).map(\.text), ["3", "4"])
        XCTAssertEqual(db.recentMessages(in: "a", through: ids[2], limit: 2).map(\.text), ["1", "2"])
        XCTAssertEqual(db.recentMessages(in: "a").count, 5)
    }

    func testResumeTimeIsKeptPerGroupAndOldDatabasesGainThePidColumn() throws {
        let db = try TeamDatabase(url: url)
        XCTAssertNil(db.resumedAt("a"))
        try db.setResumed("a", at: t0)
        try db.setResumed("a", at: t0.addingTimeInterval(10))
        XCTAssertEqual(db.resumedAt("a"), t0.addingTimeInterval(10))
        XCTAssertNil(db.resumedAt("b"))

        let old = url.deletingLastPathComponent().appendingPathComponent("old-\(UUID().uuidString).sqlite")
        defer { for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: old.path + suffix) } }
        let legacy = try SQLiteStore(url: old)
        try legacy.exec("""
            CREATE TABLE runs (id INTEGER PRIMARY KEY AUTOINCREMENT, group_id TEXT NOT NULL, member TEXT NOT NULL,
              started_at REAL NOT NULL, ended_at REAL, status TEXT NOT NULL, detail TEXT)
            """)
        let upgraded = try TeamDatabase(url: old)
        try upgraded.createGroup(group("a"))
        let run = try upgraded.startRun(group: "a", member: "m", at: t0)
        try upgraded.setRunPID(run, pid: 7)
        XCTAssertEqual(upgraded.runs(in: "a", since: t0).first?.pid, 7)
        let mode = try FileManager.default.attributesOfItem(atPath: old.path + "-wal")[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o600)
    }
}
