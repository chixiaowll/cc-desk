import Foundation

/// 一件承诺（设计 §5）：机器人答应要做的事。Item 只是「指针加承诺」，业务状态（事件确认没有、PR 合没合）永远去原系统查。
public struct BotItem: Equatable, Sendable, Codable {
    public enum Status: String, Codable, Sendable, CaseIterable {
        case open, waiting, needsYou = "needs_you", done, canceled

        public var isClosed: Bool { self == .done || self == .canceled }

        public var label: String {
            switch self {
            case .open: return "进行中"
            case .waiting: return "在等"
            case .needsYou: return "等你"
            case .done: return "完成"
            case .canceled: return "取消"
            }
        }
    }

    /// 从哪来：kind = slack / home / item / schedule / cli / system；url 是能点开的地方（Slack 线程链接等）。
    public struct Source: Equatable, Sendable, Codable {
        public var kind: String
        public var url: String?
        public var conversation: String?
        public var from: String?

        public init(kind: String, url: String? = nil, conversation: String? = nil, from: String? = nil) {
            self.kind = kind
            self.url = url
            self.conversation = conversation
            self.from = from
        }
    }

    /// 关联：kind = pr / worker / url / event…；state 只对 pr / worker 有意义（open 时不许关单）。
    public struct Link: Equatable, Sendable, Codable {
        public var kind: String
        public var value: String
        public var state: String?

        public init(kind: String, value: String, state: String? = nil) {
            self.kind = kind
            self.value = value
            self.state = state
        }

        /// 还开着的 PR / 还在跑的 worker：挡住关单。
        public var blocksClose: Bool { (kind == "pr" || kind == "worker") && (state ?? "open") == "open" }
    }

    public var id: Int64
    public var bot: String
    public var title: String
    public var status: Status
    public var doneMeans: String?
    public var waitReason: String?
    public var question: String?
    public var dueAt: Date?
    public var source: Source
    public var dedupeKey: String?
    public var links: [Link]
    public var tags: [String]
    public var createdAt: Date
    public var updatedAt: Date
    public var closedAt: Date?
    /// 最后一次「有动静」的时间（评论、改状态、关联），tick 用它判断久无动静。
    public var touchedAt: Date
    /// 派给哪个机器人做（bot 是派单的、要跟进结果的那个）。nil = 自己做。
    public var assignee: String?
    /// 在机器人之间转了几次（派单、交回、追问各算一次），到上限就停下转给主人。
    public var hops: Int?

    public init(id: Int64 = 0, bot: String, title: String, status: Status = .open, doneMeans: String? = nil,
                waitReason: String? = nil, question: String? = nil, dueAt: Date? = nil, source: Source,
                dedupeKey: String? = nil, links: [Link] = [], tags: [String] = [], createdAt: Date = Date(),
                updatedAt: Date? = nil, closedAt: Date? = nil, touchedAt: Date? = nil, assignee: String? = nil,
                hops: Int? = nil) {
        self.assignee = assignee
        self.hops = hops
        self.id = id
        self.bot = bot
        self.title = title
        self.status = status
        self.doneMeans = doneMeans
        self.waitReason = waitReason
        self.question = question
        self.dueAt = dueAt
        self.source = source
        self.dedupeKey = dedupeKey
        self.links = links
        self.tags = tags
        self.createdAt = createdAt
        self.updatedAt = updatedAt ?? createdAt
        self.closedAt = closedAt
        self.touchedAt = touchedAt ?? createdAt
    }

    public var blockingLinks: [Link] { links.filter(\.blocksClose) }
}

public struct BotItemComment: Equatable, Sendable, Codable {
    public var id: Int64
    public var itemID: Int64
    public var author: String
    public var text: String
    public var files: [String]
    public var at: Date
}

/// Item 的每次改动（谁、做了什么、改之前 / 之后），可追溯。
public struct BotItemEvent: Equatable, Sendable, Codable {
    public var id: Int64
    public var itemID: Int64
    public var actor: String
    public var action: String
    public var detail: String?
    public var at: Date
}

/// 一次运行（阶段 1 只由 `bot run-start` / `run-end` 记，阶段 3 由运行器记）。
public struct BotRun: Equatable, Sendable, Codable {
    public var id: Int64
    public var bot: String
    public var conversation: String
    public var startedAt: Date
    public var endedAt: Date?
    public var status: String
    public var summary: String?
    public var pid: Int32?
}

public enum BotItemError: Error, Equatable, CustomStringConvertible {
    case notFound(Int64)
    case notYours(Int64, owner: String)
    case closed(Int64, BotItem.Status)
    case blocked(Int64, [BotItem.Link])
    case missing(String)

    public var description: String {
        switch self {
        case .notFound(let id): return "没有 #\(id)"
        case .notYours(let id, let owner): return "#\(id) 属于 \(owner)，你只能操作自己的单"
        case .closed(let id, let status): return "#\(id) 已经\(status.label)，不能再改；需要的话重新开一张"
        case .blocked(let id, let links):
            let list = links.map { "\($0.kind) \($0.value)" }.joined(separator: "、")
            return "#\(id) 还有没结束的关联（\(list)），不能关；等它们结束，或加 --force --reason 说明为什么现在就关"
        case .missing(let what): return "缺少 \(what)"
        }
    }
}
