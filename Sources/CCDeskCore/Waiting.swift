import Foundation

/// 停下来等你的种类：该批准、该回答，还是说不准。
/// 只看 agent 自己上报的固定值，不从文字里猜；不认识的一律算 `other` 并照原文显示。
public enum WaitingKind: String, Equatable, Sendable {
    case approval
    case answer
    case other

    /// Claude Code 会话注册表里 `waitingFor` 的固定取值（2.1.357 实测：执行命令、写文件、批准计划都是
    /// `permission prompt`，提问是 `input needed`；`sandbox request` 见于同版本程序，没有触发过）。
    static let claudeValues: [String: WaitingKind] = [
        "permission prompt": .approval,
        "sandbox request": .approval,
        "input needed": .answer,
    ]

    /// - Claude：按固定取值对照。
    /// - 其他 agent（Codex 等）：原因只来自它的批准请求事件（`PermissionRequest`），有原因就是等批准；
    ///   没有原因的是屏幕上看出来的，分不清是批准还是提问。
    public static func of(reason: String?, agent: AgentKind) -> WaitingKind {
        guard let reason, !reason.isEmpty else { return .other }
        if agent == .claude { return claudeValues[reason] ?? .other }
        return .approval
    }

    /// 给人看的具体内容；固定取值（如 `permission prompt`）已经由种类说清楚，不再重复显示。
    public static func detail(reason: String?, agent: AgentKind) -> String? {
        guard let reason, !reason.isEmpty else { return nil }
        return agent == .claude && claudeValues[reason] != nil ? nil : reason
    }

    /// 侧栏、推送里的短说法：「等批准」「等回答」「等处理」。
    public var label: String {
        switch self {
        case .approval: return L("status.waiting")
        case .answer: return L("status.waitingAnswer")
        case .other: return L("status.waitingOther")
        }
    }

    /// 对你说的整句：「等你批准」「等你回答」「等你处理」，有具体内容时接在后面。
    public func sentence(detail: String? = nil) -> String {
        let text: String
        switch self {
        case .approval: text = L("waiting.you.approval")
        case .answer: text = L("waiting.you.answer")
        case .other: text = L("waiting.you.other")
        }
        return detail.map { L("waiting.withDetail", text, $0) } ?? text
    }
}

extension AgentStatus {
    /// 不在等你时为 nil。
    public func waitingKind(agent: AgentKind) -> WaitingKind? {
        guard case .waiting(let reason) = self else { return nil }
        return .of(reason: reason, agent: agent)
    }

    public func waitingDetail(agent: AgentKind) -> String? {
        guard case .waiting(let reason) = self else { return nil }
        return WaitingKind.detail(reason: reason, agent: agent)
    }

    /// 能不能用「批准 / 拒绝」回应。提问时回车会直接选中第一个选项，不能当批准用。
    public func acceptsApproval(agent: AgentKind) -> Bool {
        waitingKind(agent: agent).map { $0 != .answer } ?? false
    }
}

extension AgentSession {
    public var waitingKind: WaitingKind? { status.waitingKind(agent: kind) }
    public var waitingDetail: String? { status.waitingDetail(agent: kind) }
    public var acceptsApproval: Bool { status.acceptsApproval(agent: kind) }
}
