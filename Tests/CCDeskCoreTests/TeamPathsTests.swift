import XCTest
@testable import CCDeskCore

final class TeamPathsTests: XCTestCase {
    func testTeamDirectoriesAreRecognised() {
        let groups = TeamPaths.groupsRoot.path
        XCTAssertTrue(TeamPaths.isTeamDirectory(groups + "/2026-11-05 点击率下降"))
        XCTAssertTrue(TeamPaths.isTeamDirectory(TeamPaths.home.path + "/data-analyst"))
        XCTAssertTrue(TeamPaths.isTeamDirectory(groups))
        XCTAssertFalse(TeamPaths.isTeamDirectory(groups + "x/a"), "前缀相同的别的目录不算")
        XCTAssertFalse(TeamPaths.isTeamDirectory(TeamPaths.base.path + "/Slack 值守"), "定时任务的目录不算")
        XCTAssertEqual(TeamPaths.notes(for: "data-analyst").path, TeamPaths.home.path + "/data-analyst/经验.md")
    }

    func testTeamRunsStayOutOfTheSidebarAndHistory() {
        let cwd = TeamPaths.groupsRoot.path + "/2026-11-05 点击率下降"
        let registry = [
            RegistryEntry(pid: 42, sessionID: "s", cwd: cwd, name: nil, nameIsDerived: true, status: .working,
                          statusUpdatedAt: Date(), entrypoint: "sdk-cli", rawStatus: "busy", backgroundWork: false),
            RegistryEntry(pid: 43, sessionID: "t", cwd: "/p", name: nil, nameIsDerived: true, status: .idle,
                          statusUpdatedAt: Date(), entrypoint: "cli", rawStatus: "idle", backgroundWork: false),
            RegistryEntry(pid: 44, sessionID: "u", cwd: cwd, name: nil, nameIsDerived: true, status: .idle,
                          statusUpdatedAt: Date().addingTimeInterval(-60), entrypoint: "cli", rawStatus: "idle",
                          backgroundWork: false),
        ]
        let processes = ProcessTable(byPID: [42: ProcInfo(pid: 42, ppid: 1, tty: nil, command: "/opt/homebrew/bin/claude"),
                                             43: ProcInfo(pid: 43, ppid: 1, tty: nil, command: "/opt/homebrew/bin/claude"),
                                             44: ProcInfo(pid: 44, ppid: 1, tty: nil, command: "/opt/homebrew/bin/claude")])
        let built = SessionBuilder.build(registry: registry, processes: processes, embedded: [], missing: [],
                                         internalDirectory: "/nonexistent")
        XCTAssertEqual(built.map(\.sessionID), ["t", "u"], "成员后台跑的不进侧栏，你自己在群目录开的会话照常显示")
        XCTAssertFalse(SessionBuilder.isInternal(cwd: cwd, internalDirectory: "/nonexistent"))
    }
}
