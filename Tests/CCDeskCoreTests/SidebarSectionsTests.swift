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
