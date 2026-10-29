import Foundation
import SQLite3

/// macOS 通知中心里的一条通知（设计 §38：定时任务的通知触发）。
public struct SystemNotification: Equatable, Sendable {
    /// 通知记录里的编号。
    public var id: Int64
    /// 送来的时间（从 2001 年起的秒数，通知记录里的原值），用来判断哪些是新的（编号在通知被清掉后可能复用）。
    public var delivered: TimeInterval
    /// 发通知的 App（bundle id）。
    public var app: String
    public var title: String
    public var subtitle: String
    public var body: String
    public var date: Date

    public init(id: Int64, delivered: TimeInterval = 0, app: String, title: String, subtitle: String = "", body: String = "",
                date: Date) {
        self.id = id
        self.delivered = delivered
        self.app = app
        self.title = title
        self.subtitle = subtitle
        self.body = body
        self.date = date
    }
}

/// 只读 macOS 的通知记录（系统自己的 SQLite 库），不用大模型就能知道哪个 App 来了新通知；按送来的时间判断新旧。
/// 位置：macOS 15 起在 `~/Library/Group Containers/group.com.apple.usernoted/db2/db`，之前在
/// `$DARWIN_USER_DIR/com.apple.notificationcenter/db2/db`。每条的内容是一个属性列表：`req` 里的 `titl` / `subt` / `body`，
/// `date` 是从 2001 年起的秒数。这是系统内部格式，读不到时调用方提示用户（可能要给完全磁盘访问权限）。
public enum SystemNotifications {
    public enum ReadError: Error, Equatable {
        case notFound
        case open(String)
    }

    /// 可能的位置（新系统的在前）。
    public static func databaseURLs(home: String = NSHomeDirectory(), userDir: String? = darwinUserDir()) -> [URL] {
        var urls = [URL(fileURLWithPath: home).appendingPathComponent("Library/Group Containers/group.com.apple.usernoted/db2/db")]
        if let userDir { urls.append(URL(fileURLWithPath: userDir).appendingPathComponent("com.apple.notificationcenter/db2/db")) }
        return urls
    }

    /// 存在的那个；都不存在时 nil。
    public static func locate() -> URL? {
        databaseURLs().first { FileManager.default.fileExists(atPath: $0.path) }
    }

    public static func darwinUserDir() -> String? {
        let size = confstr(_CS_DARWIN_USER_DIR, nil, 0)
        guard size > 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: size)
        guard confstr(_CS_DARWIN_USER_DIR, &buffer, size) > 0 else { return nil }
        return String(cString: buffer)
    }

    /// 送来的时间晚于 after 的通知（只要 apps 里的 App），从早到晚，最多 limit 条。
    public static func read(_ url: URL, apps: Set<String>, after: TimeInterval, limit: Int = 50) throws -> [SystemNotification] {
        guard !apps.isEmpty else { return [] }
        let marks = Array(repeating: "?", count: apps.count).joined(separator: ",")
        let sql = """
            SELECT r.rec_id, a.identifier, r.data, r.delivered_date FROM record r JOIN app a ON a.app_id = r.app_id
            WHERE r.delivered_date > ? AND a.identifier IN (\(marks)) ORDER BY r.delivered_date LIMIT ?
            """
        return try query(url, sql, binds: [.real(after)] + apps.sorted().map { .text($0) } + [.int(Int64(limit))]) { row in
            let id = sqlite3_column_int64(row, 0)
            let app = text(row, 1) ?? ""
            let delivered = sqlite3_column_double(row, 3)
            let fields = blob(row, 2).flatMap(parse)
            return SystemNotification(id: id, delivered: delivered, app: app, title: fields?.title ?? "",
                                      subtitle: fields?.subtitle ?? "", body: fields?.body ?? "",
                                      date: fields?.date ?? Date(timeIntervalSinceReferenceDate: delivered))
        }
    }

    /// 最新一条送来的时间（没有通知时 0）。
    public static func latest(_ url: URL) throws -> TimeInterval {
        try query(url, "SELECT COALESCE(MAX(delivered_date), 0) FROM record", binds: []) { sqlite3_column_double($0, 0) }.first ?? 0
    }

    /// 收到过通知的 App 和条数（多的在前），给设置里选。
    public static func apps(_ url: URL) throws -> [(identifier: String, count: Int)] {
        try query(url, """
            SELECT a.identifier, COUNT(r.rec_id) FROM app a JOIN record r ON r.app_id = a.app_id
            GROUP BY a.identifier ORDER BY 2 DESC
            """, binds: []) { (text($0, 0) ?? "", Int(sqlite3_column_int64($0, 1))) }
            .filter { !$0.identifier.isEmpty }
    }

    /// 一条通知的属性列表 → 标题、副标题、正文、时间。
    static func parse(_ data: Data) -> (title: String, subtitle: String, body: String, date: Date?)? {
        guard let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else { return nil }
        let request = plist["req"] as? [String: Any] ?? [:]
        let date = (plist["date"] as? Double).map { Date(timeIntervalSinceReferenceDate: $0) }
        return ((request["titl"] as? String) ?? "", (request["subt"] as? String) ?? "", (request["body"] as? String) ?? "", date)
    }

    // MARK: SQLite（只读）

    private enum Bind {
        case int(Int64)
        case real(Double)
        case text(String)
    }

    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    private static func query<T>(_ url: URL, _ sql: String, binds: [Bind], map: (OpaquePointer) -> T) throws -> [T] {
        guard FileManager.default.fileExists(atPath: url.path) else { throw ReadError.notFound }
        var db: OpaquePointer?
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK, let db else {
            let message = db.map { String(cString: sqlite3_errmsg($0)) } ?? "cannot open"
            if let db { sqlite3_close(db) }
            throw ReadError.open(message)
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 1000)
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw ReadError.open(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }
        for (i, bind) in binds.enumerated() {
            switch bind {
            case .int(let v): sqlite3_bind_int64(stmt, Int32(i + 1), v)
            case .real(let v): sqlite3_bind_double(stmt, Int32(i + 1), v)
            case .text(let v): sqlite3_bind_text(stmt, Int32(i + 1), v, -1, transient)
            }
        }
        var out: [T] = []
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_ROW { out.append(map(stmt)); continue }
            if rc == SQLITE_DONE { break }
            throw ReadError.open(String(cString: sqlite3_errmsg(db)))
        }
        return out
    }

    private static func text(_ stmt: OpaquePointer, _ i: Int32) -> String? {
        sqlite3_column_text(stmt, i).map { String(cString: $0) }
    }

    private static func blob(_ stmt: OpaquePointer, _ i: Int32) -> Data? {
        guard let bytes = sqlite3_column_blob(stmt, i) else { return nil }
        return Data(bytes: bytes, count: Int(sqlite3_column_bytes(stmt, i)))
    }
}
