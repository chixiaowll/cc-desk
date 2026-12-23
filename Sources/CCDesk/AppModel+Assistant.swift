import Foundation
import CCDeskCore

/// 语音助手对 App 的操作：复用侧栏的现有动作（选中 / 关闭 / 读记录）。会话的短 id 由工具执行器统一分配。
extension AppModel: AssistantHost {
    func sidebarRow(_ rowID: String) -> SidebarRow? {
        groups.lazy.flatMap(\.rows).first { $0.id == rowID }
    }

    /// 侧栏会话（带稳定短 id），按侧栏顺序。
    func assistantSessions() -> [AssistantSessionInfo] {
        // 每个会话带上快捷栏编号（与 ⌘1–9 同号）和在全部会话列表里的位置：「第 N 个」默认指最近活跃，也能说「全部会话里第 N 个」。
        let placements = sidebarLayout.placements
        return groups.flatMap { group in
            group.rows.map { row in
                let placement = placements[row.id]
                return AssistantSessionInfo(rowID: row.id, shortID: toolbox.shortID(forRow: row.id), title: row.displayName,
                                     dir: group.title, agent: row.session.kind, status: row.session.status,
                                     isSelected: row.id == selectedID, isEmbedded: row.session.host.isEmbedded,
                                     delegatedTask: work.delegatedTask(rowID: row.id), model: row.model,
                                     position: placement?.number ?? 0, list: placement?.section,
                                     listPosition: placement?.position ?? 0)
            }
        }
    }

    /// 可新建会话的项目：侧栏分组根目录 + 最近目录。
    func assistantProjects() -> [AssistantProject] {
        var seen = Set<String>()
        return (groups.map { AssistantProject(name: $0.title, path: $0.id) }
            + recentDirs.map { AssistantProject(name: HistoryEntry.projectTitle(root: $0), path: $0) })
            .filter { seen.insert($0.path).inserted }
    }

    func assistantContext(pendingText: String, lastSummary: String?) -> AssistantContext {
        AssistantContext(sessions: assistantSessions(), projects: assistantProjects(), pendingText: pendingText,
                         lastTurnSummary: lastSummary, language: Localization.currentLanguage,
                         companion: companion.assistantContext())
    }

    func companionCancel() -> Bool {
        companion.cancel(reason: "user")
    }

    func companionContinuation() -> String? {
        companion.continuation()
    }

    func companionConversationEnded() {
        companion.cancel(reason: "conversation mode off")
    }

    func assistantRow(_ rowID: String) -> (title: String, status: AgentStatus, isEmbedded: Bool)? {
        sidebarRow(rowID).map { ($0.displayName, $0.session.status, $0.session.host.isEmbedded) }
    }

    func assistantSwitch(to rowID: String) {
        if let row = sidebarRow(rowID) { activate(row) }
    }

    func assistantClose(_ rowID: String) {
        if let row = sidebarRow(rowID) { closeWithoutConfirmation(row) }
    }

    func assistantRespondApproval(rowID: String, expectedReason: String?, expectedEpisode: Int?,
                                  approve: Bool) -> ApprovalNotification.Decision {
        let row = sidebarRow(rowID)
        var decision = ApprovalNotification.decide(expectedReason: expectedReason, expectedEpisode: expectedEpisode,
                                                   host: row?.session.host,
                                                   agent: row?.session.kind ?? .other, status: row?.session.status,
                                                   currentEpisode: waitingEpisodes.episode(rowID)?.id)
        let terminal = row?.session.host.terminalID.flatMap(pool.terminal)
        if decision == .apply, terminal == nil { decision = .gone }
        guard decision == .apply, let terminal else { return decision }
        terminal.respondToPermission(approve: approve)
        work.clearAnnouncement(rowID: rowID)
        // 立即刷新一次，让侧栏与 Dock 角标尽快去掉这条等批准。
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in self?.poll() }
        return decision
    }

    func assistantDigest(rowID: String?, turns: Int, completion: @escaping (AssistantDigest?) -> Void) {
        guard let row = rowID.flatMap(sidebarRow) ?? selectedRow else { return completion(nil) }
        transcriptDigest(for: row, turns: turns, completion: completion)
    }
}
