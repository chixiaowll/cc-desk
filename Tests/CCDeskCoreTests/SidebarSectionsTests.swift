import XCTest
@testable import CCDeskCore

final class SidebarSectionsTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_000_000)

    private func row(_ id: String, _ status: AgentStatus, unread: Bool = false, asleep: Bool = false,
                     host: SessionHost = .embedded(terminalID: UUID())) -> SidebarRow {
        let s = AgentSession(id: id, kind: .claude, sessionID: id, pid: 1, tty: nil, cwd: "/p", name: id, nameIsDerived: false,
                             host: host, status: status, statusChangedAt: now, asleep: asleep)
        var r = SidebarRow(session: s, displayName: id, groupTitle: "p", subtitle: nil, sourceLabel: nil)
        r.unread = unread
        return r
    }

    func testOnlySleepingEndedOrMissingSessionsLeaveTheAwakeSection() {
        for status in [AgentStatus.waiting("Bash"), .working, .idle, .unknown] {
            XCTAssertEqual(SidebarLayout.section(of: row("a", status)), .awake)
        }
        XCTAssertEqual(SidebarLayout.section(of: row("b", .idle, unread: true)), .awake)
        XCTAssertEqual(SidebarLayout.section(of: row("f", .ended, asleep: true)), .asleep)
        XCTAssertEqual(SidebarLayout.section(of: row("g", .ended)), .asleep)
        XCTAssertEqual(SidebarLayout.section(of: row("h", .idle, host: .missing(terminalID: UUID()))), .asleep)
        // 结束了但还没看的：留在醒着的区域，不藏进收起的休眠区
        XCTAssertEqual(SidebarLayout.section(of: row("i", .ended, unread: true)), .awake)
        XCTAssertEqual(SidebarLayout.section(of: row("j", .idle, unread: true, host: .missing(terminalID: UUID()))), .awake)
    }

    func testAwakeSessionsKeepTheirOrderWhateverTheirStatus() {
        func layout(_ a1: AgentStatus, _ b1: AgentStatus) -> SidebarLayout.Result {
            SidebarLayout.build([
                SessionGroup(id: "/a", title: "a", rows: [row("a1", a1), row("a2", .ended, asleep: true)]),
                SessionGroup(id: "/b", title: "b", rows: [row("b1", b1)]),
                SessionGroup(id: "/c", title: "c", rows: [row("c1", .ended, asleep: true)]),
            ])
        }
        let quiet = layout(.idle, .idle), busy = layout(.idle, .waiting(nil))
        XCTAssertEqual(quiet.awakeRows.map(\.id), ["a1", "b1"])
        XCTAssertEqual(busy.awakeRows.map(\.id), ["a1", "b1"], "等批准也不挪位置")
        XCTAssertEqual(quiet.asleep.map(\.id), ["/a", "/c"])
        XCTAssertEqual(quiet.orderedRows.map(\.id), ["a1", "b1", "a2", "c1"], "每个会话只出现一次")
    }

    /// 侧栏 v2 方案 A：醒着但空闲 3 天以上的沉到「更早」，一行一条；在处理、等批准、有未读的不沉。
    func testIdleForDaysSinksToEarlier() {
        func aged(_ id: String, _ status: AgentStatus, days: Double, unread: Bool = false) -> SidebarRow {
            let r = row(id, status, unread: unread)
            let s = r.session
            var copy = SidebarRow(session: AgentSession(id: s.id, kind: s.kind, sessionID: s.sessionID, pid: s.pid, tty: nil, cwd: s.cwd,
                                                        name: s.name, nameIsDerived: false, host: s.host, status: s.status,
                                                        statusChangedAt: now.addingTimeInterval(-days * 86400), asleep: false),
                                  displayName: id, groupTitle: "p", subtitle: nil, sourceLabel: nil)
            copy.unread = unread
            return copy
        }
        let groups = [
            SessionGroup(id: "/a", title: "a", rows: [aged("a-new", .idle, days: 0.1), aged("a-old", .idle, days: 9)]),
            SessionGroup(id: "/b", title: "b", rows: [aged("b-old", .idle, days: 30)]),
            SessionGroup(id: "/c", title: "c", rows: [aged("c-busy", .working, days: 10), aged("c-wait", .waiting(nil), days: 10),
                                                      aged("c-unread", .idle, days: 10, unread: true)]),
        ]
        let l = SidebarLayout.build(groups, now: now)
        XCTAssertEqual(l.awake.map(\.id), ["/a", "/c"], "只剩冷会话的项目不在上面出现")
        XCTAssertEqual(l.awake.flatMap(\.rows).map(\.id), ["a-new", "c-busy", "c-wait", "c-unread"])
        XCTAssertEqual(l.cold.map(\.id), ["a-old", "b-old"], "更早按侧栏固定顺序")
        XCTAssertEqual(l.awakeRows.map(\.id), ["a-new", "c-busy", "c-wait", "c-unread", "a-old", "b-old"], "⌘ 编号跟着显示顺序：先热后冷")
        XCTAssertEqual(SidebarLayout.build(groups).cold, [], "不给 now 就不分")
    }

    func testShortcutNumbersCoverTheFirstNineAwakeSessions() {
        let rows = (1...11).map { row("r\($0)", .idle) } + [row("z", .ended, asleep: true)]
        let placements = SidebarLayout.build([SessionGroup(id: "/a", title: "a", rows: rows)]).placements
        XCTAssertEqual(placements["r1"], .init(number: 1, section: .awake, position: 1))
        XCTAssertEqual(placements["r9"]?.number, 9)
        XCTAssertNil(placements["r10"]?.number)
        XCTAssertEqual(placements["z"], .init(number: nil, section: .asleep, position: 1))
    }
}
