import Foundation

/// 你在 Mac 上开的会话停下来时，在 Slack 里给你自己发一条；你在那个 thread 里回的话送回会话。
/// 这里只有纯逻辑：发什么、你回的是什么意思、哪个 thread 对应哪个终端。收发在 App 层（SlackSessionBridge）。
public enum SlackSession {
    /// 停下来的样子。
    public enum Stop: Equatable, Sendable {
        /// 等批准：`dialog` 是屏幕上批准框的内容；看不到时为 nil（看不到就不能在 Slack 里批准）。
        case approval(dialog: String?)
        /// 提问：问题和选项。
        case question(String?)
        /// 说不准在等什么：屏幕底部的内容。
        case other(String?)
        /// 做完一轮：它最后说的话。
        case finished(String?)
    }

    public static let bodyLimit = 3000

    // MARK: 发出去的内容

    /// 以 🤖 开头：监听靠它认出这是会话发的，不会当成你的话转回去。
    public static func text(name: String, project: String, stop: Stop) -> String {
        let title = project.isEmpty || project == name ? name : "\(project) · \(name)"
        let head: String, how: String
        var body: String?
        switch stop {
        case .approval(let dialog):
            head = L("slack.session.approval", title)
            body = dialog.map(codeBlock) ?? L("slack.session.unseen")
            how = dialog == nil ? L("slack.session.how.unseen") : L("slack.session.how.approval")
        case .question(let question):
            head = L("slack.session.question", title)
            body = question.map { mrkdwn(clip($0)) } ?? L("slack.session.unseen")
            how = L("slack.session.how.reply")
        case .other(let screen):
            head = L("slack.session.other", title)
            body = screen.map(codeBlock) ?? L("slack.session.unseen")
            how = L("slack.session.how.reply")
        case .finished(let words):
            head = L("slack.session.finished", title)
            body = words.map { mrkdwn(clip($0)) }
            how = L("slack.session.how.reply")
        }
        return ["\(SlackListen.agentMark) \(escape(head))", body, "_\(how)_"].compactMap { $0 }.joined(separator: "\n\n")
    }

    static func escape(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }

    static func codeBlock(_ text: String) -> String {
        "```\n" + escape(clip(text).replacingOccurrences(of: "```", with: "'''")) + "\n```"
    }

    static func clip(_ text: String) -> String {
        text.count > bodyLimit ? String(text.prefix(bodyLimit)) + "\n" + L("slack.session.clipped") : text
    }

    /// Markdown 换成 Slack 的写法：加粗、标题、链接；代码块里的不动。
    static func mrkdwn(_ text: String) -> String {
        var inCode = false
        return escape(text).components(separatedBy: "\n").map { line in
            if line.trimmingCharacters(in: .whitespaces).hasPrefix("```") {
                inCode.toggle()
                return "```"
            }
            guard !inCode else { return line }
            var out = line.replacingOccurrences(of: #"^#{1,6}\s+(.+)$"#, with: "**$1**", options: .regularExpression)
            out = out.replacingOccurrences(of: #"\*\*+([^*]+)\*\*+"#, with: "*$1*", options: .regularExpression)
            return out.replacingOccurrences(of: #"\[([^\]]+)\]\((https?://[^)\s]+)\)"#, with: "<$2|$1>", options: .regularExpression)
        }.joined(separator: "\n") + (inCode ? "\n```" : "")
    }

    // MARK: 停下来时的内容

    /// 做完一轮时它最后说的话：最后一条你说的话之后的最后一段文字。
    public static func lastWords(kind: AgentKind, tail: Data) -> String? {
        for entry in TurnDigest.entries(kind: kind, tail: tail).reversed() {
            if case .assistant(let words) = entry { return words }
            if case .user = entry { return nil }
        }
        return nil
    }

    /// Claude 正在问的问题（`AskUserQuestion`，回答之前就写进了会话记录），列成「问题 + 编号选项」。
    public static func question(tail: Data) -> String? {
        for line in TranscriptReader.lines(in: tail).reversed() {
            guard let object = TranscriptReader.jsonObject(line), object["isSidechain"] as? Bool != true,
                  let blocks = (object["message"] as? [String: Any])?["content"] as? [[String: Any]] else { continue }
            // 最后一次工具调用已经有结果了：没有正在问的。
            if blocks.contains(where: { $0["type"] as? String == "tool_result" }) { return nil }
            guard let ask = blocks.last(where: { $0["type"] as? String == "tool_use" }) else { continue }
            guard ask["name"] as? String == "AskUserQuestion",
                  let questions = (ask["input"] as? [String: Any])?["questions"] as? [[String: Any]] else { return nil }
            let text = questions.compactMap { q -> String? in
                guard let title = q["question"] as? String else { return nil }
                let options = (q["options"] as? [[String: Any]] ?? []).enumerated().compactMap { index, option -> String? in
                    guard let label = option["label"] as? String else { return nil }
                    let detail = (option["description"] as? String).flatMap { $0.isEmpty ? nil : L("slack.session.option", $0) } ?? ""
                    return "\(index + 1). \(label)\(detail)"
                }
                return (["**\(title)**"] + options).joined(separator: "\n")
            }.joined(separator: "\n\n")
            return text.isEmpty ? nil : text
        }
        return nil
    }

    /// 屏幕上的批准框：最后一条横线以下、选项以上。画面里没有选项（往上翻着、还没画出来）时为 nil。
    public static func dialog(screen: String) -> String? {
        let lines = screen.components(separatedBy: "\n")
        guard let options = lines.lastIndex(where: {
            $0.range(of: #"^\s*[❯›>]\s*1\.\s"#, options: .regularExpression) != nil
        }) else { return nil }
        let start = lines[..<options].lastIndex { isRule($0, "─") }.map { $0 + 1 } ?? max(0, options - 25)
        let body = lines[start..<options].filter { !isRule($0, "╌") }
        return tidy(Array(body))
    }

    /// 屏幕底部的内容（说不准在等什么时）。
    public static func bottom(screen: String, lines: Int = 25) -> String? {
        tidy(Array(screen.components(separatedBy: "\n").filter { !isRule($0, "─") && !isRule($0, "╌") }.suffix(lines)))
    }

    private static func isRule(_ line: String, _ mark: Character) -> Bool {
        let t = line.trimmingCharacters(in: .whitespaces)
        return t.count >= 20 && t.allSatisfy { $0 == mark }
    }

    private static func tidy(_ lines: [String]) -> String? {
        let text = lines.map { $0.replacingOccurrences(of: #"\s+$"#, with: "", options: .regularExpression) }
            .joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: #"\n{3,}"#, with: "\n\n", options: .regularExpression)
        return text.isEmpty ? nil : text
    }

    // MARK: 你回的话

    public enum Answer: Equatable, Sendable { case approve, deny, words(String) }

    /// 等批准时你回的话：只认消息里写明的固定说法，其余都当作「先不批准，按我说的来」。
    public static func approvalAnswer(_ text: String) -> Answer {
        switch text.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters)).lowercased() {
        case "1", "批准", "同意", "approve", "yes": return .approve
        case "2", "拒绝", "不批准", "deny", "no": return .deny
        default: return .words(text)
        }
    }

    // MARK: thread ↔ 终端

    public static let threadsKey = "slackSessionThreads"

    /// 「频道:thread」→ 终端编号。每个终端只用一个 thread，最多记 100 个（ts 是时间，先丢最旧的）。
    public static func threads(_ all: [String: String], adding thread: String, terminal: UUID) -> [String: String] {
        var out = all
        out[thread] = terminal.uuidString
        let oldest = out.keys.sorted { (ts($0), $0) < (ts($1), $1) }
        for key in oldest.dropLast(100) { out[key] = nil }
        return out
    }

    public static func thread(of terminal: UUID, in all: [String: String]) -> (channel: String, ts: String)? {
        guard let key = all.filter({ $0.value == terminal.uuidString }).keys.max(by: { ts($0) < ts($1) }) else { return nil }
        let parts = key.split(separator: ":")
        return parts.count == 2 ? (String(parts[0]), String(parts[1])) : nil
    }

    private static func ts(_ key: String) -> Double { key.split(separator: ":").last.flatMap { Double($0) } ?? 0 }

    // MARK: 什么时候发

    /// 停下来时你还在电脑前：先记着，你离开以后它还停着才发。做完的只等 10 分钟（更早的你多半看过了）。
    public static let finishedWaits: TimeInterval = 600

    public static func stillStopped(_ kind: StatusEvent.Kind, status: AgentStatus, since: Date, now: Date) -> Bool {
        switch kind {
        case .needsInput: return status.isWaiting
        case .finished: return status == .idle && now.timeIntervalSince(since) < finishedWaits
        }
    }
}
