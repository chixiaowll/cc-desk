import XCTest
@testable import CCDeskCore

/// 手动基准：`CCDESK_BENCH_TRANSCRIPT=<某个大会话记录.jsonl> swift test --filter TouchedFilesBenchTests`，
/// 量「改动的文件」面板从头读一份记录要多久（设计 §17）。没设环境变量时跳过。
final class TouchedFilesBenchTests: XCTestCase {
    func testFullReadOfALargeTranscript() throws {
        guard let path = ProcessInfo.processInfo.environment["CCDESK_BENCH_TRANSCRIPT"] else {
            throw XCTSkip("set CCDESK_BENCH_TRANSCRIPT to run")
        }
        let tracker = TouchedFilesTracker(url: URL(fileURLWithPath: path), kind: .claude, cwd: "/")
        let started = Date()
        tracker.refresh()
        let seconds = Date().timeIntervalSince(started)
        print(String(format: "BENCH full read: %.2f s, %d files, %d mentions", seconds,
                     tracker.log.files().count, tracker.log.mentions.files().count))
    }
}
