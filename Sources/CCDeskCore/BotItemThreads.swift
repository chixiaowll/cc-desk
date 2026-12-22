import Foundation

/// 「同一件事」：一张单派出去的子单，来源对话是 `item:<父单编号>`；顶上那张的来源对话（比如 Slack thread）就是这件事。
/// 单子总表「按事情看」、单子详情里「同一件事的其他单」都用它。
public enum BotItemThreads {
    /// 父单编号（来源对话是 item:N 时）。
    public static func parentID(_ item: BotItem) -> Int64? {
        guard let c = item.source.conversation, c.hasPrefix("item:") else { return nil }
        return Int64(c.dropFirst(5))
    }

    /// 这件事的键：顺着父单往上找到顶，用顶上那张的来源对话；没有来源对话就用它自己的编号。
    public static func key(_ item: BotItem, lookup: (Int64) -> BotItem?) -> String {
        var top = item
        var seen: Set<Int64> = [item.id]
        while let pid = parentID(top), !seen.contains(pid), let parent = lookup(pid) {
            seen.insert(pid)
            top = parent
        }
        if parentID(top) == nil, let c = top.source.conversation, !c.isEmpty { return c }
        return "item:\(top.id)"
    }

    public struct Entry: Equatable, Sendable {
        public var item: BotItem
        /// 第几层子单（顶上的是 0）。
        public var depth: Int
    }

    public struct Thread: Equatable, Sendable, Identifiable {
        public var key: String
        /// 按树排好：父单后面紧跟它的子单；同一层旧的在前。
        public var entries: [Entry]
        public var id: String { key }
        /// 最近一次有动静的时间（排序用）。
        public var touchedAt: Date { entries.map(\.item.touchedAt).max() ?? .distantPast }
    }

    /// 把一批单按「同一件事」分组；最近有动静的事在前。
    public static func group(_ items: [BotItem]) -> [Thread] {
        let byID = Dictionary(items.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var groups: [String: [BotItem]] = [:]
        for item in items { groups[key(item, lookup: { byID[$0] }), default: []].append(item) }
        return groups.map { k, members in Thread(key: k, entries: tree(members)) }
            .sorted { $0.touchedAt > $1.touchedAt }
    }

    /// 一件事里的单排成树。父单不在这批里的，当成顶层。
    static func tree(_ members: [BotItem]) -> [Entry] {
        let ids = Set(members.map(\.id))
        var children: [Int64: [BotItem]] = [:]
        var roots: [BotItem] = []
        for m in members.sorted(by: { $0.id < $1.id }) {
            if let p = parentID(m), ids.contains(p), p != m.id { children[p, default: []].append(m) } else { roots.append(m) }
        }
        var out: [Entry] = []
        var visited: Set<Int64> = []
        func walk(_ item: BotItem, _ depth: Int) {
            guard visited.insert(item.id).inserted else { return }
            out.append(Entry(item: item, depth: depth))
            for c in children[item.id] ?? [] { walk(c, depth + 1) }
        }
        for r in roots { walk(r, 0) }
        return out
    }
}

extension BotDatabase {
    /// 和这张单同一件事的全部单（含它自己）：往上找到顶，再把顶上那个对话里开的单和所有子单都找出来。
    public func sameThread(_ id: Int64, limit: Int = 100) -> [BotItem] {
        guard let start = item(id) else { return [] }
        var top = start
        var seen: Set<Int64> = [start.id]
        while let pid = BotItemThreads.parentID(top), !seen.contains(pid), let parent = item(pid) {
            seen.insert(pid)
            top = parent
        }
        var found: [Int64: BotItem] = [top.id: top]
        var queue: [String] = ["item:\(top.id)"]
        if BotItemThreads.parentID(top) == nil, let c = top.source.conversation, !c.isEmpty { queue.append(c) }
        var asked: Set<String> = []
        while let conversation = queue.popLast(), found.count < limit {
            guard asked.insert(conversation).inserted else { continue }
            for child in items(.init(conversation: conversation, limit: limit)) where found[child.id] == nil {
                found[child.id] = child
                queue.append("item:\(child.id)")
            }
        }
        return found.values.sorted { $0.id < $1.id }
    }
}
