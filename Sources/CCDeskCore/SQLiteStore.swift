import Foundation
import SQLite3

/// 一个 SQLite 连接（WAL、忙等 5 秒、文件权限 600）和几个小工具。一个连接只在一个线程上用。
final class SQLiteStore {
    enum Bind {
        case text(String)
        case optionalText(String?)
        case real(Double)
        case int(Int64)
    }

    struct Row {
        let stmt: OpaquePointer
        func text(_ i: Int32) -> String? { sqlite3_column_text(stmt, i).map { String(cString: $0) } }
        func int(_ i: Int32) -> Int64 { sqlite3_column_int64(stmt, i) }
        func real(_ i: Int32) -> Double { sqlite3_column_double(stmt, i) }
        func isNull(_ i: Int32) -> Bool { sqlite3_column_type(stmt, i) == SQLITE_NULL }
    }

    struct Failure: Error, Equatable {
        let message: String
    }

    private let db: OpaquePointer
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    init(url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_NOMUTEX
        guard sqlite3_open_v2(url.path, &handle, flags, nil) == SQLITE_OK, let handle else {
            let message = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "cannot open"
            if let handle { sqlite3_close(handle) }
            throw Failure(message: message)
        }
        db = handle
        chmod(url.path, 0o600)
        sqlite3_busy_timeout(db, 5000)
        try exec("PRAGMA journal_mode=WAL")
        // WAL 模式另有两个文件，里面也是数据，同样只给自己读写。
        for suffix in ["-wal", "-shm"] where FileManager.default.fileExists(atPath: url.path + suffix) {
            chmod(url.path + suffix, 0o600)
        }
    }

    deinit { sqlite3_close(db) }

    var lastInsertID: Int64 { sqlite3_last_insert_rowid(db) }

    func exec(_ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw failure() }
    }

    func run(_ sql: String, _ binds: [Bind] = []) throws {
        let stmt = try prepare(sql, binds)
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_DONE else { throw failure() }
    }

    func query<T>(_ sql: String, _ binds: [Bind] = [], map: (Row) -> T) throws -> [T] {
        let stmt = try prepare(sql, binds)
        defer { sqlite3_finalize(stmt) }
        var out: [T] = []
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_ROW { out.append(map(Row(stmt: stmt))); continue }
            if rc == SQLITE_DONE { break }
            throw failure()
        }
        return out
    }

    /// 写事务（IMMEDIATE：一开始就拿写锁）；body 抛错时回滚。
    func transaction<T>(_ body: () throws -> T) throws -> T {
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

    /// 表的列名（按定义顺序）。
    func columns(of table: String) throws -> [String] {
        try query("PRAGMA table_info(\(table))") { $0.text(1) ?? "" }
    }

    private func failure() -> Failure { Failure(message: String(cString: sqlite3_errmsg(db))) }

    private func prepare(_ sql: String, _ binds: [Bind]) throws -> OpaquePointer {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { throw failure() }
        for (i, bind) in binds.enumerated() {
            let index = Int32(i + 1)
            switch bind {
            case .text(let v): sqlite3_bind_text(stmt, index, v, -1, Self.transient)
            case .optionalText(let v):
                if let v { sqlite3_bind_text(stmt, index, v, -1, Self.transient) } else { sqlite3_bind_null(stmt, index) }
            case .real(let v): sqlite3_bind_double(stmt, index, v)
            case .int(let v): sqlite3_bind_int64(stmt, index, v)
            }
        }
        return stmt
    }
}
