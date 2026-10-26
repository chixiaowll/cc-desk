import XCTest
@testable import CCDeskCore

final class TranscriptArchiveTests: XCTestCase {
    func testActionDecisions() {
        let t = Date(timeIntervalSince1970: 1000)
        XCTAssertEqual(TranscriptArchive.action(sourceSize: 10, sourceModified: t, archivedSize: nil, archivedModified: nil), .clone)
        XCTAssertEqual(TranscriptArchive.action(sourceSize: 10, sourceModified: t, archivedSize: 10, archivedModified: t), .skip)
        XCTAssertEqual(TranscriptArchive.action(sourceSize: 20, sourceModified: t.addingTimeInterval(5), archivedSize: 10,
                                                archivedModified: t), .clone)
        XCTAssertEqual(TranscriptArchive.action(sourceSize: 5, sourceModified: t, archivedSize: 10, archivedModified: t),
                       .keepOldThenClone, "原文件变短：旧备份要留下")
        XCTAssertEqual(TranscriptArchive.action(sourceSize: 10, sourceModified: t.addingTimeInterval(60), archivedSize: 10,
                                                archivedModified: t), .clone)
    }

    func testArchivedPathMirrorsSourceLayout() {
        let source = TranscriptArchive.Source(name: "claude", root: URL(fileURLWithPath: "/h/.claude/projects"))
        let archive = URL(fileURLWithPath: "/h/.cc-desk/archive")
        XCTAssertEqual(TranscriptArchive.archivedURL(for: URL(fileURLWithPath: "/h/.claude/projects/-p/s1.jsonl"), source: source,
                                                     archiveRoot: archive)?.path, "/h/.cc-desk/archive/claude/-p/s1.jsonl")
        XCTAssertNil(TranscriptArchive.archivedURL(for: URL(fileURLWithPath: "/elsewhere/s.jsonl"), source: source, archiveRoot: archive))
        let kept = TranscriptArchive.keptName(for: URL(fileURLWithPath: "/a/s1.jsonl"), at: Date(timeIntervalSince1970: 0))
        XCTAssertTrue(kept.lastPathComponent.hasPrefix("s1.") && kept.pathExtension == "jsonl")
        XCTAssertNotEqual(kept.lastPathComponent, "s1.jsonl")
    }

    func testCloneKeepsContentAndModifiedTimeSoNextRoundSkips() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("arch-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let src = dir.appendingPathComponent("src/-p/s1.jsonl")
        try FileManager.default.createDirectory(at: src.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{\"a\":1}\n".utf8).write(to: src)
        let dst = dir.appendingPathComponent("archive/claude/-p/s1.jsonl")
        XCTAssertTrue(TranscriptArchive.cloneReplacing(src, to: dst))
        XCTAssertEqual(try Data(contentsOf: dst), try Data(contentsOf: src))
        let a = try FileManager.default.attributesOfItem(atPath: src.path)
        let b = try FileManager.default.attributesOfItem(atPath: dst.path)
        XCTAssertEqual(TranscriptArchive.action(sourceSize: (a[.size] as! NSNumber).int64Value, sourceModified: a[.modificationDate] as! Date,
                                                archivedSize: (b[.size] as! NSNumber).int64Value,
                                                archivedModified: b[.modificationDate] as? Date), .skip)
        // 原文件被删：备份还在。
        try FileManager.default.removeItem(at: src)
        XCTAssertTrue(FileManager.default.fileExists(atPath: dst.path))
        // 没有临时文件残留。
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: dst.deletingLastPathComponent().path).filter { $0.hasSuffix(".tmp") }
        XCTAssertEqual(leftovers, [])
    }
}
