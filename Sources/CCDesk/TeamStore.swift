import Foundation
import CCDeskCore

/// 打开团队数据库（`~/.cc-desk/team.sqlite`）。`CC_DESK_TEAM_DB` 可以换一个库（试界面、测试用）。
enum TeamStore {
    static func open() throws -> TeamDatabase {
        if let path = ProcessInfo.processInfo.environment["CC_DESK_TEAM_DB"], !path.isEmpty {
            return try TeamDatabase(url: URL(fileURLWithPath: (path as NSString).expandingTildeInPath))
        }
        return try TeamDatabase()
    }
}
