import XCTest
@testable import CCDeskCore

final class IdleSleepTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let twoHours: TimeInterval = 2 * 3600

    private func session(status: AgentStatus = .idle, idleFor: TimeInterval = 3 * 3600, kind: AgentKind = .claude,
                         host: SessionHost = .embedded(terminalID: UUID()), background: Bool = false,
                         pid: Int32? = 42, sid: String? = "s1") -> AgentSession {
        AgentSession(id: "term:x", kind: kind, sessionID: sid, pid: pid, tty: "ttys001", cwd: "/tmp", name: "",
                     nameIsDerived: true, host: host, status: status, statusChangedAt: now.addingTimeInterval(-idleFor),
                     backgroundWork: background)
    }

    private func eligible(_ s: AgentSession, visible: Bool = false, keepAwake: Bool = false, reserved: Bool = false) -> Bool {
        IdleSleep.eligible(s, visible: visible, keepAwake: keepAwake, reservedByTask: reserved)
    }

    func testIdleClaudeInAnEmbeddedTerminalIsACandidate() {
        XCTAssertTrue(eligible(session()))
    }

    func testAnythingBusyOrNotOursStaysAwake() {
        XCTAssertFalse(eligible(session(status: .working)))
        XCTAssertFalse(eligible(session(status: .waiting("Bash"))))
        XCTAssertFalse(eligible(session(status: .ended)))
        XCTAssertFalse(eligible(session(background: true)))
        XCTAssertFalse(eligible(session(kind: .codex)))
        XCTAssertFalse(eligible(session(host: .terminalApp(tty: "ttys002"))))
        XCTAssertFalse(eligible(session(pid: nil)))
        XCTAssertFalse(eligible(session(sid: nil)))
    }

    func testVisibleKeptAwakeOrReservedStaysAwake() {
        XCTAssertFalse(eligible(session(), visible: true))
        XCTAssertFalse(eligible(session(), keepAwake: true))
        XCTAssertFalse(eligible(session(), reserved: true))
    }

    func testIdleTimeCountsFromTheLaterOfLastMessageAndLastSeen() {
        let old = now.addingTimeInterval(-3 * 3600), recent = now.addingTimeInterval(-30 * 60)
        XCTAssertTrue(IdleSleep.idleLongEnough(lastMessage: old, lastSeen: nil, now: now, threshold: twoHours))
        XCTAssertFalse(IdleSleep.idleLongEnough(lastMessage: old, lastSeen: recent, now: now, threshold: twoHours))
        XCTAssertFalse(IdleSleep.idleLongEnough(lastMessage: recent, lastSeen: nil, now: now, threshold: twoHours))
        XCTAssertFalse(IdleSleep.idleLongEnough(lastMessage: nil, lastSeen: nil, now: now, threshold: twoHours))
        XCTAssertFalse(IdleSleep.idleLongEnough(lastMessage: old, lastSeen: nil, now: now, threshold: 0))
    }

    func testLastMessageSkipsCompactionAndResumeMetadata() {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let reply = now.addingTimeInterval(-5 * 3600)
        let lines = [
            #"{"type":"user","timestamp":"\#(f.string(from: reply.addingTimeInterval(-60)))","message":{"content":"hi"}}"#,
            #"{"type":"assistant","timestamp":"\#(f.string(from: reply))","message":{"content":[]}}"#,
            #"{"type":"system","subtype":"compact_boundary","timestamp":"\#(f.string(from: now.addingTimeInterval(-4 * 3600)))"}"#,
            #"{"type":"user","isCompactSummary":true,"timestamp":"\#(f.string(from: now.addingTimeInterval(-4 * 3600)))"}"#,
            #"{"type":"user","timestamp":"\#(f.string(from: now.addingTimeInterval(-60)))","message":{"content":"<command-name>/exit</command-name>"}}"#,
            #"{"type":"user","timestamp":"\#(f.string(from: now.addingTimeInterval(-60)))","message":{"content":"<local-command-stdout>Catch you later!</local-command-stdout>"}}"#,
            #"{"type":"session-owner"}"#,
            #"{"type":"tools-used"}"#,
        ]
        XCTAssertEqual(IdleSleep.lastMessageTime(transcriptTail: lines.joined(separator: "\n")), reply)
        XCTAssertNil(IdleSleep.lastMessageTime(transcriptTail: #"{"type":"session-owner"}"#))
    }

    func testScreenWithAnEmptyPromptAllowsSleep() {
        let screen = """
        ● 看板已更新。
        ────────────────────
        ❯
        ────────────────────
          ⏵⏵ auto mode on (shift+tab to cycle) · ← 3 agents · 1 feedback draft
        """
        XCTAssertTrue(IdleSleep.screenAllowsSleep(screen))
    }

    func testUnsentInputRunningAgentsOrUnknownScreensBlockSleep() {
        XCTAssertFalse(IdleSleep.screenAllowsSleep("❯ 帮我再查一下\n  ⏵⏵ auto mode on"))
        XCTAssertFalse(IdleSleep.screenAllowsSleep("❯\n ◯ general-purpose 正在查阅 2m 15s · ↓ 86.6k tokens"))
        XCTAssertFalse(IdleSleep.screenAllowsSleep("✻ Thinking… (esc to interrupt)\n❯"))
        XCTAssertFalse(IdleSleep.screenAllowsSleep("❯\n  ⏵⏵ auto mode on · ⧉ tracking_info"))
        XCTAssertFalse(IdleSleep.screenAllowsSleep("❯\n  2 background tasks"))
        XCTAssertFalse(IdleSleep.screenAllowsSleep("~/project » "))
        XCTAssertFalse(IdleSleep.screenAllowsSleep(""))
    }

    func testShellCommandsInTheConversationAboveDoNotCount() {
        let screen = (["⏺ Called plugin:slack:slack 2 times, ran 2 shell commands"] + Array(repeating: "  正文", count: 10)
            + ["────", "❯", "────", "  ⏵⏵ auto mode on (shift+tab to cycle) · ← 3 agents"]).joined(separator: "\n")
        XCTAssertTrue(IdleSleep.screenAllowsSleep(screen))
    }

    func testTheLastPromptLineIsTheInputBox() {
        // 上面历史里的「❯ 你说的话」不算输入框。
        XCTAssertTrue(IdleSleep.screenAllowsSleep("❯ 发布好了\n● 好的\n❯\n  ⏵⏵ auto mode on"))
    }

    private func toolUse(_ name: String, input: [String: Any] = [:], at: Date) -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let entry: [String: Any] = [
            "type": "assistant", "timestamp": f.string(from: at),
            "message": ["content": [["type": "tool_use", "name": name, "input": input]]],
        ]
        return String(data: try! JSONSerialization.data(withJSONObject: entry), encoding: .utf8)!
    }

    func testARunningLoopKeepsTheSessionAwake() {
        let recent = toolUse("ScheduleWakeup", input: ["delaySeconds": 1800], at: now.addingTimeInterval(-20 * 60))
        XCTAssertTrue(IdleSleep.hasLiveSchedule(transcriptTail: recent, now: now))
        let stale = toolUse("ScheduleWakeup", input: ["delaySeconds": 1800], at: now.addingTimeInterval(-3 * 3600))
        XCTAssertFalse(IdleSleep.hasLiveSchedule(transcriptTail: stale, now: now))
        let stopped = recent + "\n" + toolUse("ScheduleWakeup", input: ["stop": true], at: now.addingTimeInterval(-60))
        XCTAssertFalse(IdleSleep.hasLiveSchedule(transcriptTail: stopped, now: now))
    }

    func testCronJobsKeepTheSessionAwakeUntilDeleted() {
        let created = toolUse("CronCreate", at: now.addingTimeInterval(-86_400))
        XCTAssertTrue(IdleSleep.hasLiveSchedule(transcriptTail: created, now: now))
        let deleted = created + "\n" + toolUse("CronDelete", at: now.addingTimeInterval(-3600))
        XCTAssertFalse(IdleSleep.hasLiveSchedule(transcriptTail: deleted, now: now))
        XCTAssertFalse(IdleSleep.hasLiveSchedule(transcriptTail: toolUse("Bash", at: now), now: now))
    }

    func testMinutesSettingFallsBackToTheDefault() {
        let defaults = UserDefaults(suiteName: "IdleSleepTests-\(UUID().uuidString)")!
        XCTAssertEqual(IdleSleep.minutes(defaults), 120)
        defaults.set(0, forKey: IdleSleep.defaultsKey)
        XCTAssertEqual(IdleSleep.minutes(defaults), 0)
        defaults.set(37, forKey: IdleSleep.defaultsKey)
        XCTAssertEqual(IdleSleep.minutes(defaults), 120)
    }

    func testAsleepStoreRoundTrips() {
        let defaults = UserDefaults(suiteName: "IdleSleepTests-\(UUID().uuidString)")!
        let id = UUID()
        let value = AsleepSession(sessionID: "s1", kind: .claude, at: now)
        AsleepStore.save([id: value], defaults)
        XCTAssertEqual(AsleepStore.load(defaults), [id: value])
    }

    func testAsleepRowsShowTheLastConversationTimeNotTheSleepTime() {
        let last = now.addingTimeInterval(-5 * 3600)
        XCTAssertEqual(AsleepSession(sessionID: "s", kind: .claude, at: now, lastActive: last).shownAt, last)
        XCTAssertEqual(AsleepSession(sessionID: "s", kind: .claude, at: now).shownAt, now)
        // 旧记录（没有 lastActive 字段）照样能读出来。
        let old = try! JSONDecoder().decode(AsleepSession.self, from: Data(#"{"sessionID":"s","kind":"claude","at":0}"#.utf8))
        XCTAssertNil(old.lastActive)
    }

    func testAnAsleepEndedRowSaysAsleep() {
        let tid = UUID()
        let info = EmbeddedTerminalInfo(id: tid, cwd: "/tmp", tty: nil, title: "t", createdAt: now,
                                        lastSessionID: "s1", endedAt: now, asleep: true)
        let session = SessionBuilder.build(registry: [], processes: ProcessTable(byPID: [:]), embedded: [info], missing: [])
            .first { $0.id == "term:\(tid.uuidString)" }
        XCTAssertEqual(session?.status, .ended)
        XCTAssertEqual(session?.asleep, true)
        let row = SidebarRow(session: session!, displayName: "t", groupTitle: "g", subtitle: nil, sourceLabel: nil)
        XCTAssertEqual(row.statusLabel, L("status.asleep"))
    }
}
