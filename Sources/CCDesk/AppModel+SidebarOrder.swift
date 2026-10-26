import AppKit
import CCDeskCore

/// 侧栏顺序（右键菜单 / 拖拽）。
extension AppModel {
    func moveGroup(_ id: String, _ move: SidebarOrder.Move) {
        sidebarOrder.moveGroup(id, move, in: groups.map(\.id))
        orderChanged()
    }

    func moveRow(_ row: SidebarRow, _ move: SidebarOrder.Move) {
        guard let group = groups.first(where: { $0.rows.contains { $0.id == row.id } }) else { return }
        sidebarOrder.moveRow(row.id, move, in: group.rows)
        orderChanged()
    }

    /// 拖拽：payload 为 "group:<id>" 或 "row:<id>"；放到同类的目标上即占据目标的位置（会话只能在组内移动）。
    /// 目录放到某个会话行上时按该行所在的目录处理（展开的目录里大部分面积是会话行，只认标题行很难放中）。
    func dropForReorder(_ payload: String, ontoGroup groupID: String?, ontoRow rowID: String?) -> Bool {
        let ok = reorder(payload, ontoGroup: groupID, ontoRow: rowID)
        AssistantDiag.log("sidebar drop kind=\(payload.split(separator: ":").first ?? "?") " +
                          "onto=\(groupID != nil ? "group" : "row") ok=\(ok)")
        return ok
    }

    private func reorder(_ payload: String, ontoGroup: String?, ontoRow rowID: String?) -> Bool {
        let groupID = ontoGroup ?? rowID.flatMap { id in groups.first { $0.rows.contains { $0.id == id } }?.id }
        // 单会话目录合并成一行（§35）：拖这一行等于拖整个目录。
        let draggedRow = payload.hasPrefix("row:") ? String(payload.dropFirst("row:".count)) : nil
        let soloGroup = draggedRow.flatMap { id in groups.first { $0.rows.count == 1 && $0.rows.first?.id == id }?.id }
        if let soloGroup, let groupID, soloGroup != groupID {
            let ids = groups.map(\.id)
            guard let index = ids.firstIndex(of: groupID) else { return false }
            sidebarOrder.moveGroup(soloGroup, to: index, in: ids)
        } else if payload.hasPrefix("group:"), let groupID {
            let id = String(payload.dropFirst("group:".count))
            let ids = groups.map(\.id)
            guard id != groupID, let index = ids.firstIndex(of: groupID) else { return false }
            sidebarOrder.moveGroup(id, to: index, in: ids)
        } else if payload.hasPrefix("row:"), ontoGroup == nil, let rowID {
            let id = String(payload.dropFirst("row:".count))
            guard id != rowID, let group = groups.first(where: { $0.rows.contains { $0.id == rowID } }),
                  group.rows.contains(where: { $0.id == id }),
                  let index = group.rows.firstIndex(where: { $0.id == rowID }) else { return false }
            sidebarOrder.moveRow(id, to: index, in: group.rows)
        } else {
            return false
        }
        orderChanged()
        return true
    }

    private func orderChanged() {
        rebuildGroups()
        let snapshot = sidebarOrder
        queue.async { snapshot.save() }
    }
}
