import XCTest
@testable import CCDeskCore

final class TeamAccessTests: XCTestCase {
    private let expertEnv = ["CC_DESK_MEMBER": "data-analyst", "CC_DESK_GROUP": "g1"]
    private let group = TeamGroup(id: "g1", name: "x", template: "查问题", directory: "/d", owner: "ops-expert")

    func testExpertsSpeakOnlyAsThemselvesInTheirOwnGroup() throws {
        let expert = TeamAccess.caller(environment: expertEnv)
        XCTAssertEqual(expert, TeamAccess.Caller(member: "data-analyst", isExpert: true, group: "g1"))
        XCTAssertEqual(try TeamAccess.group(for: expert, requested: nil), "g1")
        XCTAssertEqual(try TeamAccess.group(for: expert, requested: "g1"), "g1")
        XCTAssertThrowsError(try TeamAccess.group(for: expert, requested: "g2")) {
            XCTAssertEqual($0 as? TeamAccess.Denial, .otherGroup)
        }
        XCTAssertThrowsError(try TeamAccess.checkCreate(expert)) { XCTAssertEqual($0 as? TeamAccess.Denial, .cannotCreate) }
        XCTAssertThrowsError(try TeamAccess.checkMember(expert, members: ["ops-expert", "you"])) {
            XCTAssertEqual($0 as? TeamAccess.Denial, .notAMember)
        }
        XCTAssertThrowsError(try TeamAccess.checkLead(expert, group: group)) {
            XCTAssertEqual($0 as? TeamAccess.Denial, .notTheOwner)
        }
        let owner = TeamAccess.caller(environment: ["CC_DESK_MEMBER": "ops-expert", "CC_DESK_GROUP": "g1"])
        XCTAssertNoThrow(try TeamAccess.checkLead(owner, group: group))
    }

    func testTheGroupOwnerIsUnrestricted() throws {
        let you = TeamAccess.caller(environment: [:])
        XCTAssertEqual(you, TeamAccess.Caller(member: TeamAuthor.you, isExpert: false, group: nil))
        XCTAssertNoThrow(try TeamAccess.checkCreate(you))
        XCTAssertNoThrow(try TeamAccess.checkLead(you, group: group))
        XCTAssertNoThrow(try TeamAccess.checkMember(you, members: []))
        XCTAssertEqual(try TeamAccess.group(for: you, requested: "g2"), "g2")
        XCTAssertThrowsError(try TeamAccess.group(for: you, requested: nil)) { XCTAssertEqual($0 as? TeamAccess.Denial, .noGroup) }
        XCTAssertNoThrow(try TeamAccess.checkTextFile("~/notes.md", caller: you, groupDirectory: "/g", currentDirectory: "/g"))
    }

    func testExpertsReadTextFilesOnlyFromTheGroupFolder() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("access-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let dir = root.appendingPathComponent("group", isDirectory: true)
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("2-排查"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: dir.appendingPathComponent("escape"), withDestinationURL: root)
        let expert = TeamAccess.caller(environment: expertEnv)
        func check(_ path: String) throws {
            try TeamAccess.checkTextFile(path, caller: expert, groupDirectory: dir.path, currentDirectory: dir.path)
        }
        XCTAssertNoThrow(try check("-"))
        XCTAssertNoThrow(try check("reply.md"))
        XCTAssertNoThrow(try check("2-排查/结论.md"))
        XCTAssertNoThrow(try check(dir.path + "/a.md"))
        try "x".write(to: root.appendingPathComponent("secret.md"), atomically: true, encoding: .utf8)
        for path in ["~/.ssh/id_rsa", "../other/a.md", "/etc/hosts", "escape/secret.md", "escape/missing.md",
                     dir.path + "-x/a.md"] {
            XCTAssertThrowsError(try check(path), path) { XCTAssertEqual($0 as? TeamAccess.Denial, .fileOutsideGroup) }
        }
    }
}
