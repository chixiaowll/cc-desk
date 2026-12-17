import XCTest
@testable import CCDeskCore

final class SQLiteStoreTests: XCTestCase {
    func testRunQueryAndRollback() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("store-\(UUID().uuidString).sqlite")
        defer { for s in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: url.path + s) } }
        let store = try SQLiteStore(url: url)
        try store.exec("CREATE TABLE t (id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT, note TEXT, at REAL)")
        try store.run("INSERT INTO t (name, note, at) VALUES (?, ?, ?)", [.text("a"), .optionalText(nil), .real(1.5)])
        XCTAssertEqual(store.lastInsertID, 1)
        XCTAssertEqual(try store.query("SELECT name, note, at FROM t") { [$0.text(0), $0.text(1), String($0.real(2))] },
                       [["a", nil, "1.5"]])
        XCTAssertThrowsError(try store.transaction {
            try store.run("INSERT INTO t (name) VALUES (?)", [.text("b")])
            throw SQLiteStore.Failure(message: "stop")
        })
        XCTAssertEqual(try store.query("SELECT COUNT(*) FROM t") { $0.int(0) }, [1], "出错时整个事务回滚")
        XCTAssertEqual(try store.columns(of: "t"), ["id", "name", "note", "at"])
    }
}
