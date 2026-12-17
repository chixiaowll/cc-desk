import XCTest
@testable import CCDeskCore

final class TeamTemplatesTests: XCTestCase {
    private var dir: URL!

    override func setUp() {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("templates-\(UUID().uuidString)")
    }

    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    func testInstallKeepsYourEditsAndLoadReadsThemBack() throws {
        try TeamTemplates.install(into: dir)
        let readme = dir.appendingPathComponent("查问题/README.md")
        try "# 改过的 {{群名}}".write(to: readme, atomically: true, encoding: .utf8)
        try TeamTemplates.install(into: dir)
        let loaded = TeamTemplates.load(from: dir)
        XCTAssertEqual(Set(loaded.map(\.name)), ["临时问答", "查问题", "项目"])
        XCTAssertEqual(loaded.first { $0.name == "查问题" }?.readme, "# 改过的 {{群名}}", "已有的模板不覆盖")
        XCTAssertEqual(loaded.first { $0.name == "项目" }?.folders, ["1-需求", "2-调研", "3-设计", "4-代码", "5-报告"])
        XCTAssertEqual(loaded.first { $0.name == "临时问答" }?.folders, [])
    }

    func testUntouchedBuiltInsUpgradeAndEditedOnesStay() throws {
        // 装的是「旧版」内置模板：内容和当时的标记一致。
        let old = TeamTemplate(name: "临时问答", folders: [], readme: "# 旧 {{群名}}", guide: "旧说明")
        let untouched = dir.appendingPathComponent("临时问答", isDirectory: true)
        try FileManager.default.createDirectory(at: untouched, withIntermediateDirectories: true)
        try old.readme.write(to: untouched.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
        try old.guide.write(to: untouched.appendingPathComponent("说明.md"), atomically: true, encoding: .utf8)
        try "".write(to: untouched.appendingPathComponent("子目录.txt"), atomically: true, encoding: .utf8)
        try TeamTemplates.fingerprint(old).write(to: untouched.appendingPathComponent(".builtin"), atomically: true,
                                                 encoding: .utf8)
        // 旧版装上后被你改过的。
        let edited = dir.appendingPathComponent("查问题", isDirectory: true)
        try FileManager.default.createDirectory(at: edited, withIntermediateDirectories: true)
        try "# 我改的".write(to: edited.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
        try TeamTemplates.fingerprint(TeamTemplate(name: "查问题", folders: [], readme: "# 旧", guide: ""))
            .write(to: edited.appendingPathComponent(".builtin"), atomically: true, encoding: .utf8)
        // 没有标记的（自己建的同名模板）。
        let own = dir.appendingPathComponent("项目", isDirectory: true)
        try FileManager.default.createDirectory(at: own, withIntermediateDirectories: true)
        try "# 我的项目模板".write(to: own.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)

        try TeamTemplates.install(into: dir)
        let loaded = Dictionary(uniqueKeysWithValues: TeamTemplates.load(from: dir).map { ($0.name, $0) })
        let current = try XCTUnwrap(TeamTemplates.builtIn.first { $0.name == "临时问答" })
        XCTAssertEqual(loaded["临时问答"]?.readme, current.readme, "没改过的换成新版")
        XCTAssertEqual(loaded["临时问答"]?.guide, current.guide)
        XCTAssertEqual(loaded["查问题"]?.readme, "# 我改的", "改过的不动")
        XCTAssertEqual(loaded["项目"]?.readme, "# 我的项目模板", "没有标记的不动")
        try TeamTemplates.install(into: dir)
        XCTAssertEqual(TeamTemplates.load(from: dir).first { $0.name == "临时问答" }?.readme, current.readme, "再装一次不变")
    }

    func testEveryBuiltInAsksForTheRequirementWhenItIsUnclear() {
        for template in TeamTemplates.builtIn {
            XCTAssertTrue(template.readme.contains("## 需求确认"), template.name)
            XCTAssertTrue(template.guide.contains("「需求确认」"), template.name)
            XCTAssertTrue(template.guide.contains("一次问完"), template.name)
        }
        XCTAssertTrue(TeamTemplates.builtIn.first { $0.name == "项目" }?.guide.contains("必须先确认需求") == true)
    }

    func testCreateGroupDirectoryFillsTheTemplate() throws {
        let template = TeamTemplate(name: "查问题", folders: ["1-现象", "2-排查"], readme: "# {{群名}}\n开群：{{日期}}\n{{需求}}",
                                    guide: "先列怀疑方向")
        let day = Date(timeIntervalSince1970: 1_793_800_000)
        let first = try TeamTemplates.createGroupDirectory(name: "接口/超时", template: template, requirement: "p99 变高",
                                                            date: day, root: dir)
        XCTAssertEqual(first.lastPathComponent, TeamTemplates.directoryName(name: "接口/超时", date: day))
        XCTAssertTrue(first.lastPathComponent.hasSuffix(" 接口-超时"), "斜杠换掉")
        XCTAssertEqual(try String(contentsOf: first.appendingPathComponent("README.md"), encoding: .utf8),
                       "# 接口/超时\n开群：\(TeamTemplates.dayString(day))\np99 变高")
        XCTAssertEqual(try String(contentsOf: first.appendingPathComponent("流程说明.md"), encoding: .utf8), "先列怀疑方向")
        var isDir: ObjCBool = false
        XCTAssertTrue(FileManager.default.fileExists(atPath: first.appendingPathComponent("2-排查").path, isDirectory: &isDir))
        XCTAssertTrue(isDir.boolValue)
        let second = try TeamTemplates.createGroupDirectory(name: "接口/超时", template: template, requirement: "",
                                                             date: day, root: dir)
        XCTAssertTrue(second.lastPathComponent.hasSuffix("(2)"), "同名同一天不覆盖")
    }

    func testBuiltInAgentsAreTeamMembersAndYourEditsStay() throws {
        let lead = try XCTUnwrap(TeamRoster.parse(TeamTemplates.leadAgent, fallbackName: "x"))
        XCTAssertEqual(lead.name, TeamRoster.leadName)
        XCTAssertEqual(lead.title, "组长")
        let reviewer = try XCTUnwrap(TeamRoster.parse(TeamTemplates.reviewerAgent, fallbackName: "x"))
        XCTAssertEqual(reviewer.name, TeamRoster.reviewerName)
        XCTAssertEqual(reviewer.title, "评审员")
        let agents = dir.appendingPathComponent("agents")
        try TeamTemplates.ensureBuiltInAgents(in: agents)
        XCTAssertEqual(TeamRoster.load(from: agents).map(\.name), [TeamRoster.leadName, TeamRoster.reviewerName])
        try "---\nname: team-lead\ntitle: 组长\nteam: true\n---\n我改过".write(
            to: agents.appendingPathComponent("team-lead.md"), atomically: true, encoding: .utf8)
        try TeamTemplates.ensureBuiltInAgents(in: agents)
        XCTAssertTrue(try String(contentsOf: agents.appendingPathComponent("team-lead.md"), encoding: .utf8).hasSuffix("我改过"),
                      "已有的定义不覆盖")
    }

    func testMarkingDoneUpdatesTheReadmeStatus() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("done-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let readme = dir.appendingPathComponent("README.md")
        try "# x\n模板：查问题　状态：进行中　开群：2026-11-05\n状态：进行中\n".write(to: readme, atomically: true, encoding: .utf8)
        try TeamTemplates.markDone(directory: dir)
        XCTAssertEqual(try String(contentsOf: readme, encoding: .utf8),
                       "# x\n模板：查问题　状态：已结束　开群：2026-11-05\n状态：进行中\n", "只改第一处")
        try "没有状态行".write(to: readme, atomically: true, encoding: .utf8)
        XCTAssertNoThrow(try TeamTemplates.markDone(directory: dir))
        XCTAssertNoThrow(try TeamTemplates.markDone(directory: dir.appendingPathComponent("missing")))
    }
}
