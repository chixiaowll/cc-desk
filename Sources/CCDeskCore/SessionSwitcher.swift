import Foundation

/// 快速切换会话（⌘P，设计 §32）：会话超过 9 个时 ⌘1–9 不够用，按名字 / 项目 / agent / 模型搜索切换。
public enum SessionSwitcher {
    public struct Item: Equatable, Sendable {
        public let id: String
        public let name: String
        public let project: String
        public let agent: String
        public let model: String?

        public init(id: String, name: String, project: String, agent: String, model: String?) {
            self.id = id
            self.name = name
            self.project = project
            self.agent = agent
            self.model = model
        }
    }

    /// 匹配并排序：空格分开的每个词都要出现在名字 / 项目 / agent / 模型里（不分大小写）；
    /// 名字开头命中 > 名字里命中 > 只在项目等里命中，同分保持侧栏顺序。没有搜索词时按侧栏顺序全列出。
    public static func rank(_ items: [Item], query: String) -> [Item] {
        let words = query.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
        guard !words.isEmpty else { return items }
        var scored: [(score: Int, index: Int, item: Item)] = []
        for (index, item) in items.enumerated() {
            let name = item.name.lowercased()
            let hay = [name, item.project.lowercased(), item.agent.lowercased(), item.model?.lowercased() ?? ""]
                .joined(separator: " ")
            guard words.allSatisfy({ hay.contains($0) }) else { continue }
            var score = 0
            for w in words {
                if name.hasPrefix(w) { score += 3 } else if name.contains(w) { score += 2 } else { score += 1 }
            }
            scored.append((score, index, item))
        }
        scored.sort { $0.score != $1.score ? $0.score > $1.score : $0.index < $1.index }
        return scored.map(\.item)
    }

    /// 打开面板时默认选中哪一项：没有搜索词时选「上一个用过的会话」（像 ⌘Tab，按 ⌘P ↩ 就能来回切），
    /// 否则选第一项。recent 为最近选中过的会话 id（新的在前，含当前会话）。
    public static func initialSelection(_ ranked: [Item], query: String, current: String?, recent: [String]) -> Int {
        guard query.trimmingCharacters(in: .whitespaces).isEmpty else { return 0 }
        for id in recent where id != current {
            if let i = ranked.firstIndex(where: { $0.id == id }) { return i }
        }
        return ranked.firstIndex { $0.id != current } ?? 0
    }

    /// ⌘] / ⌘[：按侧栏顺序的下一个 / 上一个（首尾相接）；当前不在列表里时从第一个 / 最后一个开始。
    public static func adjacent(_ ids: [String], current: String?, step: Int) -> String? {
        guard !ids.isEmpty else { return nil }
        guard let current, let i = ids.firstIndex(of: current) else { return step > 0 ? ids.first : ids.last }
        return ids[((i + step) % ids.count + ids.count) % ids.count]
    }

    /// 记一次选中：放到最前，去重，最多保留 limit 个。
    public static func noteSelected(_ id: String, in recent: [String], limit: Int = 30) -> [String] {
        Array(([id] + recent.filter { $0 != id }).prefix(limit))
    }
}
