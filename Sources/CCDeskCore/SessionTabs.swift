import Foundation

/// 详情区标题栏的会话标签（设计 §36）：一排「最近活跃」的会话，当前会话不在其中时补在最后。
/// 标签按可用宽度平分（不超过最大宽度）；连最小宽度都放不下时，多出来的收进末尾的「更多」菜单，当前会话总是露在外面。
public enum SessionTabs {
    public struct Layout: Equatable, Sendable {
        /// 露在外面的标签（行 id，按顺序）。
        public let visible: [String]
        /// 收进「更多」菜单的标签。
        public let overflow: [String]
        /// 每个标签占的宽度（含间距）。
        public let tabWidth: Double
    }

    /// 标签的行 id：最近活跃（侧栏顺序）+ 不在其中的当前会话。
    public static func ids(recent: [String], current: String?) -> [String] {
        guard let current, !recent.contains(current) else { return recent }
        return recent + [current]
    }

    /// 按可用宽度排标签。宽度都含标签间距；overflowWidth 是「更多」按钮的宽度。
    public static func layout(_ ids: [String], current: String?, available: Double,
                              minWidth: Double, maxWidth: Double, overflowWidth: Double) -> Layout {
        guard !ids.isEmpty else { return Layout(visible: [], overflow: [], tabWidth: minWidth) }
        if Double(ids.count) * minWidth <= available {
            return Layout(visible: ids, overflow: [], tabWidth: min(maxWidth, available / Double(ids.count)))
        }
        let fit = max(1, Int((available - overflowWidth) / minWidth))
        var visible = Array(ids.prefix(fit))
        if let current, ids.contains(current), !visible.contains(current) {
            visible[visible.count - 1] = current
        }
        let shown = Set(visible)
        let width = min(maxWidth, max(minWidth, (available - overflowWidth) / Double(visible.count)))
        return Layout(visible: visible, overflow: ids.filter { !shown.contains($0) }, tabWidth: width)
    }
}
