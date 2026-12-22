import Foundation

/// 本机信息检查：回复里出现本机路径、令牌、密钥这类东西就找出来（机器人对外不能说）。代码块里的也算。
public enum PrivacyCheck {
    private static let patterns: [(String, NSRegularExpression)] = [
        ("本机路径", #"(?:/Users/[^\s'"`)]+|~/[^\s'"`)]+|/private/(?:tmp|var)/[^\s'"`)]+|/var/folders/[^\s'"`)]+)"#),
        ("令牌", #"\b(?:xox[abprs]-[A-Za-z0-9-]{10,}|sk-[A-Za-z0-9_-]{16,}|ghp_[A-Za-z0-9]{20,}|glpat-[A-Za-z0-9_-]{16,}|AKIA[0-9A-Z]{16})\b"#),
        ("密钥", #"-----BEGIN [A-Z ]*PRIVATE KEY-----"#),
        ("令牌", #"(?i)\b(?:token|secret|password|passwd|api[_-]?key)\s*[:=]\s*['"]?[A-Za-z0-9_\-./+=]{12,}"#),
    ].map { ($0.0, try! NSRegularExpression(pattern: $0.1)) }

    /// 找到的第一处：（是什么, 原文片段）。没有返回 nil。
    public static func firstLeak(in reply: String) -> (kind: String, text: String)? {
        let range = NSRange(reply.startIndex..., in: reply)
        for (kind, re) in patterns {
            if let m = re.firstMatch(in: reply, range: range), let r = Range(m.range, in: reply) {
                return (kind, String(reply[r]))
            }
        }
        return nil
    }
}

/// tick 的复查规则（设计 §5.4 第 2、3 道）：进行中 / 在等的单久无动静或过了截止时间，先叫醒机器人一次；
/// 叫醒后过了宽限期还是没动静，转「等你」。纯函数，执行在 `ccdesk bot tick`。
public enum BotTick {
    public enum Action: Equatable, Sendable {
        case nudge(Int64, reason: String)
        case escalate(Int64, question: String)
    }

    /// 多久没动静就叫醒负责的去看进度（4 小时：派单的能定期拿到进度，转给主人或对方）。
    public static let staleAfter: TimeInterval = 4 * 3600
    public static let grace: TimeInterval = 2 * 3600

    public static func plan(items: [BotItem], nudgedAt: (Int64) -> Date?, now: Date,
                            staleAfter: TimeInterval = BotTick.staleAfter,
                            grace: TimeInterval = BotTick.grace) -> [Action] {
        var actions: [Action] = []
        for item in items where item.status == .open || item.status == .waiting {
            let overdue = item.dueAt.map { now > $0 } ?? false
            // 在等、而且说清了等到什么时候（截止时间还没到）：到点再叫，中间不按「没动静」叫。
            // 挂了检查命令的：检查满足会马上叫醒，这里只做每天一次的兜底（防检查命令坏了没人发现）。
            if item.status == .waiting, let due = item.dueAt, due > now { continue }
            let watched = item.status == .waiting && item.links.contains { $0.kind == "check" && $0.state != "met" }
            let limit = watched ? max(staleAfter, 24 * 3600) : staleAfter
            let stale = now.timeIntervalSince(item.touchedAt) > limit
            guard overdue || stale else { continue }
            let why = overdue ? "过了截止时间" : "超过 \(Int(limit / 3600)) 小时没有动静"
            if let nudged = nudgedAt(item.id) {
                if now.timeIntervalSince(nudged) > grace {
                    actions.append(.escalate(item.id, question: "#\(item.id)「\(item.title)」\(why)，叫醒复查后仍没有进展，请看一下"))
                }
            } else {
                actions.append(.nudge(item.id, reason: why))
            }
        }
        return actions
    }
}
