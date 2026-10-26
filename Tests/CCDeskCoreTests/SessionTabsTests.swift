import XCTest
@testable import CCDeskCore

final class SessionTabsTests: XCTestCase {
    func testCurrentSessionIsAppendedWhenNotRecent() {
        XCTAssertEqual(SessionTabs.ids(recent: ["a", "b"], current: "x"), ["a", "b", "x"])
        XCTAssertEqual(SessionTabs.ids(recent: ["a", "b"], current: "b"), ["a", "b"])
        XCTAssertEqual(SessionTabs.ids(recent: ["a"], current: nil), ["a"])
    }

    func testTabsShareTheWidthUpToTheMaximum() {
        let wide = SessionTabs.layout(["a", "b"], current: "a", available: 1000, minWidth: 100, maxWidth: 200, overflowWidth: 40)
        XCTAssertEqual(wide.visible, ["a", "b"])
        XCTAssertEqual(wide.tabWidth, 200)
        let tight = SessionTabs.layout(["a", "b", "c"], current: "a", available: 360, minWidth: 100, maxWidth: 200, overflowWidth: 40)
        XCTAssertEqual(tight.overflow, [])
        XCTAssertEqual(tight.tabWidth, 120)
    }

    func testOverflowKeepsTheCurrentSessionVisible() {
        let ids = ["a", "b", "c", "d", "e"]
        let layout = SessionTabs.layout(ids, current: "e", available: 340, minWidth: 100, maxWidth: 200, overflowWidth: 40)
        XCTAssertEqual(layout.visible, ["a", "b", "e"], "当前会话换到最后一个露出来的位置")
        XCTAssertEqual(layout.overflow, ["c", "d"])
        XCTAssertEqual(layout.tabWidth, 100)

        let none = SessionTabs.layout(ids, current: "b", available: 50, minWidth: 100, maxWidth: 200, overflowWidth: 40)
        XCTAssertEqual(none.visible, ["b"], "再窄也至少露出当前会话")
        XCTAssertEqual(none.overflow, ["a", "c", "d", "e"])
        XCTAssertTrue(SessionTabs.layout([], current: nil, available: 300, minWidth: 100, maxWidth: 200, overflowWidth: 40).visible.isEmpty)
    }
}
