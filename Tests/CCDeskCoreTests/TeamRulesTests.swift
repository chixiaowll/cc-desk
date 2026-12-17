import XCTest
@testable import CCDeskCore

final class TeamRulesTests: XCTestCase {
    private let candidates: [(name: String, title: String)] = [
        ("team-lead", "组长"), ("data-analyst", "数据专家"), ("data", "数据"), ("you", "你"),
    ]

    func testMentionsMatchTitlesOrNamesLongestFirst() {
        XCTAssertEqual(TeamRules.mentions(in: "@数据专家 拉一下，@组长 看看", candidates: candidates),
                       ["data-analyst", "team-lead"])
        XCTAssertEqual(TeamRules.mentions(in: "@数据 也行", candidates: candidates), ["data"])
        XCTAssertEqual(TeamRules.mentions(in: "＠team-lead 和 @你", candidates: candidates), ["team-lead", "you"])
        XCTAssertEqual(TeamRules.mentions(in: "@组长@组长 没有别人", candidates: candidates), ["team-lead"], "不重复")
        XCTAssertEqual(TeamRules.mentions(in: "邮箱 a@b.com", candidates: candidates), [])
        XCTAssertEqual(TeamRules.mentions(in: "@database 不是 @data", candidates: candidates), ["data"], "英文名要在词边界上")
        XCTAssertEqual(TeamRules.mentions(in: "@team-lead，好", candidates: candidates), ["team-lead"])
    }

    private func message(_ author: String, _ mentions: [String], id: Int64 = 0) -> TeamMessage {
        TeamMessage(id: id, groupID: "g", author: author, text: "x", mentions: mentions)
    }

    func testWakesMentionedMembersAndFallsBackToTheOwner() {
        let members = ["you", "ops-expert", "data-analyst"]
        XCTAssertEqual(TeamRules.wakes(for: message("ops-expert", ["data-analyst", "ops-expert", "you"]), members: members,
                                       owner: "ops-expert"), ["data-analyst"], "不叫自己，不叫群主")
        XCTAssertEqual(TeamRules.wakes(for: message("you", []), members: members, owner: "ops-expert"), ["ops-expert"],
                       "群主没 @ 谁就交给负责人")
        XCTAssertEqual(TeamRules.wakes(for: message("you", ["data-analyst"]), members: members, owner: "ops-expert"),
                       ["data-analyst"])
        XCTAssertEqual(TeamRules.wakes(for: message("data-analyst", []), members: members, owner: "ops-expert"),
                       ["ops-expert"], "顾问答完没 @ 人，交回负责人")
        XCTAssertEqual(TeamRules.wakes(for: message("ops-expert", []), members: members, owner: "ops-expert"), [],
                       "负责人自己说话没 @ 人，不叫谁")
        XCTAssertEqual(TeamRules.wakes(for: message("data-analyst", ["you"]), members: members, owner: "ops-expert"), [],
                       "只 @ 群主的，等群主")
        XCTAssertEqual(TeamRules.wakes(for: message("system", ["ops-expert"]), members: members, owner: "ops-expert"), [],
                       "系统消息不叫人")
        XCTAssertEqual(TeamRules.wakes(for: message("ops-expert", ["outsider"]), members: members, owner: "ops-expert"), [],
                       "不在群里的不叫")
    }

    private let loopMembers = ["you", "ops-expert", "data-analyst", "db-expert"]

    private func bouncing(_ count: Int) -> [TeamMessage] {
        (0..<count).map { i in i % 2 == 0 ? message("ops-expert", ["data-analyst"]) : message("data-analyst", ["ops-expert"]) }
    }

    private func loop(_ recent: [TeamMessage], owner: String = "ops-expert") -> (String, String)? {
        TeamRules.loop(in: recent, members: loopMembers, owner: owner)
    }

    func testLoopsBetweenTwoMembersAreCaught() {
        let start = [message("you", ["ops-expert"])]
        XCTAssertNil(loop(start + bouncing(7)), "来回不到 4 次")
        let pair = loop(start + bouncing(8))
        XCTAssertEqual(Set([pair?.0, pair?.1].compactMap { $0 }), ["ops-expert", "data-analyst"], "来回 4 次就停")
        XCTAssertNil(loop(start + bouncing(7) + [message("ops-expert", ["data-analyst"])]), "同一个人连发两条不算来回")
        XCTAssertNil(loop(start + bouncing(8) + [message("you", ["ops-expert"])]), "群主插话就重新算")
        XCTAssertNil(loop(start + bouncing(4) + [message("ops-expert", ["data-analyst", "db-expert"])] + bouncing(4)),
                     "中间有一条叫醒了两个人，从那之后重新算")
    }

    func testImplicitHandBacksCountAsRoundTrips() {
        let quietReplies = (0..<8).map { i in
            i % 2 == 0 ? message("ops-expert", ["data-analyst"]) : message("data-analyst", [])
        }
        let pair = loop([message("you", ["ops-expert"])] + quietReplies)
        XCTAssertEqual(Set([pair?.0, pair?.1].compactMap { $0 }), ["ops-expert", "data-analyst"],
                       "顾问不点名、自动交回负责人，也算来回")
    }

    func testBudgetCountsTheLastHour() {
        let now = Date(timeIntervalSince1970: 1_793_800_000)
        let runs = (0..<20).map { i in
            TeamRunRecord(id: Int64(i), groupID: "g", member: "m", startedAt: now.addingTimeInterval(-Double(i) * 60),
                          endedAt: nil, status: .done, detail: nil)
        }
        XCTAssertTrue(TeamRules.overBudget(runs: runs, now: now))
        XCTAssertFalse(TeamRules.overBudget(runs: Array(runs.prefix(19)), now: now))
        XCTAssertEqual(TeamRules.budgetLeft(runs: Array(runs.prefix(18)), now: now), 2)
        XCTAssertFalse(TeamRules.overBudget(runs: runs, now: now.addingTimeInterval(3600)), "一小时前的不算")
    }
}
