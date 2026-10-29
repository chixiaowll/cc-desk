import XCTest
import SQLite3
@testable import CCDeskCore

final class SystemNotificationsTests: XCTestCase {
    private var url: URL!

    override func setUp() {
        url = FileManager.default.temporaryDirectory.appendingPathComponent("notifications-\(UUID().uuidString).db")
    }

    override func tearDown() {
        for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: url.path + suffix) }
    }

    /// 和系统通知记录同样结构的库（只建用得到的列）。
    private func makeDatabase(_ rows: [(app: String, delivered: Double, title: String, subtitle: String, body: String)]) throws {
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        XCTAssertEqual(sqlite3_exec(db, """
            CREATE TABLE app (app_id INTEGER PRIMARY KEY, identifier VARCHAR, badge INTEGER NULL);
            CREATE TABLE record (rec_id INTEGER PRIMARY KEY, app_id INTEGER, uuid BLOB, data BLOB, request_date REAL,
              request_last_date REAL, delivered_date REAL, presented Bool, style INTEGER, snooze_fire_date REAL);
            """, nil, nil, nil), SQLITE_OK)
        var apps: [String: Int64] = [:]
        for row in rows {
            if apps[row.app] == nil {
                apps[row.app] = Int64(apps.count + 1)
                sqlite3_exec(db, "INSERT INTO app (app_id, identifier) VALUES (\(apps[row.app]!), '\(row.app)')", nil, nil, nil)
            }
            let plist: [String: Any] = ["app": row.app, "date": row.delivered,
                                        "req": ["titl": row.title, "subt": row.subtitle, "body": row.body]]
            let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .binary, options: 0)
            var stmt: OpaquePointer?
            sqlite3_prepare_v2(db, "INSERT INTO record (app_id, data, delivered_date) VALUES (?, ?, ?)", -1, &stmt, nil)
            sqlite3_bind_int64(stmt, 1, apps[row.app]!)
            _ = data.withUnsafeBytes { sqlite3_bind_blob(stmt, 2, $0.baseAddress, Int32(data.count), nil) }
            sqlite3_bind_double(stmt, 3, row.delivered)
            XCTAssertEqual(sqlite3_step(stmt), SQLITE_DONE)
            sqlite3_finalize(stmt)
        }
    }

    func testReadsNewNotificationsOfTheChosenAppsInOrder() throws {
        try makeDatabase([("com.slack", 100, "张三", "#backend", "接口超时了"),
                          ("com.mail", 150, "HR", "", "复盘时间"),
                          ("com.slack", 200, "李四", "私信", "周五能上线吗"),
                          ("com.slack", 300, "王五", "", "")])
        let new = try SystemNotifications.read(url, apps: ["com.slack"], after: 100)
        XCTAssertEqual(new.map(\.title), ["李四", "王五"], "只要选中的 App、晚于上次看到的")
        XCTAssertEqual(new.first?.subtitle, "私信")
        XCTAssertEqual(new.first?.body, "周五能上线吗")
        XCTAssertEqual(new.first?.delivered, 200)
        XCTAssertEqual(new.first?.date, Date(timeIntervalSinceReferenceDate: 200))
        XCTAssertEqual(try SystemNotifications.read(url, apps: ["com.slack", "com.mail"], after: 0).count, 4)
        XCTAssertEqual(try SystemNotifications.read(url, apps: [], after: 0), [])
        XCTAssertEqual(try SystemNotifications.latest(url), 300)
        XCTAssertEqual(try SystemNotifications.apps(url).map(\.identifier), ["com.slack", "com.mail"], "多的在前")
    }

    func testMissingDatabaseIsReported() {
        XCTAssertThrowsError(try SystemNotifications.latest(url)) { XCTAssertEqual($0 as? SystemNotifications.ReadError, .notFound) }
    }

    func testBothSystemLocationsAreTried() {
        let urls = SystemNotifications.databaseURLs(home: "/h", userDir: "/var/folders/x/0/")
        XCTAssertEqual(urls.map(\.path), ["/h/Library/Group Containers/group.com.apple.usernoted/db2/db",
                                          "/var/folders/x/0/com.apple.notificationcenter/db2/db"])
    }
}
