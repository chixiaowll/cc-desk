import Foundation
import SQLite3

/// 收件箱的数据库（设计 §39）：`~/.cc-desk/inbox.sqlite`（WAL），长期保存，可以按关键词、来源、状态、时间查历史。
/// 多个进程（各个 agent 的 `ccdesk inbox`、App）同时读写由 SQLite 的锁处理；写入在同一个事务里先读旧的再合并
/// （`Inbox.merged`），不会互相覆盖。每次写入 / 删除给这一条一个递增的 `seq`，App 只读 seq 更大的，轮询很便宜。
/// 删除只是隐藏（`deleted`），历史仍在。一个连接只在一个线程上用。
public final class InboxDatabase {
    public static let defaultURL = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".cc-desk/inbox.sqlite")

    public enum DatabaseError: Error, Equatable {
        case open(String)
        case sql(String)
    }

    private let db: OpaquePointer
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    public init(url: URL = InboxDatabase.defaultURL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_NOMUTEX
        guard sqlite3_open_v2(url.path, &handle, flags, nil) == SQLITE_OK, let handle else {
            let message = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "cannot open"
            if let handle { sqlite3_close(handle) }
            throw DatabaseError.open(message)
        }
        db = handle
        chmod(url.path, 0o600)
        sqlite3_busy_timeout(db, 5000)
        try exec("PRAGMA journal_mode=WAL")
        try exec("""
            CREATE TABLE IF NOT EXISTS items (
              id TEXT PRIMARY KEY, source TEXT NOT NULL, status TEXT NOT NULL, title TEXT NOT NULL, body TEXT NOT NULL,
              reply TEXT, link TEXT, terminal_id TEXT, created_at REAL NOT NULL, updated_at REAL NOT NULL,
              deleted INTEGER NOT NULL DEFAULT 0, seq INTEGER NOT NULL);
            CREATE INDEX IF NOT EXISTS items_seq ON items(seq);
            CREATE INDEX IF NOT EXISTS items_updated ON items(updated_at);
            CREATE TABLE IF NOT EXISTS notices (
              id INTEGER PRIMARY KEY AUTOINCREMENT, title TEXT NOT NULL, body TEXT NOT NULL, link TEXT, terminal_id TEXT,
              at REAL NOT NULL);
            """)
    }

    deinit { sqlite3_close(db) }

    // MARK: 写

    /// 写入一条（同 id 已有时合并：没给的字段沿用旧值，保留创建时间），返回存下的那一条。
    @discardableResult
    public func save(_ item: InboxItem) throws -> InboxItem {
        try transaction {
            let merged = Inbox.merged(item, over: try self.item(item.id, includingDeleted: false))
            try run("""
                INSERT OR REPLACE INTO items (id, source, status, title, body, reply, link, terminal_id, created_at, updated_at,
                                              deleted, seq)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 0, (SELECT COALESCE(MAX(seq), 0) + 1 FROM items))
                """, [.text(merged.id), .text(merged.source), .text(merged.status.rawValue), .text(merged.title),
                      .text(merged.body), .optionalText(merged.reply), .optionalText(merged.link),
                      .optionalText(merged.terminalID), .real(merged.createdAt.timeIntervalSince1970),
                      .real(merged.updatedAt.timeIntervalSince1970)])
            return merged
        }
    }

    /// 从列表里去掉（历史里仍保留这一行，只是不再显示）。
    public func delete(_ id: String) throws {
        try transaction {
            try run("UPDATE items SET deleted = 1, seq = (SELECT COALESCE(MAX(seq), 0) + 1 FROM items) WHERE id = ?", [.text(id)])
        }
    }

    public func addNotice(_ notice: Inbox.Notice) throws {
        try run("INSERT INTO notices (title, body, link, terminal_id, at) VALUES (?, ?, ?, ?, ?)",
                [.text(notice.title), .text(notice.body), .optionalText(notice.link), .optionalText(notice.terminalID),
                 .real(notice.at.timeIntervalSince1970)])
    }

    // MARK: 读

    public func item(_ id: String) -> InboxItem? {
        try? item(id, includingDeleted: false)
    }

    private func item(_ id: String, includingDeleted: Bool) throws -> InboxItem? {
        try query("SELECT \(Self.columns) FROM items WHERE id = ?" + (includingDeleted ? "" : " AND deleted = 0"),
                  [.text(id)], map: Self.item).first
    }

    /// 按条件列出（最近更新的在前）。
    public func list(status: InboxItem.Status? = nil, source: String? = nil, since: Date? = nil, limit: Int = 5000) -> [InboxItem] {
        var sql = "SELECT \(Self.columns) FROM items WHERE deleted = 0"
        var binds: [Bind] = []
        if let status { sql += " AND status = ?"; binds.append(.text(status.rawValue)) }
        if let source { sql += " AND source = ?"; binds.append(.text(source)) }
        if let since { sql += " AND updated_at >= ?"; binds.append(.real(since.timeIntervalSince1970)) }
        sql += " ORDER BY updated_at DESC, id LIMIT ?"
        binds.append(.int(Int64(limit)))
        return (try? query(sql, binds, map: Self.item)) ?? []
    }

    /// 按关键词查全部历史（标题、正文、回复、来源里包含它；空格分开的几个词都要包含）。
    public func search(_ text: String, limit: Int = 200) -> [InboxItem] {
        let words = text.split(whereSeparator: \.isWhitespace).map(String.init).prefix(5)
        guard !words.isEmpty else { return [] }
        var sql = "SELECT \(Self.columns) FROM items WHERE deleted = 0"
        var binds: [Bind] = []
        for word in words {
            sql += " AND (title LIKE ? ESCAPE '\\' OR body LIKE ? ESCAPE '\\' OR reply LIKE ? ESCAPE '\\' OR source LIKE ? ESCAPE '\\')"
            let pattern = "%" + word.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "%", with: "\\%")
                .replacingOccurrences(of: "_", with: "\\_") + "%"
            binds += Array(repeating: .text(pattern), count: 4)
        }
        sql += " ORDER BY updated_at DESC LIMIT ?"
        binds.append(.int(Int64(limit)))
        return (try? query(sql, binds, map: Self.item)) ?? []
    }

    /// seq 之后有变化的条目（含被删掉的），以及新的 seq。
    public func changes(after seq: Int64) -> (items: [(item: InboxItem, deleted: Bool)], seq: Int64) {
        let rows = (try? query("SELECT \(Self.columns), deleted, seq FROM items WHERE seq > ? ORDER BY seq", [.int(seq)]) { row in
            (item: Self.item(row), deleted: row.int(10) != 0, seq: row.int(11))
        }) ?? []
        return (rows.map { ($0.item, $0.deleted) }, rows.last?.seq ?? seq)
    }

    public var latestSeq: Int64 {
        (try? query("SELECT COALESCE(MAX(seq), 0) FROM items", []) { $0.int(0) }.first) ?? 0
    }

    public func notices(after id: Int64) -> [(id: Int64, notice: Inbox.Notice)] {
        (try? query("SELECT id, title, body, link, terminal_id, at FROM notices WHERE id > ? ORDER BY id", [.int(id)]) { row in
            (row.int(0), Inbox.Notice(title: row.text(1) ?? "", body: row.text(2) ?? "", link: row.text(3),
                                      terminalID: row.text(4), at: Date(timeIntervalSince1970: row.real(5))))
        }) ?? []
    }

    public var latestNoticeID: Int64 {
        (try? query("SELECT COALESCE(MAX(id), 0) FROM notices", []) { $0.int(0) }.first) ?? 0
    }

    // MARK: 旧版日志

    /// 把旧版的 `inbox.jsonl` 导进来（没有就什么都不做），导完改名成 `inbox.jsonl.imported`。
    public func importLegacy(log: URL = Inbox.defaultLog) {
        guard let data = try? Data(contentsOf: log) else { return }
        var items: [String: InboxItem] = [:]
        Inbox.apply(Inbox.records(in: data), to: &items)
        for item in items.values.sorted(by: { $0.updatedAt < $1.updatedAt }) { _ = try? save(item) }
        _ = rename(log.path, log.path + ".imported")
    }

    // MARK: SQL

    private static let columns = "id, source, status, title, body, reply, link, terminal_id, created_at, updated_at"

    private static func item(_ row: Row) -> InboxItem {
        InboxItem(id: row.text(0) ?? "", source: row.text(1) ?? "",
                  status: InboxItem.Status(rawValue: row.text(2) ?? "") ?? .needsYou, title: row.text(3) ?? "",
                  body: row.text(4) ?? "", reply: row.text(5), link: row.text(6), terminalID: row.text(7),
                  createdAt: Date(timeIntervalSince1970: row.real(8)), updatedAt: Date(timeIntervalSince1970: row.real(9)))
    }

    enum Bind {
        case text(String)
        case optionalText(String?)
        case real(Double)
        case int(Int64)
    }

    struct Row {
        let stmt: OpaquePointer
        func text(_ i: Int32) -> String? {
            guard let c = sqlite3_column_text(stmt, i) else { return nil }
            return String(cString: c)
        }
        func int(_ i: Int32) -> Int64 { sqlite3_column_int64(stmt, i) }
        func real(_ i: Int32) -> Double { sqlite3_column_double(stmt, i) }
    }

    private func error() -> DatabaseError { .sql(String(cString: sqlite3_errmsg(db))) }

    private func exec(_ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw error() }
    }

    /// 写事务（IMMEDIATE：一开始就拿写锁，读旧值和写新值之间不会被别的进程插进来）。
    private func transaction<T>(_ body: () throws -> T) throws -> T {
        try exec("BEGIN IMMEDIATE")
        do {
            let value = try body()
            try exec("COMMIT")
            return value
        } catch {
            try? exec("ROLLBACK")
            throw error
        }
    }

    private func prepare(_ sql: String, _ binds: [Bind]) throws -> OpaquePointer {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { throw error() }
        for (i, b) in binds.enumerated() {
            let index = Int32(i + 1)
            switch b {
            case .text(let v): sqlite3_bind_text(stmt, index, v, -1, Self.transient)
            case .optionalText(let v):
                if let v { sqlite3_bind_text(stmt, index, v, -1, Self.transient) } else { sqlite3_bind_null(stmt, index) }
            case .real(let v): sqlite3_bind_double(stmt, index, v)
            case .int(let v): sqlite3_bind_int64(stmt, index, v)
            }
        }
        return stmt
    }

    private func run(_ sql: String, _ binds: [Bind]) throws {
        let stmt = try prepare(sql, binds)
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_DONE else { throw error() }
    }

    private func query<T>(_ sql: String, _ binds: [Bind], map: (Row) -> T) throws -> [T] {
        let stmt = try prepare(sql, binds)
        defer { sqlite3_finalize(stmt) }
        var out: [T] = []
        while sqlite3_step(stmt) == SQLITE_ROW { out.append(map(Row(stmt: stmt))) }
        return out
    }
}
