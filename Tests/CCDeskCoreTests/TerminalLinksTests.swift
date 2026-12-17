import XCTest
@testable import CCDeskCore

final class TerminalLinksTests: XCTestCase {
    private let url = "https://gitlab.example.com/a/b/-/pipelines?ref=master"

    func testDropsListMarkerJoinedFromNextRow() {
        let rows = ["   - 后台: \(url)", "   - 后台: https://x.example.com/p"]
        XCTAssertEqual(TerminalLinks.trimJoinedListMarker(url + "-", rows: rows), url)
    }

    func testDropsNumberedMarker() {
        let rows = ["1. \(url)   ", "2. 下一条"]
        XCTAssertEqual(TerminalLinks.trimJoinedListMarker(url + "2.", rows: rows), url)
    }

    func testKeepsLinkThatReallyEndsWithDash() {
        let link = "https://example.com/a-"
        let rows = ["see \(link) here", "- item"]
        XCTAssertEqual(TerminalLinks.trimJoinedListMarker(link, rows: rows), link)
    }

    func testKeepsGenuineWrappedLink() {
        let rows = ["https://example.com/very/long", "-path/rest"]
        let link = "https://example.com/very/long-path/rest"
        XCTAssertEqual(TerminalLinks.trimJoinedListMarker(link, rows: rows), link)
    }

    func testPlainLinkUnchanged() {
        XCTAssertEqual(TerminalLinks.trimJoinedListMarker(url, rows: [url, "- x"]), url)
    }

    func testMissingFileFallsBackToNestedMatch() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("links-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: root) }
        let nested = root.appendingPathComponent("资料/notes")
        try fm.createDirectory(at: nested, withIntermediateDirectories: true)
        try "x".write(to: nested.appendingPathComponent("自评.md"), atomically: true, encoding: .utf8)
        XCTAssertEqual(MissingFileLink.resolve(root.path + "/notes/自评.md"), .found(nested.path + "/自评.md"))
        XCTAssertEqual(MissingFileLink.resolve(root.path + "/notes/还没写.md"), .missing(nearestDir: root.path))
        XCTAssertEqual(MissingFileLink.localPath("file:///tmp/a%20b.md"), "/tmp/a b.md")
        XCTAssertNil(MissingFileLink.localPath("https://example.com/a.md"))
    }
}
