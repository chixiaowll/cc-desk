import Foundation
import CCDeskCore

/// 打开收件箱数据库（设计 §39；`~/.cc-desk/inbox.sqlite`）。第一次打开时把旧版的 `inbox.jsonl` 导进来。
/// 命令行每次调用开一个连接；App 用一个常驻连接（只在主线程用）。`CC_DESK_INBOX_DB` 可以换一个库（试界面、测试用）。
enum InboxStore {
    static func open() throws -> InboxDatabase {
        if let path = ProcessInfo.processInfo.environment["CC_DESK_INBOX_DB"], !path.isEmpty {
            return try InboxDatabase(url: URL(fileURLWithPath: (path as NSString).expandingTildeInPath))
        }
        let db = try InboxDatabase()
        db.importLegacy()
        return db
    }
}
