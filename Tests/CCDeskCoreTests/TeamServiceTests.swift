import XCTest
@testable import CCDeskCore

final class TeamServiceTests: XCTestCase {
    private var root: URL!
    private var db: TeamDatabase!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("groups-\(UUID().uuidString)")
        db = try TeamDatabase(url: root.appendingPathComponent("team.sqlite"))
    }

    override func tearDown() {
        db = nil
        try? FileManager.default.removeItem(at: root)
    }

    private let template = TeamTemplate(name: "查问题", folders: ["1-现象"], readme: "# {{群名}}\n{{需求}}", guide: "g")

    func testCreatingAGroupHandsTheRequirementToTheOwner() throws {
        let owner = TeamExpert(name: "ops-expert", title: "排障专家")
        let group = try TeamService.createGroup(db: db, name: "接口超时", template: template, requirement: "p99 变高",
                                                owner: owner, root: root, now: Date(timeIntervalSince1970: 1_793_800_000),
                                                id: "g1")
        XCTAssertEqual(db.group("g1"), group)
        XCTAssertEqual(group.owner, "ops-expert")
        XCTAssertTrue(FileManager.default.fileExists(atPath: group.directory + "/1-现象"))
        XCTAssertEqual(db.members(of: "g1").map(\.name), ["ops-expert", TeamAuthor.you])
        let first = try XCTUnwrap(db.messages(in: "g1").first)
        XCTAssertEqual(first.author, TeamAuthor.you)
        XCTAssertEqual(first.mentions, ["ops-expert"])
        XCTAssertEqual(first.text, "@排障专家 p99 变高")
        let byDefault = try TeamService.createGroup(db: db, name: "随便问问", template: template, requirement: "r", root: root,
                                                    id: "g2")
        XCTAssertEqual(byDefault.owner, TeamRoster.leadName, "默认组长负责")
    }

    func testPostParsesMentionsAndInviteAddsTheExpert() throws {
        _ = try TeamService.createGroup(db: db, name: "x", template: template, requirement: "r", root: root, id: "g1")
        let expert = TeamExpert(name: "data-analyst", title: "数据专家")
        let invite = try TeamService.invite(db: db, group: "g1", expert: expert, by: TeamRoster.leadName, task: "点击率口径是什么")
        XCTAssertEqual(invite.text, "@数据专家 点击率口径是什么")
        XCTAssertEqual(invite.mentions, ["data-analyst"])
        XCTAssertTrue(db.members(of: "g1").map(\.name).contains("data-analyst"))

        let roster = [TeamExpert(name: TeamRoster.leadName, title: "组长"), expert]
        let message = try TeamService.post(db: db, group: "g1", author: "data-analyst", text: "口径见文件",
                                           mentions: ["组长", "群主"], files: ["2-调研/a.md"], roster: roster)
        XCTAssertEqual(message.mentions, [TeamRoster.leadName, "you"], "--mention 认显示名")
        XCTAssertEqual(message.files, ["2-调研/a.md"])
        XCTAssertEqual(TeamService.title(of: "data-analyst", roster: roster), "数据专家")
        XCTAssertEqual(TeamService.title(of: "you", roster: roster), "群主")
        XCTAssertEqual(TeamService.title(of: "someone", roster: roster), "someone")
    }

    func testOnlyTheGroupOwnersTextMentionsCount() throws {
        _ = try TeamService.createGroup(db: db, name: "x", template: template, requirement: "r", root: root, id: "g1")
        let analyst = TeamExpert(name: "data-analyst", title: "数据专家")
        let reviewer = TeamExpert(name: TeamRoster.reviewerName, title: "评审员")
        let roster = [TeamExpert(name: TeamRoster.leadName, title: "组长"), analyst, reviewer]
        try TeamService.invite(db: db, group: "g1", expert: analyst, by: TeamRoster.leadName, task: "t")

        let byExpert = try TeamService.post(db: db, group: "g1", author: TeamRoster.leadName, text: "谢谢 @数据专家",
                                            roster: roster)
        XCTAssertEqual(byExpert.mentions, [], "专家正文里的 @ 不叫人")
        XCTAssertThrowsError(try TeamService.post(db: db, group: "g1", author: TeamRoster.leadName, text: "x",
                                                  mentions: ["评审员"], roster: roster)) { error in
            XCTAssertEqual(error as? TeamService.Failure, .notAMember("评审员"), "专家点名不在群里的人要报错")
        }

        let byYou = try TeamService.post(db: db, group: "g1", author: TeamAuthor.you, text: "@评审员 帮忙看看，@数据专家 也看下",
                                         roster: roster)
        XCTAssertEqual(byYou.mentions, [TeamRoster.reviewerName, "data-analyst"])
        XCTAssertTrue(db.members(of: "g1").map(\.name).contains(TeamRoster.reviewerName), "群主 @ 的专家自动进群")
    }

    func testReadMarkOnlyMovesPastMessagesAlreadyRead() throws {
        _ = try TeamService.createGroup(db: db, name: "x", template: template, requirement: "r", root: root, id: "g1")
        let roster = [TeamExpert(name: TeamRoster.leadName, title: "组长")]
        let first = try XCTUnwrap(db.messages(in: "g1").last)
        try db.markRead(first.id, member: TeamRoster.leadName, group: "g1")

        let mine = try TeamService.post(db: db, group: "g1", author: TeamRoster.leadName, text: "收到", roster: roster)
        try TeamService.markReadAfterPosting(db: db, message: mine)
        XCTAssertEqual(db.members(of: "g1").first { $0.name == TeamRoster.leadName }?.lastRead, mine.id)

        let yours = try TeamService.post(db: db, group: "g1", author: TeamAuthor.you, text: "补充一点", roster: roster)
        let next = try TeamService.post(db: db, group: "g1", author: TeamRoster.leadName, text: "好", roster: roster)
        try TeamService.markReadAfterPosting(db: db, message: next)
        XCTAssertEqual(db.members(of: "g1").first { $0.name == TeamRoster.leadName }?.lastRead, mine.id,
                       "群主那条 #\(yours.id) 还没读，不能跳过")
    }
}
