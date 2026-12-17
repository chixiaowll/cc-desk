import XCTest
@testable import CCDeskCore

final class RegistryReaderTests: XCTestCase {
    private func entry(_ json: String) -> RegistryEntry? {
        RegistryReader.parse(Data(json.utf8))
    }

    func testParsesBusySession() throws {
        let e = try XCTUnwrap(entry("""
        {"pid":12667,"sessionId":"b4ef","cwd":"/Users/x/poems","kind":"interactive","entrypoint":"cli",
         "name":"poems-06","nameSource":"derived","status":"busy","statusUpdatedAt":1790906699870}
        """))
        XCTAssertEqual(e.pid, 12667)
        XCTAssertEqual(e.sessionID, "b4ef")
        XCTAssertEqual(e.cwd, "/Users/x/poems")
        XCTAssertEqual(e.name, "poems-06")
        XCTAssertTrue(e.nameIsDerived)
        XCTAssertEqual(e.status, .working)
        XCTAssertEqual(e.entrypoint, "cli")
        XCTAssertEqual(e.statusUpdatedAt.timeIntervalSince1970, 1790906699.870, accuracy: 0.001)
    }

    func testParsesWaitingWithReason() throws {
        let e = try XCTUnwrap(entry("""
        {"pid":1,"sessionId":"s","cwd":"/a","status":"waiting","waitingFor":"input needed","statusUpdatedAt":1}
        """))
        XCTAssertEqual(e.status, .waiting("input needed"))
    }

    func testMissingTimestampFallsBackToDistantPastNotEpoch() throws {
        let e = try XCTUnwrap(entry(#"{"pid":1,"sessionId":"s","cwd":"/a"}"#))
        XCTAssertEqual(e.statusUpdatedAt, .distantPast)
    }

    func testIdleAndUnknownStatus() throws {
        XCTAssertEqual(try XCTUnwrap(entry(#"{"pid":1,"sessionId":"s","cwd":"/a","status":"idle"}"#)).status, .idle)
        XCTAssertEqual(try XCTUnwrap(entry(#"{"pid":1,"sessionId":"s","cwd":"/a","status":"weird"}"#)).status, .unknown)
        XCTAssertEqual(try XCTUnwrap(entry(#"{"pid":1,"sessionId":"s","cwd":"/a"}"#)).status, .unknown)
    }

    func testAutoNameIsNotDerived() throws {
        let e = try XCTUnwrap(entry(#"{"pid":1,"sessionId":"s","cwd":"/a","name":"refactor","nameSource":"auto"}"#))
        XCTAssertFalse(e.nameIsDerived)
    }

    func testFallsBackToUpdatedAtThenStartedAt() throws {
        let a = try XCTUnwrap(entry(#"{"pid":1,"sessionId":"s","cwd":"/a","updatedAt":2000}"#))
        XCTAssertEqual(a.statusUpdatedAt.timeIntervalSince1970, 2, accuracy: 0.001)
        let b = try XCTUnwrap(entry(#"{"pid":1,"sessionId":"s","cwd":"/a","startedAt":3000}"#))
        XCTAssertEqual(b.statusUpdatedAt.timeIntervalSince1970, 3, accuracy: 0.001)
    }

    func testRejectsNonInteractiveSpareAndBroken() {
        XCTAssertNil(entry(#"{"pid":1,"sessionId":"s","cwd":"/a","kind":"background"}"#))
        XCTAssertNil(entry(#"{"pid":1,"sessionId":"s","cwd":"/a","spare":true}"#))
        XCTAssertNil(entry(#"{"pid":1,"cwd":"/a"}"#))
        XCTAssertNil(entry(#"{"pid":1,"sessionId":"","cwd":"/a"}"#))
        XCTAssertNil(entry("not json"))
    }

    func testReadAllSkipsNonJSONAndBrokenFiles() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data(#"{"pid":5,"sessionId":"ok","cwd":"/a"}"#.utf8).write(to: dir.appendingPathComponent("5.json"))
        try Data("{broken".utf8).write(to: dir.appendingPathComponent("6.json"))
        try Data("secret".utf8).write(to: dir.appendingPathComponent("5.abc.key"))
        let all = RegistryReader.readAll(directory: dir)
        XCTAssertEqual(all.map(\.sessionID), ["ok"])
    }

    func testReadAllMissingDirectoryIsEmpty() {
        XCTAssertEqual(RegistryReader.readAll(directory: URL(fileURLWithPath: "/nonexistent/\(UUID())")), [])
    }
}

/// Claude Code 的后台任务：前台进程停放对话后，状态 / 会话 id / 名字取自 `kind: "bg"` 的那条登记。
final class RegistryParkedJobTests: XCTestCase {
    func testParkedInteractiveTakesStatusFromBackgroundJob() {
        let interactive: [String: Any] = [
            "pid": 22881, "sessionId": "7ee28d33", "cwd": "/p", "kind": "interactive", "status": "busy",
            "statusUpdatedAt": 1000, "name": "old-name", "parkedJobId": "94e43ba7",
        ]
        let job: [String: Any] = [
            "pid": 23402, "sessionId": "94e43ba7-300d", "cwd": "/p", "kind": "bg", "jobId": "94e43ba7",
            "status": "idle", "statusUpdatedAt": 9000, "name": "发布流程梳理", "nameSource": "user",
        ]
        let other: [String: Any] = ["pid": 1, "sessionId": "s", "cwd": "/q", "kind": "interactive", "status": "busy"]
        let entries = RegistryReader.entries([interactive, job, other])
        XCTAssertEqual(entries.count, 2, "后台登记不单独成行")
        let parked = entries[0]
        XCTAssertEqual(parked.pid, 22881, "进程仍是前台那个（对应用户看到的终端）")
        XCTAssertEqual(parked.sessionID, "94e43ba7-300d")
        XCTAssertEqual(parked.status, .idle)
        XCTAssertEqual(parked.name, "发布流程梳理")
        XCTAssertEqual(parked.statusUpdatedAt, Date(timeIntervalSince1970: 9))
        XCTAssertEqual(entries[1].status, .working)
        // 后台任务已不在：照旧用前台自己的登记。
        XCTAssertEqual(RegistryReader.entries([interactive]).first?.status, .working)
    }
}

final class ClaudeResumeTests: XCTestCase {
    func testJobsAndParkedAliases() {
        let interactive: [String: Any] = ["pid": 1, "sessionId": "orig", "cwd": "/p", "kind": "interactive",
                                          "status": "busy", "parkedJobId": "j1"]
        let job: [String: Any] = ["pid": 2, "sessionId": "bgsess", "cwd": "/p", "kind": "bg", "jobId": "j1", "status": "idle"]
        let jobs = RegistryReader.jobs([interactive, job])
        XCTAssertEqual(jobs.bySession["bgsess"], .init(jobID: "j1", pid: 2))
        XCTAssertEqual(jobs.parked, ["orig": "bgsess"])
    }

    func testResumeCommandFollowsParkingAndAttachesLiveJobs() {
        let aliases = ["orig": "bgsess", "bgsess": "bg2"]
        XCTAssertEqual(ClaudeResume.target(sessionID: "orig", aliases: aliases), "bg2")
        let live = ["bg2": ClaudeBackgroundJobs.Job(jobID: "j9", pid: 5)]
        XCTAssertEqual(ClaudeResume.command(sessionID: "orig", aliases: aliases, liveJobs: live).command, "claude attach 'j9'")
        let ended = ClaudeResume.command(sessionID: "orig", aliases: aliases, liveJobs: [:])
        XCTAssertEqual(ended.command, #"claude --resume 'bg2' --settings '{"tui":"fullscreen"}'"#)
        XCTAssertEqual(ended.sessionID, "bg2")
        XCTAssertEqual(ClaudeResume.command(sessionID: "plain", aliases: [:], liveJobs: [:]).command, #"claude --resume 'plain' --settings '{"tui":"fullscreen"}'"#)
        // 环形的别名不会死循环。
        XCTAssertEqual(ClaudeResume.target(sessionID: "a", aliases: ["a": "b", "b": "a"]).count, 1)
    }
}

final class ClaudeTranscriptCheckTests: XCTestCase {
    func testExistsOnlyWithTranscriptFile() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ct-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("-p-app"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("{}\n".utf8).write(to: root.appendingPathComponent("-p-app/real.jsonl"))
        XCTAssertTrue(ClaudeTranscriptCheck.exists(sessionID: "real", root: root))
        XCTAssertFalse(ClaudeTranscriptCheck.exists(sessionID: "never-started", root: root))
        XCTAssertFalse(ClaudeTranscriptCheck.exists(sessionID: "../x", root: root))
        XCTAssertFalse(ClaudeTranscriptCheck.exists(sessionID: "", root: root))
    }
}

final class ClaudeAttachClientsTests: XCTestCase {
    func testAttachClientShowsItsBackgroundJob() {
        XCTAssertEqual(ClaudeAttachClients.jobID(argv: ["claude", "attach", "4df349c8"]), "4df349c8")
        XCTAssertEqual(ClaudeAttachClients.jobID(argv: ["/opt/x/claude.exe", "attach", "j1"]), "j1")
        XCTAssertNil(ClaudeAttachClients.jobID(argv: ["claude", "--resume", "x"]))
        XCTAssertNil(ClaudeAttachClients.jobID(argv: ["claude", "attach", "--help"]))

        let bgObj: [String: Any] = ["pid": 66801, "sessionId": "4df349c8-full", "cwd": "/p/app", "kind": "bg", "jobId": "4df349c8",
                                    "status": "busy", "name": "PRD (2)", "statusUpdatedAt": 5000]
        let jobs = RegistryReader.jobs([bgObj]).bySession
        let table = ProcessTable(byPID: [
            56911: ProcInfo(pid: 56911, ppid: 1, tty: "ttys033", command: "claude", args: "claude attach 4df349c8"),
            70000: ProcInfo(pid: 70000, ppid: 1, tty: nil, command: "claude", args: "claude attach 4df349c8"),
            70001: ProcInfo(pid: 70001, ppid: 1, tty: "ttys040", command: "claude", args: "claude attach missing"),
        ])
        let entries = ClaudeAttachClients.entries(processes: table, jobs: jobs)
        XCTAssertEqual(entries.count, 1, "没有 tty / 对不上后台任务的不算")
        XCTAssertEqual(entries.first?.pid, 56911)
        XCTAssertEqual(entries.first?.sessionID, "4df349c8-full")
        XCTAssertEqual(entries.first?.status, .working)
        XCTAssertEqual(entries.first?.name, "PRD (2)")
        XCTAssertEqual(entries.first?.cwd, "/p/app")
    }
}

final class BackgroundJobSessionsTests: XCTestCase {
    func testUnattachedJobsBecomeBackgroundRows() {
        let bg: [String: Any] = ["pid": 5, "sessionId": "jobsess", "cwd": "/p/app", "kind": "bg", "jobId": "j1",
                                 "status": "busy", "name": "整理文档", "statusUpdatedAt": 2000]
        let attached: [String: Any] = ["pid": 6, "sessionId": "shown", "cwd": "/p/app", "kind": "bg", "jobId": "j2", "status": "idle"]
        let assistant: [String: Any] = ["pid": 7, "sessionId": "mine", "cwd": "/internal/assistant", "kind": "bg", "jobId": "j3",
                                        "status": "idle"]
        let jobs = RegistryReader.jobs([bg, attached, assistant]).bySession
        let existing = [AgentSession(id: "term:x", kind: .claude, sessionID: "shown", pid: 9, tty: "ttys1", cwd: "/p/app",
                                     name: "", nameIsDerived: true, host: .embedded(terminalID: UUID()), status: .idle,
                                     statusChangedAt: Date())]
        let rows = BackgroundJobSessions.sessions(jobs: jobs, existing: existing, internalDirectory: "/internal/assistant")
        XCTAssertEqual(rows.map(\.id), ["claude-job:j1"], "已接在终端里的、助手自己的不单独成行")
        XCTAssertEqual(rows.first?.host, .background(jobID: "j1"))
        XCTAssertEqual(rows.first?.status, .working)
        XCTAssertEqual(rows.first?.name, "整理文档")
        XCTAssertEqual(rows.first?.sessionID, "jobsess")
    }
}
