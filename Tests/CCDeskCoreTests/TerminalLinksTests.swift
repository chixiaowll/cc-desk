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

    /// 网址后面紧跟中文：屏幕上是连着写的就截掉中文（不管链接是原样还是转码过的）。
    func testTrailingChineseIsCut() {
        let z = String(TerminalPaths.wideSpacer)
        let rows = ["「https://a.com/x看\(z)一\(z)下\(z)」点开"]
        XCTAssertEqual(TerminalLinks.trimTrailingText("https://a.com/x看一下", rows: rows), "https://a.com/x")
        XCTAssertEqual(TerminalLinks.trimTrailingText("https://a.com/x%E7%9C%8B%E4%B8%80%E4%B8%8B", rows: rows), "https://a.com/x")
        XCTAssertEqual(TerminalLinks.trimTrailingText("https://a.com/x?y=1，", rows: ["看 https://a.com/x?y=1，然后"]), "https://a.com/x?y=1")
    }

    /// 屏幕上显示的就是转码后的网址、或链接里没有中文：不动。
    func testEncodedOrAsciiLinksUntouched() {
        let encoded = "https://a.com/s?q=%E7%9C%8B"
        XCTAssertEqual(TerminalLinks.trimTrailingText(encoded, rows: ["打开 " + encoded]), encoded)
        XCTAssertEqual(TerminalLinks.trimTrailingText("https://a.com/x", rows: ["https://a.com/x 后面"]), "https://a.com/x")
    }
}
