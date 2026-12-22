import Foundation

/// 承诺检查：机器人不对人做承诺（「稍后 / 回头 / 等…再 / 我会」）。回复里出现这类说法就标一张「做了承诺」给主人看。
/// 只认第一人称往后做事的说法；引号里的转述、系统行为、否定句不算。
public enum CommitmentCheck {
    /// 时间 / 条件 + 往后做的动作。
    private static let patterns: [NSRegularExpression] = [
        #"(稍后|晚点|晚些|待会儿?|回头|之后|随后|明天|明早|下午|晚上|今晚|下次|下一轮|到点后?|发布后|上线后|有结果后?|出结果后?)(我|这边)?(会|再|继续|就|来)?(补|查|看|跟进|更新|通知|同步|确认|处理|复查|回复|汇报|提醒|发|推|检查|核对)"#,
        #"等[^，。！？\n]{1,24}(后|了|之后|以后)?(我|这边)?(再|就|会)(补|查|看|跟进|更新|通知|同步|确认|处理|复查|回复|汇报|提醒|发|推|检查|核对)"#,
        #"(我|这边)(会|将|再)(持续|继续)?(跟进|关注|盯着|盯一下|留意|复查)"#,
        #"[^，。！？\n]{1,16}(后|之后|以后)(我|这边)(会|再|就)(补|查|看|跟进|更新|通知|同步|确认|处理|复查|回复|汇报|提醒|发|推|检查|核对)"#,
        #"(持续|继续)(跟进|关注|盯着)"#,
        #"(稍后|晚点|晚些|待会儿?|等会儿?|回头|改天)(我|这边)(会|再|就|来)"#,
        #"(我|这边)(会|来)(把|给|帮)|我帮你"#,
        #"(有|一有)(新)?(进展|结果|消息|变化)(了)?(我|这边)?(会|再|就|第一时间)"#,
        #"\d+\s*(分钟|小时|天)(后|之后|以后)(我|这边)?(会|再|就)?(补|查|看|跟进|更新|通知|同步|确认|处理|复查|回复|汇报|提醒|发|推|检查|核对)"#,
    ].map { try! NSRegularExpression(pattern: $0) }

    /// 否定、假设、转述别人的说法：命中这些的句子不算。
    private static let exclusions: [NSRegularExpression] = [
        #"(不会|不用|无需|不需要|没必要|不必|不再)"#,
        #"没(有)?(再)?(回头|去|再)"#,
        #"(如果|若|假如)[^，。]{0,12}(需要|要)"#,
        #"(你|您|你们|大家)(可以|可|稍后|回头)"#,
        #"(托管|系统|平台|后台|脚本|机器人|群里)[^，。]{0,12}(会|将)"#,
    ].map { try! NSRegularExpression(pattern: $0) }

    /// 引号、书名号里的是转述或标题（「15 分钟后会复查」是在汇报往群里写了什么；《…周三发布》是文章标题），不看。
    private static let quoted = try! NSRegularExpression(pattern: #"「[^」]*」|『[^』]*』|《[^》]*》|“[^”]*”|"[^"\n]*""#)

    /// 找出回复里第一句像承诺的话；没有返回 nil。代码块、引用行、引号里的话不看。
    public static func firstCommitment(in reply: String) -> String? {
        var inCode = false
        var lines: [String] = []
        for line in reply.components(separatedBy: "\n") {
            if line.trimmingCharacters(in: .whitespaces).hasPrefix("```") { inCode.toggle(); continue }
            if inCode || line.trimmingCharacters(in: .whitespaces).hasPrefix(">") { continue }
            lines.append(line)
        }
        let joined = lines.joined(separator: "\n")
        let text = quoted.stringByReplacingMatches(in: joined, range: NSRange(joined.startIndex..., in: joined), withTemplate: "“”")
        let sentences = text.components(separatedBy: CharacterSet(charactersIn: "。！？!?\n；;"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        for sentence in sentences {
            let range = NSRange(sentence.startIndex..., in: sentence)
            guard patterns.contains(where: { $0.firstMatch(in: sentence, range: range) != nil }) else { continue }
            if exclusions.contains(where: { $0.firstMatch(in: sentence, range: range) != nil }) { continue }
            return sentence
        }
        return nil
    }
}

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
