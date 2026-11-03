import XCTest
@testable import CCDeskCore

final class SidebarSectionsTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_000_000)

    private func row(_ id: String, _ status: AgentStatus, ago: TimeInterval, unread: Bool = false,
                     host: SessionHost = .embedded(terminalID: UUID())) -> SidebarRow {
        let s = AgentSession(id: id, kind: .claude, sessionID: id, pid: 1, tty: nil, cwd: "/p", name: id, nameIsDerived: false,
                             host: host, status: status, statusChangedAt: now.addingTimeInterval(-ago))
        var r = SidebarRow(session: s, displayName: id, groupTitle: "p", subtitle: nil, sourceLabel: nil)
        r.unread = unread
        return r
    }

    func testActivityRules() {
        let day: TimeInterval = 86400
        XCTAssertTrue(SidebarSections.isActive(row("a", .working, ago: 3 * day), selectedID: nil, now: now))
        XCTAssertTrue(SidebarSections.isActive(row("b", .waiting(nil), ago: 3 * day), selectedID: nil, now: now))
        XCTAssertTrue(SidebarSections.isActive(row("c", .idle, ago: 3 * day, unread: true), selectedID: nil, now: now))
        XCTAssertTrue(SidebarSections.isActive(row("d", .idle, ago: 3600), selectedID: nil, now: now))
        XCTAssertFalse(SidebarSections.isActive(row("e", .idle, ago: 2 * day), selectedID: nil, now: now))
        XCTAssertTrue(SidebarSections.isActive(row("e", .idle, ago: 2 * day), selectedID: "e", now: now), "当前选中的总在上面")
        XCTAssertFalse(SidebarSections.isActive(row("f", .idle, ago: 60, host: .missing(terminalID: UUID())), selectedID: nil, now: now))
    }

    func testSplitKeepsOrderWithinSections() {
        let day: TimeInterval = 86400
        let groups = [
            SessionGroup(id: "/old1", title: "old1", rows: [row("o1", .idle, ago: 3 * day)]),
            SessionGroup(id: "/busy", title: "busy", rows: [row("b1", .idle, ago: 3 * day), row("b2", .working, ago: 10)]),
            SessionGroup(id: "/old2", title: "old2", rows: [row("o2", .idle, ago: 5 * day)]),
            SessionGroup(id: "/recent", title: "recent", rows: [row("r1", .idle, ago: 600)]),
        ]
        let split = SidebarSections.split(groups, selectedID: nil, now: now)
        XCTAssertEqual(split.active.map(\.id), ["/busy", "/recent"])
        XCTAssertEqual(split.inactive.map(\.id), ["/old1", "/old2"])
    }
}

final class SidebarLayoutTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_000_000)

    private func row(_ id: String, _ status: AgentStatus, ago: TimeInterval) -> SidebarRow {
        let s = AgentSession(id: id, kind: .claude, sessionID: id, pid: 1, tty: nil, cwd: "/p", name: id, nameIsDerived: false,
                             host: .embedded(terminalID: UUID()), status: status, statusChangedAt: now.addingTimeInterval(-ago))
        return SidebarRow(session: s, displayName: id, groupTitle: "p", subtitle: nil, sourceLabel: nil)
    }

    func testRecentPaneOthersAndInactive() {
        let h: TimeInterval = 3600
        let groups = [
            SessionGroup(id: "/a", title: "a", rows: [row("a1", .idle, ago: 17 * h), row("a2", .working, ago: 5)]),
            SessionGroup(id: "/b", title: "b", rows: [row("b1", .idle, ago: 10 * 60)]),
            SessionGroup(id: "/c", title: "c", rows: [row("c1", .idle, ago: 17 * h)]),
            SessionGroup(id: "/d", title: "d", rows: [row("d1", .idle, ago: 3 * 24 * h)]),
        ]
        let layout = SidebarLayout.build(groups, now: now, minimum: 0)
        XCTAssertEqual(layout.recent.map(\.id), ["a2", "b1"], "按固定顺序，不按时间排")
        XCTAssertEqual(layout.others.map(\.id), ["/a", "/b", "/c"])
        XCTAssertEqual(layout.others.first?.rows.map(\.id), ["a1", "a2"], "全部会话是稳定的完整列表，最近活跃的会话不挪走")
        XCTAssertEqual(layout.inactive.map(\.id), ["/d"])
        XCTAssertEqual(layout.orderedRows.map(\.id), ["a2", "b1", "a1", "c1", "d1"], "快速切换不重复")

        let placements = layout.placements
        XCTAssertEqual(placements["b1"], .init(recent: 2, section: .all, position: 3), "快捷栏编号与 ⌘1–9 一致，列表位置照常")
        XCTAssertEqual(placements["c1"], .init(recent: nil, section: .all, position: 4))
        XCTAssertEqual(placements["d1"], .init(recent: nil, section: .inactive, position: 1))
    }
}

extension SidebarLayoutTests {
    func testFewRecentSessionsAreToppedUpWithTheLatestOthers() {
        let h: TimeInterval = 3600
        func row(_ id: String, _ status: AgentStatus, ago: TimeInterval, missing: Bool = false) -> SidebarRow {
            let host: SessionHost = missing ? .missing(terminalID: UUID()) : .embedded(terminalID: UUID())
            let s = AgentSession(id: id, kind: .claude, sessionID: id, pid: 1, tty: nil, cwd: "/p", name: id, nameIsDerived: false,
                                 host: host, status: status, statusChangedAt: now.addingTimeInterval(-ago))
            return SidebarRow(session: s, displayName: id, groupTitle: "p", subtitle: nil, sourceLabel: nil)
        }
        let groups = [
            SessionGroup(id: "/a", title: "a", rows: [row("old", .idle, ago: 30 * h), row("hot", .working, ago: 5)]),
            SessionGroup(id: "/b", title: "b", rows: [row("mid", .idle, ago: 5 * h), row("ended", .ended, ago: 3 * h),
                                                      row("gone", .idle, ago: 4 * h, missing: true)]),
            SessionGroup(id: "/c", title: "c", rows: [row("newer", .idle, ago: 4 * h)]),
        ]
        let layout = SidebarLayout.build(groups, now: now, minimum: 3)
        XCTAssertEqual(layout.recent.map(\.id), ["hot", "mid", "newer"],
                       "补上最近有动静的，跳过已结束 / 目录缺失的；仍按侧栏顺序")
        XCTAssertEqual(SidebarLayout.build(groups, now: now, minimum: 1).recent.map(\.id), ["hot"], "够数就不补")
    }

    func testRecentPaneCanBeOrderedByTimeWithQuietSessionsLast() {
        let groups = [
            SessionGroup(id: "/a", title: "a", rows: [row("a1", .idle, ago: 50 * 60), row("loop", .idle, ago: 60)]),
            SessionGroup(id: "/b", title: "b", rows: [row("b1", .idle, ago: 9 * 60), row("b2", .working, ago: 30 * 60)]),
        ]
        XCTAssertEqual(SidebarLayout.build(groups, now: now, minimum: 0, order: .time).recent.map(\.id),
                       ["loop", "b1", "b2", "a1"], "最近有动静的在前")
        let quiet = SidebarLayout.build(groups, now: now, minimum: 0, order: .time, sinking: ["loop"])
        XCTAssertEqual(quiet.recent.map(\.id), ["b1", "b2", "a1", "loop"], "完成时不提醒的定时会话排在后面")
        XCTAssertEqual(quiet.placements["b1"]?.recent, 1, "⌘1 跟着排序走")
        XCTAssertEqual(SidebarLayout.build(groups, now: now, minimum: 0, order: .sidebar).recent.map(\.id),
                       ["a1", "loop", "b1", "b2"], "固定顺序和上面列表一致")
    }
}

final class TerminalsGroupTests: ZhHansTestCase {
    func testPlainTerminalsShareOneGroupAndKeepTheirFolder() {
        func s(_ id: String, _ kind: AgentKind, _ cwd: String, host: SessionHost = .embedded(terminalID: UUID())) -> AgentSession {
            AgentSession(id: id, kind: kind, sessionID: kind == .other ? nil : id, pid: 1, tty: nil, cwd: cwd, name: id,
                         nameIsDerived: false, host: host, status: kind == .other ? .unknown : .idle, statusChangedAt: Date())
        }
        let groups = SidebarBuilder.build(sessions: [
            s("claude1", .claude, "/w/app"), s("t1", .other, "/w/app"), s("t2", .other, "/w/web"),
            s("gone", .other, "/w/old", host: .missing(terminalID: UUID())),
        ], project: { ProjectRef(root: $0, branch: nil, cwd: $0) })
        let terminals = groups.first { $0.id == SidebarBuilder.terminalsGroupID }
        XCTAssertEqual(terminals?.title, "终端")
        XCTAssertEqual(Set(terminals?.rows.map(\.id) ?? []), ["t1", "t2"])
        XCTAssertEqual(Set(terminals?.rows.map(\.groupTitle) ?? []), ["app", "web"], "行里显示各自所在的目录")
        XCTAssertEqual(groups.first { $0.id == "/w/app" }?.rows.map(\.id), ["claude1"])
        XCTAssertNotNil(groups.first { $0.id == "/w/old" }, "目录缺失的占位仍按原目录")
    }
}

final class CopySuffixTests: XCTestCase {
    private func names(_ sessionNames: [String]) -> [String] {
        let sessions = sessionNames.enumerated().map { i, name in
            AgentSession(id: "s\(i)", kind: .claude, sessionID: "s\(i)", pid: 1, tty: nil, cwd: "/w/p\(i)", name: name,
                         nameIsDerived: false, host: .embedded(terminalID: UUID()), status: .idle,
                         statusChangedAt: Date(timeIntervalSince1970: Double(1000 - i)))
        }
        let groups = SidebarBuilder.build(sessions: sessions, project: { ProjectRef(root: $0, branch: nil, cwd: $0) })
        return groups.flatMap(\.rows).sorted { $0.id < $1.id }.map(\.displayName)
    }

    func testCopySuffixIsDroppedWhenNothingElseHasTheName() {
        XCTAssertEqual(names(["周报草稿 (2)", "别的"]), ["周报草稿", "别的"], "Claude 转后台时加的「 (2)」去掉")
    }

    func testCopySuffixStaysWhenItTellsSessionsApart() {
        XCTAssertEqual(names(["周报草稿", "周报草稿 (2)"]), ["周报草稿", "周报草稿 (2)"], "真有同名会话时保留")
        XCTAssertEqual(names(["X (2)", "X (3)"]), ["X (2)", "X (3)"], "去掉后会撞名时保留")
        XCTAssertEqual(names(["Version (1)", "PR (abc)"]), ["Version (1)", "PR (abc)"], "只认 N ≥ 2 的数字后缀")
    }
}
