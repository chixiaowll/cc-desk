import XCTest
@testable import CCDeskCore

/// 等你的三种：批准 / 回答 / 说不准（只看 agent 上报的固定值）。
final class WaitingTests: ZhHansTestCase {
    private func row(_ reason: String?, agent: AgentKind) -> SidebarRow {
        SidebarRow(session: AgentSession(id: "a", kind: agent, sessionID: "a", pid: 1, tty: nil, cwd: "/a", name: "攻略",
                                         nameIsDerived: false, host: .embedded(terminalID: UUID()), status: .waiting(reason),
                                         statusChangedAt: Date()),
                   displayName: "攻略", groupTitle: "poems", subtitle: nil, sourceLabel: nil)
    }

    private func event(_ row: SidebarRow) -> StatusEvent? {
        TransitionDetector.events(previous: ["a": .working], rows: [row]).first
    }

    func testClaudeFixedValues() {
        XCTAssertEqual(WaitingKind.of(reason: "permission prompt", agent: .claude), .approval)
        XCTAssertEqual(WaitingKind.of(reason: "sandbox request", agent: .claude), .approval)
        XCTAssertEqual(WaitingKind.of(reason: "input needed", agent: .claude), .answer)
        for unknown in ["dialog open", "goal proposal", "please approve", ""] {
            XCTAssertEqual(WaitingKind.of(reason: unknown, agent: .claude), .other, unknown)
        }
        XCTAssertEqual(WaitingKind.of(reason: nil, agent: .claude), .other)
    }

    func testOtherAgentsReportTheCommandItself() {
        XCTAssertEqual(WaitingKind.of(reason: "Bash: ls", agent: .codex), .approval)
        XCTAssertEqual(WaitingKind.of(reason: nil, agent: .codex), .other)
    }

    func testFixedValuesAreNotShownButUnknownOnesAre() {
        XCTAssertNil(WaitingKind.detail(reason: "permission prompt", agent: .claude))
        XCTAssertEqual(WaitingKind.detail(reason: "dialog open", agent: .claude), "dialog open")
        XCTAssertEqual(WaitingKind.detail(reason: "Bash: ls", agent: .codex), "Bash: ls")
    }

    func testSidebarLabel() {
        XCTAssertEqual(row("permission prompt", agent: .claude).statusLabel, "等批准")
        XCTAssertEqual(row("input needed", agent: .claude).statusLabel, "等回答")
        XCTAssertEqual(row("dialog open", agent: .claude).statusLabel, "等处理")
    }

    func testOnlyApprovalNotificationsCarryButtons() {
        let approval = event(row("permission prompt", agent: .claude))
        XCTAssertEqual(approval?.title, "攻略 需要批准")
        XCTAssertEqual(approval?.actionable, true)
        let answer = event(row("input needed", agent: .claude))
        XCTAssertEqual(answer?.title, "攻略 等你回答")
        XCTAssertEqual(answer?.actionable, false)
        let other = event(row("dialog open", agent: .claude))
        XCTAssertEqual(other?.title, "攻略 等你处理")
        XCTAssertEqual(other?.body, "dialog open")
        XCTAssertEqual(other?.actionable, false)
    }

    /// 提问时回车会选中第一个选项：批准一律不发键。
    func testApprovingAQuestionIsRefused() {
        let host = SessionHost.embedded(terminalID: UUID())
        XCTAssertEqual(ApprovalNotification.decide(expectedReason: "input needed", host: host, agent: .claude,
                                                   status: .waiting("input needed")), .notWaiting)
        XCTAssertEqual(ApprovalNotification.decide(expectedReason: "permission prompt", host: host, agent: .claude,
                                                   status: .waiting("permission prompt")), .apply)
    }

    func testPushAndAssistantWording() {
        let question = row("input needed", agent: .claude)
        XCTAssertEqual(event(question).map { PushMessage.make(event: $0, row: question).body }, "等回答")
        XCTAssertEqual(AssistantContext.statusCode(.waiting("input needed"), agent: .claude), "waiting_for_answer")
        XCTAssertEqual(AssistantContext.statusCode(.waiting("dialog open"), agent: .claude), "waiting_for_user")
        XCTAssertEqual(SpokenStatus.announcement(previous: .working, current: .waiting("input needed"), agent: .claude), "等你回答")
    }
}
