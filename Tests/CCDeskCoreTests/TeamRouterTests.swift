import XCTest
@testable import CCDeskCore

final class TeamRouterTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_793_800_000)
    private let members = ["you", "ops-expert", "data-analyst", "db-expert"]

    private func group(_ status: TeamGroup.Status = .active) -> TeamGroup {
        TeamGroup(id: "g", name: "x", template: "查问题", directory: "/d", owner: "ops-expert", status: status)
    }

    private func message(_ author: String, _ mentions: [String]) -> TeamMessage {
        TeamMessage(groupID: "g", author: author, text: "x", mentions: mentions)
    }

    private func runs(_ count: Int, minutesAgo: Double = 1) -> [TeamRunRecord] {
        (0..<count).map { i in
            TeamRunRecord(id: Int64(i), groupID: "g", member: "ops-expert",
                          startedAt: now.addingTimeInterval(-minutesAgo * 60 - Double(i)), endedAt: nil, status: .done,
                          detail: nil)
        }
    }

    private func decide(_ m: TeamMessage, group: TeamGroup? = nil, recent: [TeamMessage]? = nil, runs: [TeamRunRecord] = [],
                        budgetFrom: Date? = nil) -> TeamRouting {
        TeamRouter.decide(m, group: group ?? self.group(), members: members, recent: recent ?? [m], runs: runs,
                          budgetFrom: budgetFrom, now: now)
    }

    func testOrdinaryMessagesWakeTheirTargets() {
        XCTAssertEqual(decide(message("you", [])), TeamRouting(wake: ["ops-expert"]))
        XCTAssertEqual(decide(message("ops-expert", ["data-analyst", "db-expert"])),
                       TeamRouting(wake: ["data-analyst", "db-expert"]))
        XCTAssertEqual(decide(message("system", ["ops-expert"])), TeamRouting())
    }

    func testTheGroupOwnerReopensPausedOrFinishedGroupsWithAFreshBudget() {
        XCTAssertEqual(decide(message("ops-expert", ["data-analyst"]), group: group(.paused)), TeamRouting(),
                       "暂停时成员的话不叫人")
        XCTAssertEqual(decide(message("data-analyst", []), group: group(.done)), TeamRouting())
        XCTAssertEqual(decide(message("you", []), group: group(.paused), runs: runs(20)),
                       TeamRouting(reopen: true, wake: ["ops-expert"]), "说一句就继续，之前的次数不算")
        XCTAssertEqual(decide(message("you", ["data-analyst"]), group: group(.done)),
                       TeamRouting(reopen: true, wake: ["data-analyst"]), "已结束的群，群主说话就重新打开")
        XCTAssertEqual(decide(message("ops-expert", ["data-analyst"]), runs: runs(20, minutesAgo: 10),
                              budgetFrom: now.addingTimeInterval(-60)),
                       TeamRouting(wake: ["data-analyst"]), "重新进行之前的运行不算预算")
    }

    func testBudgetWakesWhatItCanThenPauses() {
        XCTAssertEqual(decide(message("ops-expert", ["data-analyst", "db-expert"]), runs: runs(19)),
                       TeamRouting(wake: ["data-analyst"], pause: .budget))
        XCTAssertEqual(decide(message("ops-expert", ["data-analyst"]), runs: runs(20)), TeamRouting(pause: .budget))
        XCTAssertEqual(decide(message("ops-expert", ["data-analyst"]), runs: runs(20, minutesAgo: 61)),
                       TeamRouting(wake: ["data-analyst"]), "一小时前的不算")
    }

    func testLoopsStop() {
        let advisers = (0..<8).map { i in
            i % 2 == 0 ? message("data-analyst", ["db-expert"]) : message("db-expert", ["data-analyst"])
        }
        let handed = decide(advisers[7], recent: [message("you", [])] + advisers)
        XCTAssertEqual(handed.wake, ["ops-expert"], "两位顾问来回停下，交给负责人")
        XCTAssertEqual(Set([handed.handedToOwner?.0, handed.handedToOwner?.1].compactMap { $0 }), ["data-analyst", "db-expert"])
        XCTAssertNil(handed.pause)

        let withOwner = (0..<8).map { i in
            i % 2 == 0 ? message("ops-expert", ["data-analyst"]) : message("data-analyst", [])
        }
        XCTAssertEqual(decide(withOwner[7], recent: withOwner), TeamRouting(pause: .loop("data-analyst", "ops-expert")),
                       "负责人也在里面，群暂停等群主")
    }

    func testQueuedWakesRespectStatusAndBudget() {
        XCTAssertEqual(TeamRouter.queued(group: group(), runs: runs(19), budgetFrom: nil, now: now), .wake)
        XCTAssertEqual(TeamRouter.queued(group: group(), runs: runs(20), budgetFrom: nil, now: now), .pause)
        XCTAssertEqual(TeamRouter.queued(group: group(), runs: runs(20, minutesAgo: 5), budgetFrom: now.addingTimeInterval(-60),
                                         now: now), .wake)
        XCTAssertEqual(TeamRouter.queued(group: group(.paused), runs: [], budgetFrom: nil, now: now), .drop)
    }

    func testYourUnaddressedReplyGoesToWhoeverIsWaitingForYou() {
        let asked = [message("ops-expert", ["data-analyst"]), message("data-analyst", ["you"])]
        let reply = message("you", [])
        XCTAssertEqual(decide(reply, recent: asked + [reply]).wake, ["data-analyst"], "回复找你的顾问")
        XCTAssertEqual(decide(message("you", ["db-expert"]), recent: asked + [message("you", ["db-expert"])]).wake,
                       ["db-expert"], "点了名就照点名")
        let answered = asked + [message("you", ["data-analyst"]), message("ops-expert", [])]
        XCTAssertEqual(decide(reply, recent: answered + [reply]).wake, ["ops-expert"], "已经回过了，交给负责人")
        let gone = [message("outsider", ["you"])]
        XCTAssertEqual(decide(reply, recent: gone + [reply]).wake, ["ops-expert"], "不在群里的不算")
    }
}
