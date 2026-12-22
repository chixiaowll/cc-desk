import Foundation

/// 机器人的数据库（设计 §5.2）：`~/.cc-desk/bots.sqlite`（WAL）。Items、评论、改动记录、会话、运行记录、待发出的消息。
/// App 和各个机器人的 `ccdesk item` 命令同时读写，靠 SQLite 的锁；读改写都在 IMMEDIATE 事务里。一个连接只在一个线程上用。
public final class BotDatabase {
    private let store: SQLiteStore
    private let now: () -> Date

    public init(url: URL = BotPaths.database(), now: @escaping () -> Date = Date.init) throws {
        store = try SQLiteStore(url: url)
        self.now = now
        try store.exec("""
            CREATE TABLE IF NOT EXISTS items (
              id INTEGER PRIMARY KEY AUTOINCREMENT, bot TEXT NOT NULL, title TEXT NOT NULL, status TEXT NOT NULL,
              done_means TEXT, wait_reason TEXT, question TEXT, due_at REAL, source TEXT NOT NULL, dedupe_key TEXT,
              links TEXT NOT NULL DEFAULT '[]', tags TEXT NOT NULL DEFAULT '[]',
              created_at REAL NOT NULL, updated_at REAL NOT NULL, closed_at REAL, touched_at REAL NOT NULL,
              nudged_at REAL);
            CREATE INDEX IF NOT EXISTS items_bot_status ON items(bot, status);
            CREATE UNIQUE INDEX IF NOT EXISTS items_dedupe ON items(bot, dedupe_key)
              WHERE dedupe_key IS NOT NULL AND status NOT IN ('done', 'canceled');
            CREATE TABLE IF NOT EXISTS item_comments (
              id INTEGER PRIMARY KEY AUTOINCREMENT, item_id INTEGER NOT NULL, author TEXT NOT NULL, text TEXT NOT NULL,
              files TEXT NOT NULL DEFAULT '[]', at REAL NOT NULL);
            CREATE INDEX IF NOT EXISTS item_comments_item ON item_comments(item_id, id);
            CREATE TABLE IF NOT EXISTS item_events (
              id INTEGER PRIMARY KEY AUTOINCREMENT, item_id INTEGER NOT NULL, actor TEXT NOT NULL, action TEXT NOT NULL,
              detail TEXT, at REAL NOT NULL, run_id INTEGER);
            CREATE INDEX IF NOT EXISTS item_events_item ON item_events(item_id, id);
            CREATE INDEX IF NOT EXISTS item_events_run ON item_events(run_id);
            CREATE TABLE IF NOT EXISTS bot_conversations (
              bot TEXT NOT NULL, key TEXT NOT NULL, session_id TEXT, prompt_fingerprint TEXT, memory_hash TEXT,
              last_run_at REAL, PRIMARY KEY (bot, key));
            CREATE TABLE IF NOT EXISTS bot_runs (
              id INTEGER PRIMARY KEY AUTOINCREMENT, bot TEXT NOT NULL, conversation TEXT NOT NULL,
              started_at REAL NOT NULL, ended_at REAL, status TEXT NOT NULL, summary TEXT, pid INTEGER);
            CREATE INDEX IF NOT EXISTS bot_runs_bot ON bot_runs(bot, started_at);
            CREATE TABLE IF NOT EXISTS bot_modes (
              bot TEXT NOT NULL, key TEXT NOT NULL, mode TEXT NOT NULL, until REAL, by TEXT NOT NULL, reason TEXT,
              at REAL NOT NULL, PRIMARY KEY (bot, key));
            CREATE TABLE IF NOT EXISTS bot_mode_events (
              id INTEGER PRIMARY KEY AUTOINCREMENT, bot TEXT NOT NULL, key TEXT NOT NULL, mode TEXT, until REAL,
              by TEXT NOT NULL, reason TEXT, at REAL NOT NULL);
            CREATE TABLE IF NOT EXISTS bot_outbox (
              id INTEGER PRIMARY KEY AUTOINCREMENT, bot TEXT NOT NULL, target TEXT NOT NULL, payload TEXT NOT NULL,
              attempts INTEGER NOT NULL DEFAULT 0, next_at REAL NOT NULL, last_error TEXT, created_at REAL NOT NULL);
            """)
        // 后加的列（旧库补上）
        let columns = Set((try? store.query("PRAGMA table_info(items)", []) { $0.text(1) ?? "" }) ?? [])
        if !columns.contains("assignee") { try store.exec("ALTER TABLE items ADD COLUMN assignee TEXT") }
        if !columns.contains("hops") { try store.exec("ALTER TABLE items ADD COLUMN hops INTEGER") }
    }

    // MARK: Items：读

    public func item(_ id: Int64) -> BotItem? {
        (try? store.query("SELECT \(Self.itemColumns) FROM items WHERE id = ?", [.int(id)], map: Self.item))?.first
    }

    public struct Filter: Equatable, Sendable {
        public var bot: String?
        public var statuses: Set<BotItem.Status>?
        public var conversation: String?
        /// 只要 id 小于它的（翻页：上一页最后一个的 id）。
        public var before: Int64?
        public var limit: Int

        public init(bot: String? = nil, statuses: Set<BotItem.Status>? = nil, conversation: String? = nil,
                    before: Int64? = nil, limit: Int = 50) {
            self.bot = bot
            self.statuses = statuses
            self.conversation = conversation
            self.before = before
            self.limit = limit
        }

        public static let openStatuses: Set<BotItem.Status> = [.open, .waiting, .needsYou]
    }

    /// 新的在前。
    public func items(_ filter: Filter) -> [BotItem] {
        var sql = "SELECT \(Self.itemColumns) FROM items WHERE 1 = 1"
        var binds: [SQLiteStore.Bind] = []
        if let bot = filter.bot { sql += " AND (bot = ? OR assignee = ?)"; binds += [.text(bot), .text(bot)] }
        if let statuses = filter.statuses, !statuses.isEmpty {
            sql += " AND status IN (\(Array(repeating: "?", count: statuses.count).joined(separator: ", ")))"
            binds += statuses.map(\.rawValue).sorted().map { .text($0) }
        }
        if let conversation = filter.conversation {
            sql += " AND json_extract(source, '$.conversation') = ?"
            binds.append(.text(conversation))
        }
        if let before = filter.before { sql += " AND id < ?"; binds.append(.int(before)) }
        sql += " ORDER BY id DESC LIMIT ?"
        binds.append(.int(Int64(max(1, filter.limit))))
        return (try? store.query(sql, binds, map: Self.item)) ?? []
    }

    /// 搜历史：标题、完成标准、等待原因、问题、来源（对话键、链接、谁）、评论里含 query 的单（不分大小写），新的在前。
    /// query 空时就是全部单。before 翻页。
    public func search(bot: String?, query: String, statuses: Set<BotItem.Status>? = nil, before: Int64? = nil,
                       limit: Int = 50) -> [BotItem] {
        var sql = "SELECT \(Self.itemColumns) FROM items i WHERE 1 = 1"
        var binds: [SQLiteStore.Bind] = []
        if let bot { sql += " AND bot = ?"; binds.append(.text(bot)) }
        if let statuses, !statuses.isEmpty {
            sql += " AND status IN (\(Array(repeating: "?", count: statuses.count).joined(separator: ", ")))"
            binds += statuses.map(\.rawValue).sorted().map { .text($0) }
        }
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if !q.isEmpty {
            let like = "%" + q.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "%", with: "\\%")
                .replacingOccurrences(of: "_", with: "\\_") + "%"
            sql += """
                 AND (title LIKE ? ESCAPE '\\' OR IFNULL(done_means, '') LIKE ? ESCAPE '\\'
                      OR IFNULL(wait_reason, '') LIKE ? ESCAPE '\\' OR IFNULL(question, '') LIKE ? ESCAPE '\\'
                      OR source LIKE ? ESCAPE '\\'
                      OR EXISTS (SELECT 1 FROM item_comments c WHERE c.item_id = i.id AND c.text LIKE ? ESCAPE '\\'))
                """
            binds += Array(repeating: .text(like), count: 6)
        }
        if let before { sql += " AND id < ?"; binds.append(.int(before)) }
        sql += " ORDER BY id DESC LIMIT ?"
        binds.append(.int(Int64(max(1, limit))))
        return (try? store.query(sql, binds, map: Self.item)) ?? []
    }

    /// 一个机器人的全部单（带评论和改动记录），备份用；旧的在前。
    public struct ExportedItem: Codable, Equatable, Sendable {
        public var item: BotItem
        public var comments: [BotItemComment]
        public var events: [BotItemEvent]
    }

    public func export(bot: String) -> [ExportedItem] {
        let items = (try? store.query("SELECT \(Self.itemColumns) FROM items WHERE bot = ? ORDER BY id", [.text(bot)], map: Self.item)) ?? []
        return items.map { ExportedItem(item: $0, comments: comments($0.id), events: events($0.id)) }
    }

    public func comments(_ itemID: Int64) -> [BotItemComment] {
        (try? store.query("SELECT id, item_id, author, text, files, at FROM item_comments WHERE item_id = ? ORDER BY id",
                          [.int(itemID)]) { r in
            BotItemComment(id: r.int(0), itemID: r.int(1), author: r.text(2) ?? "", text: r.text(3) ?? "",
                           files: Self.decode([String].self, r.text(4)) ?? [], at: Date(timeIntervalSince1970: r.real(5)))
        }) ?? []
    }

    public func events(_ itemID: Int64) -> [BotItemEvent] {
        (try? store.query("SELECT id, item_id, actor, action, detail, at FROM item_events WHERE item_id = ? ORDER BY id",
                          [.int(itemID)]) { r in
            BotItemEvent(id: r.int(0), itemID: r.int(1), actor: r.text(2) ?? "", action: r.text(3) ?? "",
                         detail: r.text(4), at: Date(timeIntervalSince1970: r.real(5)))
        }) ?? []
    }

    /// 某个机器人在 since 之后有没有动过任何单（开单、评论、改状态）：承诺检查用。
    public func touchedAnyItem(bot: String, since: Date) -> Bool {
        let n = (try? store.query("""
            SELECT COUNT(*) FROM item_events e JOIN items i ON i.id = e.item_id
            WHERE i.bot = ? AND e.at >= ? AND e.actor = ?
            """, [.text(bot), .real(since.timeIntervalSince1970), .text(bot)]) { $0.int(0) })?.first ?? 0
        return n > 0
    }

    // MARK: Items：写

    public struct NewItem: Sendable {
        public var title: String
        public var status: BotItem.Status = .open
        public var doneMeans: String?
        public var waitReason: String?
        public var question: String?
        public var dueAt: Date?
        public var source: BotItem.Source
        public var dedupeKey: String?
        public var links: [BotItem.Link] = []
        public var tags: [String] = []

        public init(title: String, source: BotItem.Source) {
            self.title = title
            self.source = source
        }
    }

    /// 开单。同一个机器人里同一个去重键已有没关的单时不新建，返回那一张（created = false），并记一条评论说明又被提起。
    @discardableResult
    public func add(_ new: NewItem, bot: String, actor: String) throws -> (item: BotItem, created: Bool) {
        let title = new.title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { throw BotItemError.missing("标题") }
        if new.status == .waiting, (new.waitReason ?? "").isEmpty { throw BotItemError.missing("在等什么（--reason）") }
        return try store.transaction {
            let t = now()
            if let key = new.dedupeKey, let existing = try store.query("""
                SELECT \(Self.itemColumns) FROM items WHERE bot = ? AND dedupe_key = ? AND status NOT IN ('done', 'canceled')
                """, [.text(bot), .text(key)], map: Self.item).first {
                try insertComment(existing.id, author: actor, text: "又一次提到：\(title)", files: [], at: t)
                try touch(existing.id, at: t)
                try insertEvent(existing.id, actor: actor, action: "mentioned", detail: title, at: t)
                return (self.itemInTransaction(existing.id) ?? existing, false)
            }
            try store.run("""
                INSERT INTO items (bot, title, status, done_means, wait_reason, question, due_at, source, dedupe_key, links,
                                   tags, created_at, updated_at, touched_at)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """, [.text(bot), .text(title), .text(new.status.rawValue), .optionalText(new.doneMeans),
                      .optionalText(new.waitReason), .optionalText(new.question),
                      new.dueAt.map { .real($0.timeIntervalSince1970) } ?? .optionalText(nil),
                      .text(Self.encode(new.source)), .optionalText(new.dedupeKey), .text(Self.encode(new.links)),
                      .text(Self.encode(new.tags)), .real(t.timeIntervalSince1970), .real(t.timeIntervalSince1970),
                      .real(t.timeIntervalSince1970)])
            let id = store.lastInsertID
            try insertEvent(id, actor: actor, action: "created", detail: new.status.rawValue, at: t)
            guard let item = itemInTransaction(id) else { throw BotItemError.notFound(id) }
            return (item, true)
        }
    }

    public func comment(_ id: Int64, author: String, text: String, files: [String] = [], asBot: String? = nil) throws {
        let body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty || !files.isEmpty else { throw BotItemError.missing("评论内容") }
        try store.transaction {
            _ = try ownedItem(id, asBot: asBot)
            let t = now()
            try insertComment(id, author: author, text: body, files: files, at: t)
            try touch(id, at: t)
            try insertEvent(id, actor: author, action: "commented", detail: nil, at: t)
        }
    }

    /// 改状态。asBot：机器人自己在改时传它的名字（只能改自己的单）；主人在 App 里改时传 nil。
    /// 关单（done）时挡住还没结束的关联，force 加原因才放行；已关的单不能再改。
    @discardableResult
    public func setStatus(_ id: Int64, _ status: BotItem.Status, actor: String, asBot: String? = nil,
                          reason: String? = nil, question: String? = nil, force: Bool = false) throws -> BotItem {
        let reasonText = reason?.trimmingCharacters(in: .whitespacesAndNewlines)
        switch status {
        case .waiting where (reasonText ?? "").isEmpty: throw BotItemError.missing("在等什么（--reason）")
        case .canceled where (reasonText ?? "").isEmpty: throw BotItemError.missing("为什么不做了（--reason）")
        case .needsYou where (question ?? reasonText ?? "").isEmpty: throw BotItemError.missing("要问主人什么（--question）")
        default: break
        }
        if force, (reasonText ?? "").isEmpty { throw BotItemError.missing("强制关闭的原因（--reason）") }
        return try store.transaction {
            let item = try ownedItem(id, asBot: asBot)
            if item.status.isClosed { throw BotItemError.closed(id, item.status) }
            if status == .done, !item.blockingLinks.isEmpty, !force { throw BotItemError.blocked(id, item.blockingLinks) }
            let t = now()
            let closed = status.isClosed ? t.timeIntervalSince1970 : nil
            try store.run("""
                UPDATE items SET status = ?, wait_reason = ?, question = ?, updated_at = ?, touched_at = ?,
                                 closed_at = ?, nudged_at = NULL WHERE id = ?
                """, [.text(status.rawValue), .optionalText(status == .waiting ? reasonText : item.waitReason),
                      .optionalText(status == .needsYou ? (question ?? reasonText) : nil),
                      .real(t.timeIntervalSince1970), .real(t.timeIntervalSince1970),
                      closed.map { .real($0) } ?? .optionalText(nil), .int(id)])
            var detail = "\(item.status.rawValue) → \(status.rawValue)"
            if let reasonText, !reasonText.isEmpty { detail += "：\(reasonText)" }
            if let question, status == .needsYou { detail += "：\(question)" }
            if force { detail += "（强制）" }
            try insertEvent(id, actor: actor, action: "status", detail: detail, at: t)
            guard let updated = itemInTransaction(id) else { throw BotItemError.notFound(id) }
            return updated
        }
    }

    /// 加关联，或更新同类同值关联的状态（比如 PR 合了：state = merged）。
    @discardableResult
    public func link(_ id: Int64, _ link: BotItem.Link, actor: String, asBot: String? = nil) throws -> BotItem {
        try store.transaction {
            let item = try ownedItem(id, asBot: asBot)
            var links = item.links
            if let i = links.firstIndex(where: { $0.kind == link.kind && $0.value == link.value }) {
                links[i].state = link.state ?? links[i].state
            } else {
                links.append(link)
            }
            let t = now()
            try store.run("UPDATE items SET links = ?, updated_at = ?, touched_at = ? WHERE id = ?",
                          [.text(Self.encode(links)), .real(t.timeIntervalSince1970), .real(t.timeIntervalSince1970), .int(id)])
            try insertEvent(id, actor: actor, action: "link",
                            detail: "\(link.kind) \(link.value)\(link.state.map { "（\($0)）" } ?? "")", at: t)
            guard let updated = itemInTransaction(id) else { throw BotItemError.notFound(id) }
            return updated
        }
    }

    /// 改截止时间（在等的单说清等到什么时候）。nil 是去掉。
    @discardableResult
    public func setDue(_ id: Int64, _ due: Date?, actor: String, asBot: String? = nil) throws -> BotItem {
        try store.transaction {
            _ = try ownedItem(id, asBot: asBot)
            let t = now()
            try store.run("UPDATE items SET due_at = ?, updated_at = ?, touched_at = ? WHERE id = ?",
                          [due.map { .real($0.timeIntervalSince1970) } ?? .optionalText(nil), .real(t.timeIntervalSince1970),
                           .real(t.timeIntervalSince1970), .int(id)])
            try insertEvent(id, actor: actor, action: "due", detail: due.map { BotCLI.formatDate($0) } ?? "去掉", at: t)
            guard let updated = itemInTransaction(id) else { throw BotItemError.notFound(id) }
            return updated
        }
    }

    /// 派给别的机器人做（或改派）。派单的（item.bot）和现在的负责人都能派；派了就回到「进行中」，转手次数 +1。
    @discardableResult
    public func assign(_ id: Int64, to assignee: String?, actor: String, asBot: String? = nil) throws -> BotItem {
        try store.transaction {
            let item = try ownedItem(id, asBot: asBot)
            if item.status.isClosed { throw BotItemError.closed(id, item.status) }
            let t = now()
            try store.run("""
                UPDATE items SET assignee = ?, hops = COALESCE(hops, 0) + 1, status = 'open', updated_at = ?, touched_at = ?,
                                 nudged_at = NULL WHERE id = ?
                """, [.optionalText(assignee), .real(t.timeIntervalSince1970), .real(t.timeIntervalSince1970), .int(id)])
            try insertEvent(id, actor: actor, action: "assigned", detail: assignee.map { "派给 \($0)" } ?? "收回自己做", at: t)
            guard let updated = itemInTransaction(id) else { throw BotItemError.notFound(id) }
            return updated
        }
    }

    /// 机器人之间转了一次（交回、追问）：转手次数 +1，返回新的次数。
    public func bumpHops(_ id: Int64) throws -> Int {
        try store.run("UPDATE items SET hops = COALESCE(hops, 0) + 1 WHERE id = ?", [.int(id)])
        return Int((try? store.query("SELECT COALESCE(hops, 0) FROM items WHERE id = ?", [.int(id)]) { $0.int(0) })?.first ?? 0)
    }

    /// tick 叫醒过一次（记下时间，下一轮还没动静就转「等你」）。定期看进度不算机器人之间来回，转手次数清回 1。
    public func markNudged(_ id: Int64, detail: String) throws {
        try store.transaction {
            let t = now()
            try store.run("UPDATE items SET nudged_at = ?, hops = 1 WHERE id = ?", [.real(t.timeIntervalSince1970), .int(id)])
            try insertEvent(id, actor: "system", action: "nudged", detail: detail, at: t)
        }
    }

    public func nudgedAt(_ id: Int64) -> Date? {
        (try? store.query("SELECT nudged_at FROM items WHERE id = ?", [.int(id)]) { $0.isNull(0) ? nil : Date(timeIntervalSince1970: $0.real(0)) })?.first ?? nil
    }

    // MARK: 运行记录（阶段 1：外部脚本用 run-start / run-end 报告，承诺检查按它找这次运行的开始时间）

    public func startRun(bot: String, conversation: String, pid: Int32? = nil) throws -> Int64 {
        try store.run("INSERT INTO bot_runs (bot, conversation, started_at, status, pid) VALUES (?, ?, ?, 'running', ?)",
                      [.text(bot), .text(conversation), .real(now().timeIntervalSince1970),
                       pid.map { .int(Int64($0)) } ?? .optionalText(nil)])
        return store.lastInsertID
    }

    public func endRun(_ id: Int64, status: String, summary: String?) throws {
        try store.run("UPDATE bot_runs SET ended_at = ?, status = ?, summary = ? WHERE id = ?",
                      [.real(now().timeIntervalSince1970), .text(status), .optionalText(summary), .int(id)])
    }

    public func run(_ id: Int64) -> BotRun? {
        (try? store.query("SELECT id, bot, conversation, started_at, ended_at, status, summary, pid FROM bot_runs WHERE id = ?",
                          [.int(id)], map: Self.run))?.first
    }

    public func runs(bot: String, limit: Int = 20) -> [BotRun] {
        (try? store.query("""
            SELECT id, bot, conversation, started_at, ended_at, status, summary, pid FROM bot_runs
            WHERE bot = ? ORDER BY id DESC LIMIT ?
            """, [.text(bot), .int(Int64(limit))], map: Self.run)) ?? []
    }

    /// 正在跑的对话（还没结束、进程还活着，最近一天开始的）。tick 不去叫醒正在干活的。
    public func activeConversations(alive: (Int32) -> Bool) -> Set<String> {
        let since = now().timeIntervalSince1970 - 86400
        let rows = (try? store.query("SELECT conversation, pid FROM bot_runs WHERE ended_at IS NULL AND started_at > ? AND pid IS NOT NULL",
                                     [.real(since)]) { r in (r.text(0), Int32(truncatingIfNeeded: r.int(1))) }) ?? []
        return Set(rows.filter { alive($0.1) }.compactMap(\.0))
    }

    /// 所有机器人里还没结束、进程还活着的运行数（运行器限全局并发用）。只看最近一天开始的。
    public func runningCount(alive: (Int32) -> Bool) -> Int {
        let since = Date().timeIntervalSince1970 - 86400
        let pids = (try? store.query("SELECT pid FROM bot_runs WHERE ended_at IS NULL AND started_at > ? AND pid IS NOT NULL",
                                     [.real(since)]) { r in Int32(truncatingIfNeeded: r.int(0)) }) ?? []
        return pids.filter(alive).count
    }

    // MARK: 会话

    public struct Conversation: Equatable, Sendable {
        public var bot: String
        public var key: String
        public var sessionID: String?
        public var promptFingerprint: String?
        public var memoryHash: String?
        public var lastRunAt: Date?
    }

    /// 这个机器人有会话的对话，最近跑过的在前。
    public func conversations(bot: String, limit: Int = 30) -> [Conversation] {
        (try? store.query("""
            SELECT bot, key, session_id, prompt_fingerprint, memory_hash, last_run_at FROM bot_conversations
            WHERE bot = ? AND session_id IS NOT NULL ORDER BY last_run_at DESC LIMIT ?
            """, [.text(bot), .int(Int64(limit))]) { r in
            Conversation(bot: r.text(0) ?? "", key: r.text(1) ?? "", sessionID: r.text(2), promptFingerprint: r.text(3),
                         memoryHash: r.text(4), lastRunAt: r.isNull(5) ? nil : Date(timeIntervalSince1970: r.real(5)))
        }) ?? []
    }

    public func conversation(bot: String, key: String) -> Conversation? {
        (try? store.query("""
            SELECT bot, key, session_id, prompt_fingerprint, memory_hash, last_run_at FROM bot_conversations
            WHERE bot = ? AND key = ?
            """, [.text(bot), .text(key)]) { r in
            Conversation(bot: r.text(0) ?? "", key: r.text(1) ?? "", sessionID: r.text(2), promptFingerprint: r.text(3),
                         memoryHash: r.text(4), lastRunAt: r.isNull(5) ? nil : Date(timeIntervalSince1970: r.real(5)))
        })?.first
    }

    public func saveConversation(_ c: Conversation) throws {
        try store.run("""
            INSERT INTO bot_conversations (bot, key, session_id, prompt_fingerprint, memory_hash, last_run_at)
            VALUES (?, ?, ?, ?, ?, ?)
            ON CONFLICT(bot, key) DO UPDATE SET session_id = excluded.session_id,
              prompt_fingerprint = excluded.prompt_fingerprint, memory_hash = excluded.memory_hash,
              last_run_at = excluded.last_run_at
            """, [.text(c.bot), .text(c.key), .optionalText(c.sessionID), .optionalText(c.promptFingerprint),
                  .optionalText(c.memoryHash), c.lastRunAt.map { .real($0.timeIntervalSince1970) } ?? .optionalText(nil)])
    }

    // MARK: 模式

    public func modeOverrides(bot: String) -> [BotMode.Override] {
        (try? store.query("SELECT bot, key, mode, until, by, reason, at FROM bot_modes WHERE bot = ?", [.text(bot)]) { r in
            BotMode.Override(bot: r.text(0) ?? "", key: r.text(1) ?? "", mode: BotMode(rawValue: r.text(2) ?? "") ?? .assist,
                             until: r.isNull(3) ? nil : Date(timeIntervalSince1970: r.real(3)), by: r.text(4) ?? "",
                             reason: r.text(5), at: Date(timeIntervalSince1970: r.real(6)))
        }) ?? []
    }

    /// 切换（mode 为 nil = 撤销这条设置，回到下一级）。每次都记一条切换记录。
    public func setMode(bot: String, key: String = "", mode: BotMode?, until: Date? = nil, by: String, reason: String? = nil) throws {
        try store.transaction {
            let t = now().timeIntervalSince1970
            if let mode {
                try store.run("""
                    INSERT INTO bot_modes (bot, key, mode, until, by, reason, at) VALUES (?, ?, ?, ?, ?, ?, ?)
                    ON CONFLICT(bot, key) DO UPDATE SET mode = excluded.mode, until = excluded.until, by = excluded.by,
                      reason = excluded.reason, at = excluded.at
                    """, [.text(bot), .text(key), .text(mode.rawValue), until.map { .real($0.timeIntervalSince1970) } ?? .optionalText(nil),
                          .text(by), .optionalText(reason), .real(t)])
            } else {
                try store.run("DELETE FROM bot_modes WHERE bot = ? AND key = ?", [.text(bot), .text(key)])
            }
            try store.run("INSERT INTO bot_mode_events (bot, key, mode, until, by, reason, at) VALUES (?, ?, ?, ?, ?, ?, ?)",
                          [.text(bot), .text(key), .optionalText(mode?.rawValue), until.map { .real($0.timeIntervalSince1970) } ?? .optionalText(nil),
                           .text(by), .optionalText(reason), .real(t)])
        }
    }

    /// 最近的切换记录（新的在前）。
    public func modeEvents(bot: String, limit: Int = 20) -> [(key: String, mode: String?, by: String, reason: String?, at: Date)] {
        (try? store.query("""
            SELECT key, mode, by, reason, at FROM bot_mode_events WHERE bot = ? ORDER BY id DESC LIMIT ?
            """, [.text(bot), .int(Int64(limit))]) { r in
            (r.text(0) ?? "", r.text(1), r.text(2) ?? "", r.text(3), Date(timeIntervalSince1970: r.real(4)))
        }) ?? []
    }

    // MARK: 内部

    private func ownedItem(_ id: Int64, asBot: String?) throws -> BotItem {
        guard let item = itemInTransaction(id) else { throw BotItemError.notFound(id) }
        if let asBot, item.bot != asBot, item.assignee != asBot { throw BotItemError.notYours(id, owner: item.bot) }
        return item
    }

    private func itemInTransaction(_ id: Int64) -> BotItem? {
        (try? store.query("SELECT \(Self.itemColumns) FROM items WHERE id = ?", [.int(id)], map: Self.item))?.first
    }

    private func touch(_ id: Int64, at t: Date) throws {
        try store.run("UPDATE items SET updated_at = ?, touched_at = ?, nudged_at = NULL WHERE id = ?",
                      [.real(t.timeIntervalSince1970), .real(t.timeIntervalSince1970), .int(id)])
    }

    private func insertComment(_ id: Int64, author: String, text: String, files: [String], at t: Date) throws {
        try store.run("INSERT INTO item_comments (item_id, author, text, files, at) VALUES (?, ?, ?, ?, ?)",
                      [.int(id), .text(author), .text(text), .text(Self.encode(files)), .real(t.timeIntervalSince1970)])
    }

    private func insertEvent(_ id: Int64, actor: String, action: String, detail: String?, at t: Date) throws {
        try store.run("INSERT INTO item_events (item_id, actor, action, detail, at) VALUES (?, ?, ?, ?, ?)",
                      [.int(id), .text(actor), .text(action), .optionalText(detail), .real(t.timeIntervalSince1970)])
    }

    private static let itemColumns = """
        id, bot, title, status, done_means, wait_reason, question, due_at, source, dedupe_key, links, tags,
        created_at, updated_at, closed_at, touched_at, assignee, hops
        """

    private static func item(_ r: SQLiteStore.Row) -> BotItem {
        BotItem(id: r.int(0), bot: r.text(1) ?? "", title: r.text(2) ?? "",
                status: BotItem.Status(rawValue: r.text(3) ?? "") ?? .open, doneMeans: r.text(4), waitReason: r.text(5),
                question: r.text(6), dueAt: r.isNull(7) ? nil : Date(timeIntervalSince1970: r.real(7)),
                source: decode(BotItem.Source.self, r.text(8)) ?? BotItem.Source(kind: "unknown"), dedupeKey: r.text(9),
                links: decode([BotItem.Link].self, r.text(10)) ?? [], tags: decode([String].self, r.text(11)) ?? [],
                createdAt: Date(timeIntervalSince1970: r.real(12)), updatedAt: Date(timeIntervalSince1970: r.real(13)),
                closedAt: r.isNull(14) ? nil : Date(timeIntervalSince1970: r.real(14)),
                touchedAt: Date(timeIntervalSince1970: r.real(15)), assignee: r.text(16),
                hops: r.isNull(17) ? nil : Int(r.int(17)))
    }

    private static func run(_ r: SQLiteStore.Row) -> BotRun {
        BotRun(id: r.int(0), bot: r.text(1) ?? "", conversation: r.text(2) ?? "",
               startedAt: Date(timeIntervalSince1970: r.real(3)),
               endedAt: r.isNull(4) ? nil : Date(timeIntervalSince1970: r.real(4)), status: r.text(5) ?? "",
               summary: r.text(6), pid: r.isNull(7) ? nil : Int32(truncatingIfNeeded: r.int(7)))
    }

    static func encode<T: Encodable>(_ value: T) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return (try? encoder.encode(value)).map { String(decoding: $0, as: UTF8.self) } ?? "null"
    }

    static func decode<T: Decodable>(_ type: T.Type, _ text: String?) -> T? {
        guard let text else { return nil }
        return try? JSONDecoder().decode(type, from: Data(text.utf8))
    }
}
