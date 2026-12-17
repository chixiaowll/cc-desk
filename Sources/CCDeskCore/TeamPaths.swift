import Foundation

/// 专家团队的目录（设计 docs/specs/2026-11-05-agent-team-design.md §3、§6）：项目群目录的根（每个群一个子目录）、
/// 团队目录（`模板/<模板名>/`、`<专家>/经验.md`）。在这两个目录下运行的 Claude 进程是团队成员，不进侧栏，会话记录不进历史。
public enum TeamPaths {
    public static let base = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Documents/CC Desk", isDirectory: true)
    public static let groupsRoot = base.appendingPathComponent("项目群", isDirectory: true)
    public static let home = base.appendingPathComponent("团队", isDirectory: true)
    public static let templates = home.appendingPathComponent("模板", isDirectory: true)

    /// cwd 在项目群根或团队目录下。
    public static func isTeamDirectory(_ cwd: String, roots: [URL] = [groupsRoot, home]) -> Bool {
        roots.contains { root in
            let path = root.standardizedFileURL.path
            return cwd == path || cwd.hasPrefix(path + "/")
        }
    }

    /// 一位专家的经验笔记。
    public static func notes(for member: String) -> URL {
        home.appendingPathComponent(member, isDirectory: true).appendingPathComponent("经验.md")
    }
}
