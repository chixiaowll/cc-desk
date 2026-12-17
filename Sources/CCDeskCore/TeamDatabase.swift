import Foundation

/// 专家团队的数据库（设计 §9）：`~/.cc-desk/team.sqlite`（WAL）。群、成员（会话 id、读到哪）、群消息、运行记录。
/// App 和各位成员的 `ccdesk group` 命令同时读写，靠 SQLite 的锁。一个连接只在一个线程上用。
/// meta 表记 App 自己的进度（处理到哪条消息），重启后接着处理，不重复叫人也不漏。
public final class TeamDatabase {
    public static let defaultURL = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".cc-desk/team.sqlite")

    private let store: SQLiteStore

    public init(url: URL = TeamDatabase.defaultURL) throws {
        store = try SQLiteStore(url: url)
        try store.exec("""
            CREATE TABLE IF NOT EXISTS groups (
              id TEXT PRIMARY KEY, name TEXT NOT NULL, template TEXT NOT NULL, directory TEXT NOT NULL,
              owner TEXT NOT NULL, status TEXT NOT NULL, created_at REAL NOT NULL, updated_at REAL NOT NULL, summary TEXT);
            CREATE TABLE IF NOT EXISTS members (
              group_id TEXT NOT NULL, name TEXT NOT NULL, session_id TEXT, last_read INTEGER NOT NULL DEFAULT 0,
              joined_at REAL NOT NULL, PRIMARY KEY (group_id, name));
            CREATE TABLE IF NOT EXISTS messages (
              id INTEGER PRIMARY KEY AUTOINCREMENT, group_id TEXT NOT NULL, author TEXT NOT NULL, text TEXT NOT NULL,
              mentions TEXT NOT NULL, files TEXT NOT NULL, at REAL NOT NULL);
            CREATE INDEX IF NOT EXISTS messages_group ON messages(group_id, id);
            CREATE TABLE IF NOT EXISTS runs (
              id INTEGER PRIMARY KEY AUTOINCREMENT, group_id TEXT NOT NULL, member TEXT NOT NULL,
              started_at REAL NOT NULL, ended_at REAL, status TEXT NOT NULL, detail TEXT, pid INTEGER);
            CREATE INDEX IF NOT EXISTS runs_group ON runs(group_id, started_at);
            CREATE TABLE IF NOT EXISTS meta (key TEXT PRIMARY KEY, value TEXT NOT NULL);
            """)
        if try !store.columns(of: "runs").contains("pid") { try store.exec("ALTER TABLE runs ADD COLUMN pid INTEGER") }
    }

    // MARK: 群

    public func createGroup(_ group: TeamGroup) throws {
        try store.run("""
            INSERT INTO groups (id, name, template, directory, owner, status, created_at, updated_at, summary)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
            """, [.text(group.id), .text(group.name), .text(group.template), .text(group.directory), .text(group.owner),
                  .text(group.status.rawValue), .real(group.createdAt.timeIntervalSince1970),
                  .real(group.updatedAt.timeIntervalSince1970), .optionalText(group.summary)])
    }

    /// 全部群，最近有动静的在前。
    public func groups() -> [TeamGroup] {
        (try? store.query("SELECT \(Self.groupColumns) FROM groups ORDER BY updated_at DESC, id", map: Self.group)) ?? []
    }

    public func group(_ id: String) -> TeamGroup? {
        (try? store.query("SELECT \(Self.groupColumns) FROM groups WHERE id = ?", [.text(id)], map: Self.group))?.first
    }

    public func setStatus(_ id: String, _ status: TeamGroup.Status, summary: String? = nil, at: Date = Date()) throws {
        try store.run("UPDATE groups SET status = ?, summary = COALESCE(?, summary), updated_at = ? WHERE id = ?",
                      [.text(status.rawValue), .optionalText(summary), .real(at.timeIntervalSince1970), .text(id)])
    }

    // MARK: 成员

    /// 拉人进群（已经在群里就什么都不做）。
    public func addMember(_ name: String, to group: String, at: Date = Date()) throws {
        try store.run("INSERT OR IGNORE INTO members (group_id, name, joined_at) VALUES (?, ?, ?)",
                      [.text(group), .text(name), .real(at.timeIntervalSince1970)])
    }

    /// 群成员，按进群先后。
    public func members(of group: String) -> [TeamMember] {
        (try? store.query("""
            SELECT group_id, name, session_id, last_read, joined_at FROM members WHERE group_id = ? ORDER BY joined_at, name
            """, [.text(group)]) { row in
            TeamMember(groupID: row.text(0) ?? "", name: row.text(1) ?? "", sessionID: row.text(2), lastRead: row.int(3),
                       joinedAt: Date(timeIntervalSince1970: row.real(4)))
        }) ?? []
    }

    public func setSession(_ session: String, member: String, group: String) throws {
        try store.run("UPDATE members SET session_id = ? WHERE group_id = ? AND name = ?",
                      [.text(session), .text(group), .text(member)])
    }

    /// 记下这位成员读到了哪条（只往前走）。
    public func markRead(_ id: Int64, member: String, group: String) throws {
        try store.run("UPDATE members SET last_read = MAX(last_read, ?) WHERE group_id = ? AND name = ?",
                      [.int(id), .text(group), .text(member)])
    }

    // MARK: 群消息

    /// 发一条，返回带 id 的；群的「最近动静」跟着更新。
    @discardableResult
    public func post(_ message: TeamMessage) throws -> TeamMessage {
        try store.transaction {
            try store.run("INSERT INTO messages (group_id, author, text, mentions, files, at) VALUES (?, ?, ?, ?, ?, ?)",
                          [.text(message.groupID), .text(message.author), .text(message.text),
                           .text(Self.encode(message.mentions)), .text(Self.encode(message.files)),
                           .real(message.at.timeIntervalSince1970)])
            var saved = message
            saved.id = store.lastInsertID
            try store.run("UPDATE groups SET updated_at = MAX(updated_at, ?) WHERE id = ?",
                          [.real(message.at.timeIntervalSince1970), .text(message.groupID)])
            return saved
        }
    }

    /// 一个群里 id 大于 after 的消息，从早到晚。
    public func messages(in group: String, after id: Int64 = 0, limit: Int = 500) -> [TeamMessage] {
        (try? store.query("""
            SELECT \(Self.messageColumns) FROM messages WHERE group_id = ? AND id > ? ORDER BY id LIMIT ?
            """, [.text(group), .int(id), .int(Int64(limit))], map: Self.message)) ?? []
    }

    /// 一个群里到 through 这条为止最近的 limit 条，从早到晚（群窗口显示、判断来回点名用）。
    public func recentMessages(in group: String, through id: Int64 = .max, limit: Int = 500) -> [TeamMessage] {
        let newest = (try? store.query("""
            SELECT \(Self.messageColumns) FROM messages WHERE group_id = ? AND id <= ? ORDER BY id DESC LIMIT ?
            """, [.text(group), .int(id), .int(Int64(limit))], map: Self.message)) ?? []
        return newest.reversed()
    }

    /// 所有群里 id 大于 after 的消息（App 轮询用）。
    public func messages(after id: Int64) -> [TeamMessage] {
        (try? store.query("SELECT \(Self.messageColumns) FROM messages WHERE id > ? ORDER BY id",
                          [.int(id)], map: Self.message)) ?? []
    }

    public var latestMessageID: Int64 {
        (try? store.query("SELECT COALESCE(MAX(id), 0) FROM messages") { $0.int(0) }.first) ?? 0
    }

    // MARK: 运行记录

    @discardableResult
    public func startRun(group: String, member: String, at: Date = Date()) throws -> Int64 {
        try store.run("INSERT INTO runs (group_id, member, started_at, status) VALUES (?, ?, ?, ?)",
                      [.text(group), .text(member), .real(at.timeIntervalSince1970),
                       .text(TeamRunRecord.Status.running.rawValue)])
        return store.lastInsertID
    }

    public func finishRun(_ id: Int64, status: TeamRunRecord.Status, detail: String?, at: Date = Date()) throws {
        try store.run("UPDATE runs SET status = ?, detail = ?, ended_at = ? WHERE id = ?",
                      [.text(status.rawValue), .optionalText(detail), .real(at.timeIntervalSince1970), .int(id)])
    }

    /// 还标着「在跑」的运行都标成失败（App 上次退出时没跑完的），返回这些运行。
    @discardableResult
    public func failRunningRuns(detail: String, at: Date = Date()) throws -> [TeamRunRecord] {
        let stale = (try? store.query("""
            SELECT \(Self.runColumns) FROM runs WHERE status = ? ORDER BY id
            """, [.text(TeamRunRecord.Status.running.rawValue)], map: Self.run)) ?? []
        for run in stale { try finishRun(run.id, status: .failed, detail: detail, at: at) }
        return stale
    }

    // MARK: App 的进度

    /// App 已经处理（按 @ 叫过人）到哪条消息；没记过是 nil。
    public var routedMessageID: Int64? {
        guard let rows = try? store.query("SELECT value FROM meta WHERE key = 'routed'", map: { $0.text(0) }),
              let value = rows.first ?? nil else { return nil }
        return Int64(value)
    }

    public func setRoutedMessageID(_ id: Int64) throws {
        try store.run("INSERT INTO meta (key, value) VALUES ('routed', ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value",
                      [.text(String(id))])
    }

    /// 一个群 since 之后开始的运行，从早到晚。
    public func runs(in group: String, since: Date) -> [TeamRunRecord] {
        (try? store.query("""
            SELECT \(Self.runColumns) FROM runs WHERE group_id = ? AND started_at >= ? ORDER BY started_at, id
            """, [.text(group), .real(since.timeIntervalSince1970)], map: Self.run)) ?? []
    }

    public func setRunPID(_ id: Int64, pid: Int32) throws {
        try store.run("UPDATE runs SET pid = ? WHERE id = ?", [.int(Int64(pid)), .int(id)])
    }

    /// 群主让这个群重新进行的时间（预算从这时重新算）；没有过是 nil。
    public func resumedAt(_ group: String) -> Date? {
        guard let rows = try? store.query("SELECT value FROM meta WHERE key = ?", [.text("resumed:" + group)],
                                          map: { $0.text(0) }),
              let value = rows.first ?? nil, let seconds = Double(value) else { return nil }
        return Date(timeIntervalSince1970: seconds)
    }

    public func setResumed(_ group: String, at: Date = Date()) throws {
        try store.run("INSERT INTO meta (key, value) VALUES (?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value",
                      [.text("resumed:" + group), .text(String(at.timeIntervalSince1970))])
    }

    // MARK: 行 ↔ 类型

    private static let groupColumns = "id, name, template, directory, owner, status, created_at, updated_at, summary"
    private static let messageColumns = "id, group_id, author, text, mentions, files, at"
    private static let runColumns = "id, group_id, member, started_at, ended_at, status, detail, pid"

    private static func run(_ row: SQLiteStore.Row) -> TeamRunRecord {
        TeamRunRecord(id: row.int(0), groupID: row.text(1) ?? "", member: row.text(2) ?? "",
                      startedAt: Date(timeIntervalSince1970: row.real(3)),
                      endedAt: row.isNull(4) ? nil : Date(timeIntervalSince1970: row.real(4)),
                      status: TeamRunRecord.Status(rawValue: row.text(5) ?? "") ?? .failed, detail: row.text(6),
                      pid: row.isNull(7) ? nil : Int32(truncatingIfNeeded: row.int(7)))
    }

    private static func group(_ row: SQLiteStore.Row) -> TeamGroup {
        TeamGroup(id: row.text(0) ?? "", name: row.text(1) ?? "", template: row.text(2) ?? "", directory: row.text(3) ?? "",
                  owner: row.text(4) ?? "", status: TeamGroup.Status(rawValue: row.text(5) ?? "") ?? .active,
                  createdAt: Date(timeIntervalSince1970: row.real(6)), updatedAt: Date(timeIntervalSince1970: row.real(7)),
                  summary: row.text(8))
    }

    private static func message(_ row: SQLiteStore.Row) -> TeamMessage {
        TeamMessage(id: row.int(0), groupID: row.text(1) ?? "", author: row.text(2) ?? "", text: row.text(3) ?? "",
                    mentions: decode(row.text(4)), files: decode(row.text(5)), at: Date(timeIntervalSince1970: row.real(6)))
    }

    private static func encode(_ list: [String]) -> String {
        (try? JSONEncoder().encode(list)).map { String(decoding: $0, as: UTF8.self) } ?? "[]"
    }

    private static func decode(_ text: String?) -> [String] {
        text.flatMap { try? JSONDecoder().decode([String].self, from: Data($0.utf8)) } ?? []
    }
}
