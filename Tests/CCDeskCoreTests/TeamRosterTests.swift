import XCTest
@testable import CCDeskCore

final class TeamRosterTests: XCTestCase {
    func testOnlyTeamAgentsAreListedWithTheirFields() throws {
        let text = """
            ---
            name: data-analyst
            description: 数据分析：查数、对口径：先确认口径再写 SQL
            title: "数据专家"
            team: true
            model: sonnet
            allow:
              - Bash(git log:*)
              - "Read(~/work/**)"
            ---
            你是数据专家。
            """
        let expert = try XCTUnwrap(TeamRoster.parse(text, fallbackName: "file-name"))
        XCTAssertEqual(expert, TeamExpert(name: "data-analyst", title: "数据专家",
                                          description: "数据分析：查数、对口径：先确认口径再写 SQL", model: "sonnet",
                                          allow: ["Bash(git log:*)", "Read(~/work/**)"]))
        XCTAssertNil(TeamRoster.parse("---\nname: reviewer\n---\n", fallbackName: "x"), "没写 team: true 的不进名册")
        XCTAssertNil(TeamRoster.parse("没有头部", fallbackName: "x"))
        XCTAssertEqual(TeamRoster.parse("---\nteam: true\n---\n", fallbackName: "helper")?.title, "helper",
                       "没写名字和标题就用文件名")
        XCTAssertNil(TeamRoster.parse("---\nname: you\nteam: true\n---\n", fallbackName: "x"), "you 是群主")
        XCTAssertNil(TeamRoster.parse("---\nteam: true\n---\n", fallbackName: "system"), "system 是系统")
    }

    func testLoadPutsTheLeadFirst() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("agents-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try "---\nname: b\ntitle: 乙\nteam: true\n---\n".write(to: dir.appendingPathComponent("b.md"), atomically: true, encoding: .utf8)
        try "---\nname: team-lead\ntitle: 组长\nteam: true\n---\n".write(to: dir.appendingPathComponent("team-lead.md"),
                                                                    atomically: true, encoding: .utf8)
        try "---\nname: c\n---\n".write(to: dir.appendingPathComponent("c.md"), atomically: true, encoding: .utf8)
        XCTAssertEqual(TeamRoster.load(from: dir).map(\.name), ["team-lead", "b"])
    }
}
