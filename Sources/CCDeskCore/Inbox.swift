import Foundation

/// 收件箱的一条（设计 §39）：agent 交给用户的一件事——需要你拍板的问题、它已经替你回复的、看过后跳过的、做完的。
/// 谁写、写什么由各自的技能 / 定时任务决定（`ccdesk inbox add`），CC Desk 只负责收集、提醒和展示。
public struct InboxItem: Codable, Equatable, Identifiable, Sendable {
    public enum Status: String, Codable, Sendable, CaseIterable {
        /// 待审批：agent 拟好了回复（`reply`），等你批准（或改过）后再发。
        case draft
        /// 需要你决定：拿不准、要你拍板或亲自回复。
        case needsYou = "needs-you"
        /// agent 已经替你回复 / 处理了。
        case replied
        /// 看过，不需要处理（别人已经答了、和你无关…）。
        case skipped
        /// 已完成（你标记处理过的，或定时任务做完的）。
        case done
    }

    /// 写入方给的稳定 id（如 `slack:<频道>:<消息时间戳>`）；同一个 id 再写是更新。
    public var id: String
    /// 来源（如「Slack 值守」「定时任务」）。
    public var source: String
    public var status: Status
    public var title: String
    /// 详情（Markdown）：原消息、排查结论、证据。
    public var body: String
    /// 拟好的回复（待审批），或 agent 已经发出的回复。
    public var reply: String?
    /// 打开原处的链接（Slack 消息、PR、文档…）。
    public var link: String?
    /// 写入它的会话（终端 id），用来跳回那个会话。
    public var terminalID: String?
    public var createdAt: Date
    public var updatedAt: Date

    public init(id: String, source: String, status: Status, title: String, body: String = "", reply: String? = nil,
                link: String? = nil, terminalID: String? = nil, createdAt: Date = Date(), updatedAt: Date? = nil) {
        self.id = id
        self.source = source
        self.status = status
        self.title = title
        self.body = body
        self.reply = reply
        self.link = link
        self.terminalID = terminalID
        self.createdAt = createdAt
        self.updatedAt = updatedAt ?? createdAt
    }
}

public enum Inbox {
    /// 只追加的日志里的一行：写入（整条，同 id 覆盖）、删除，或一次性提醒（`ccdesk notify`，不进列表）。
    public struct Record: Codable, Equatable, Sendable {
        public enum Op: String, Codable, Sendable { case upsert, delete, notify }
        public var op: Op
        public var item: InboxItem?
        public var id: String?
        public var notice: Notice?

        public static func upsert(_ item: InboxItem) -> Record { Record(op: .upsert, item: item) }
        public static func delete(_ id: String) -> Record { Record(op: .delete, id: id) }
        public static func notify(_ notice: Notice) -> Record { Record(op: .notify, notice: notice) }
    }

    public struct Notice: Codable, Equatable, Sendable {
        public var title: String
        public var body: String
        public var link: String?
        public var terminalID: String?
        public var at: Date

        public init(title: String, body: String = "", link: String? = nil, terminalID: String? = nil, at: Date = Date()) {
            self.title = title
            self.body = body
            self.link = link
            self.terminalID = terminalID
            self.at = at
        }
    }

    /// 保留 30 天（按最后更新时间）。
    public static let retention: TimeInterval = 30 * 86400

    public static let defaultLog = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".cc-desk/inbox.jsonl")

    static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return e
    }()

    static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()

    /// 一行 JSON（带换行），写进日志用。
    public static func line(_ record: Record) -> Data {
        var data = (try? encoder.encode(record)) ?? Data()
        data.append(UInt8(ascii: "\n"))
        return data
    }

    /// 解析日志（坏行跳过）。
    public static func records(in data: Data) -> [Record] {
        data.split(separator: UInt8(ascii: "\n")).compactMap { try? decoder.decode(Record.self, from: Data($0)) }
    }

    /// 把记录依次应用到当前状态上（同 id 后写的覆盖前面的；删除就去掉）。
    public static func apply(_ records: [Record], to items: inout [String: InboxItem]) {
        for record in records {
            switch record.op {
            case .upsert:
                if let item = record.item { items[item.id] = item }
            case .delete:
                if let id = record.id { items[id] = nil }
            case .notify:
                break
            }
        }
    }

    /// 写入（或更新）一条：已有的保留创建时间，没给的字段沿用旧值。
    public static func merged(_ new: InboxItem, over old: InboxItem?) -> InboxItem {
        guard let old else { return new }
        var item = new
        item.createdAt = old.createdAt
        if item.body.isEmpty { item.body = old.body }
        if item.reply == nil { item.reply = old.reply }
        if item.link == nil { item.link = old.link }
        if item.terminalID == nil { item.terminalID = old.terminalID }
        if item.title.isEmpty { item.title = old.title }
        if item.source.isEmpty { item.source = old.source }
        return item
    }

    /// 要你出手的：待审批、需要你决定。
    public static func needsAttention(_ status: InboxItem.Status) -> Bool {
        status == .draft || status == .needsYou
    }

    /// 新变成要你出手的（之前没有，或之前不是这两种）：提醒用。草稿改了一版不再重复提醒。
    public static func becameActionable(_ new: InboxItem, old: InboxItem?) -> Bool {
        needsAttention(new.status) && !(old.map { needsAttention($0.status) } ?? false)
    }

    /// 你在收件箱里对一条的处理，转交给写入它的会话（它负责真正去回复 / 补查）。
    public enum Response: Equatable, Sendable {
        /// 批准（或改过后）回复：照原文发出，不改写。
        case send(String)
        /// 给 agent 的指示（再查一下…、以后忽略这类…）。
        case instruct(String)
    }

    /// 发进那个会话的一句话：开头是固定标记 `[CC Desk 收件箱]` 和条目 id，技能据此认出来。
    public static func message(_ response: Response, for item: InboxItem) -> String {
        let link = item.link.map { "（\($0)）" } ?? ""
        switch response {
        case .send(let text):
            return L("inbox.message.send", item.id, item.title, link, item.id) + "\n" + text
        case .instruct(let text):
            return L("inbox.message.instruct", item.id, item.title, item.id) + "\n" + text
        }
    }

    /// 列表顺序：最近更新的在前。
    public static func sorted(_ items: [InboxItem]) -> [InboxItem] {
        items.sorted { $0.updatedAt != $1.updatedAt ? $0.updatedAt > $1.updatedAt : $0.id < $1.id }
    }

    /// 整理日志时留下的：最近 `retention` 内更新过的。
    public static func retained(_ items: [InboxItem], now: Date = Date()) -> [InboxItem] {
        items.filter { now.timeIntervalSince($0.updatedAt) < retention }
    }
}
