import XCTest
@testable import CCDeskCore

final class SessionSwitcherTests: XCTestCase {
    private let items = [
        SessionSwitcher.Item(id: "a", name: "需求文档整理", project: "web-app", agent: "Claude", model: "Opus 5.5"),
        SessionSwitcher.Item(id: "b", name: "开发 harness", project: "ml-harness", agent: "Claude", model: "Opus 5.5"),
        SessionSwitcher.Item(id: "c", name: "hi", project: "codex", agent: "Codex", model: "nemotron"),
        SessionSwitcher.Item(id: "d", name: "日志清理", project: "ml-inference", agent: "Claude", model: "Fable 5"),
    ]

    func testRankMatchesNameProjectAgentModel() {
        XCTAssertEqual(SessionSwitcher.rank(items, query: "").map(\.id), ["a", "b", "c", "d"])
        XCTAssertEqual(SessionSwitcher.rank(items, query: "ml").map(\.id), ["b", "d"])
        // 名字里命中排在只在项目里命中之前。
        XCTAssertEqual(SessionSwitcher.rank(items, query: "harness").map(\.id), ["b"])
        XCTAssertEqual(SessionSwitcher.rank(items, query: "codex").map(\.id), ["c"])
        XCTAssertEqual(SessionSwitcher.rank(items, query: "fable").map(\.id), ["d"])
        XCTAssertEqual(SessionSwitcher.rank(items, query: "日志").map(\.id), ["d"])
        XCTAssertEqual(SessionSwitcher.rank(items, query: "claude ml").map(\.id), ["b", "d"])
        XCTAssertEqual(SessionSwitcher.rank(items, query: "zzz"), [])
    }

    func testInitialSelectionIsPreviousSession() {
        XCTAssertEqual(SessionSwitcher.initialSelection(items, query: "", current: "d", recent: ["d", "b", "a"]), 1)
        XCTAssertEqual(SessionSwitcher.initialSelection(items, query: "", current: "a", recent: []), 1)
        XCTAssertEqual(SessionSwitcher.initialSelection(items, query: "al", current: "b", recent: ["b", "a"]), 0)
    }

    func testAdjacentWrapsAround() {
        let ids = ["a", "b", "c"]
        XCTAssertEqual(SessionSwitcher.adjacent(ids, current: "a", step: 1), "b")
        XCTAssertEqual(SessionSwitcher.adjacent(ids, current: "c", step: 1), "a")
        XCTAssertEqual(SessionSwitcher.adjacent(ids, current: "a", step: -1), "c")
        XCTAssertEqual(SessionSwitcher.adjacent(ids, current: nil, step: -1), "c")
        XCTAssertNil(SessionSwitcher.adjacent([], current: "a", step: 1))
    }

    func testNoteSelectedKeepsRecentFirst() {
        XCTAssertEqual(SessionSwitcher.noteSelected("b", in: ["a", "b", "c"]), ["b", "a", "c"])
        XCTAssertEqual(SessionSwitcher.noteSelected("x", in: ["a", "b"], limit: 2), ["x", "a"])
    }
}
