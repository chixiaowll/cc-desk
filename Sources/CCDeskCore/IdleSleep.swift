import Foundation

/// 空闲休眠：内嵌终端里的 Claude 空闲太久、又不在眼前时，让它正常退出（SIGTERM，对话记录已经写在磁盘上），
/// 侧栏这一行保留并显示「休眠」，点开时在原终端里 `claude --resume` 接上。常驻进程一多会占掉好几 GB 内存，
/// 而 Claude 的提示缓存最多保留 1 小时，空闲超过 1 小时再接上并不会多花 token。
///
/// 只判断，不动手：App 层把会话、屏幕、对话记录的事实交进来，这里决定能不能睡。
public enum IdleSleep {
    public static let defaultsKey = "idleSleepMinutes"
    /// 默认 2 小时：按使用记录，间隔超过 2 小时才回来的约占 7%，内存省下的与更短的阈值差不多。
    public static let defaultMinutes = 120
    /// 设置里可选的时长（分钟），0 为不休眠。最短 1 小时：不到 1 小时就睡会白白丢掉还有效的提示缓存。
    public static let choices = [0, 60, 120, 240, 480]

    public static func minutes(_ defaults: UserDefaults = .standard) -> Int {
        guard defaults.object(forKey: defaultsKey) != nil else { return defaultMinutes }
        let value = defaults.integer(forKey: defaultsKey)
        return choices.contains(value) ? value : defaultMinutes
    }

    /// 会话本身是否可以睡：内嵌终端里的 Claude、空闲（没有后台任务）、不在眼前、没被标成常驻、也不是定时任务要复用的终端。
    /// 空闲多久另外看 `idleLongEnough`。
    public static func eligible(_ session: AgentSession, visible: Bool, keepAwake: Bool, reservedByTask: Bool) -> Bool {
        guard case .embedded = session.host, session.kind == .claude,
              session.status == .idle, !session.backgroundWork, session.pid != nil, session.sessionID != nil else { return false }
        return !visible && !keepAwake && !reservedByTask
    }

    /// 空闲够久了没有：从对话里最后一条真正的消息、和你最后一次看着它（显示在眼前）两者里取较晚的算起。
    /// 不用注册表的状态时间：Claude 在缓存过期前会做一次「空闲压缩」，会把它刷新掉。两个都不知道时不睡。
    public static func idleLongEnough(lastMessage: Date?, lastSeen: Date?, now: Date, threshold: TimeInterval) -> Bool {
        guard threshold > 0, let since = [lastMessage, lastSeen].compactMap({ $0 }).max() else { return false }
        return now.timeIntervalSince(since) >= threshold
    }

    /// 对话记录末尾里最后一条真正的消息（你说的话、Claude 的回复、工具结果、子 agent 的进展）的时间。
    /// 不算压缩写进去的摘要和边界、meta 条目，以及恢复会话时写的各种元数据。
    public static func lastMessageTime(transcriptTail: String) -> Date? {
        for line in transcriptTail.split(separator: "\n").reversed() {
            guard line.contains("\"timestamp\""), line.contains("\"type\":\"user\"") || line.contains("\"type\":\"assistant\""),
                  let data = line.data(using: .utf8),
                  let entry = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let type = entry["type"] as? String, type == "user" || type == "assistant",
                  entry["isMeta"] as? Bool != true, entry["isCompactSummary"] as? Bool != true,
                  !isLocalCommand(entry),
                  let at = (entry["timestamp"] as? String).flatMap(parseTimestamp) else { continue }
            return at
        }
        return nil
    }

    /// 屏幕底部（Claude 的输入框和状态栏）是否允许睡：输入框里没有没发出去的字、没有还在跑的子 agent 或后台命令。
    /// 认不出来的一律当作不能睡。
    public static func screenAllowsSleep(_ screen: String) -> Bool {
        let lines = screen.split(separator: "\n", omittingEmptySubsequences: false).map {
            $0.trimmingCharacters(in: .whitespaces)
        }
        // 输入框：以「❯」开头的那一行（取最后一个，上面的是历史消息），后面不能有字（App 层已把灰色的建议文字去掉）。
        guard let index = lines.lastIndex(where: { $0.hasPrefix("❯") }) else { return false }
        guard lines[index].dropFirst().trimmingCharacters(in: .whitespaces).isEmpty else { return false }
        // 还在跑的东西，只看输入框上方几行（转圈的那一行）到底栏：token 计数（子 agent / 回复中）、可中断提示、后台任务标记。
        // 不看更上面的对话内容，免得「ran 2 shell commands」这类历史记录被当成后台任务。
        for line in lines[max(0, index - 6)...] {
            if line.contains("esc to interrupt") { return false }
            if line.contains("tokens"), line.contains("↓") || line.contains("↑") { return false }
            if line.contains("⧉") || line.range(of: #"\d+ (background|shell)"#, options: .regularExpression) != nil { return false }
        }
        return true
    }

    /// 对话记录的末尾里是否有还在生效的定时（`/loop` 的 ScheduleWakeup、CronCreate）：睡了它们就停了。
    /// ScheduleWakeup 最长一小时后叫醒，最近一次不是停止、且在 `wakeupWindow` 之内就算还在循环；
    /// CronCreate 之后没有 CronDelete 就算还在。
    public static func hasLiveSchedule(transcriptTail: String, now: Date, wakeupWindow: TimeInterval = 70 * 60) -> Bool {
        var lastWakeup: (at: Date?, stop: Bool)?
        var crons = 0
        for line in transcriptTail.split(separator: "\n") where line.contains("\"tool_use\"") {
            guard let data = line.data(using: .utf8),
                  let entry = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let message = entry["message"] as? [String: Any],
                  let content = message["content"] as? [[String: Any]] else { continue }
            let at = (entry["timestamp"] as? String).flatMap(parseTimestamp)
            for item in content where item["type"] as? String == "tool_use" {
                switch item["name"] as? String {
                case "ScheduleWakeup":
                    let stop = (item["input"] as? [String: Any])?["stop"] as? Bool ?? false
                    lastWakeup = (at, stop)
                case "CronCreate": crons += 1
                case "CronDelete": crons = max(0, crons - 1)
                default: break
                }
            }
        }
        if crons > 0 { return true }
        guard let wakeup = lastWakeup, !wakeup.stop else { return false }
        guard let at = wakeup.at else { return true }
        return now.timeIntervalSince(at) < wakeupWindow
    }

    /// 读对话记录文件的末尾（默认 512 KB），从第一个完整行开始。
    public static func transcriptTail(at url: URL, bytes: Int = 512 * 1024) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let size = try? handle.seekToEnd() else { return nil }
        let start = size > UInt64(bytes) ? size - UInt64(bytes) : 0
        try? handle.seek(toOffset: start)
        guard let data = try? handle.readToEnd() else { return nil }
        var text = String(decoding: data, as: UTF8.self)
        if start > 0, let newline = text.firstIndex(of: "\n") { text = String(text[text.index(after: newline)...]) }
        return text
    }

    /// 某个 Claude 会话的对话记录文件。
    public static func transcriptURL(sessionID: String, root: URL = TranscriptIndex.defaultRoot,
                                     fileManager: FileManager = .default) -> URL? {
        guard !sessionID.isEmpty, !sessionID.contains("/") else { return nil }
        let dirs = (try? fileManager.contentsOfDirectory(atPath: root.path)) ?? []
        return dirs.lazy.map { root.appendingPathComponent($0).appendingPathComponent(sessionID + ".jsonl") }
            .first { fileManager.fileExists(atPath: $0.path) }
    }

    /// 本地斜杠命令（`/exit`、`/model` 之类）和它们的输出：不是对话，不算活动。
    private static func isLocalCommand(_ entry: [String: Any]) -> Bool {
        guard let text = (entry["message"] as? [String: Any])?["content"] as? String else { return false }
        return text.hasPrefix("<command-name>") || text.hasPrefix("<local-command-")
    }

    private static func parseTimestamp(_ text: String) -> Date? {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f.date(from: text) ?? ISO8601DateFormatter().date(from: text)
    }
}

/// 休眠中的终端：终端 id → 休眠前的会话。存在 UserDefaults 里，App 重启后这些行仍显示「休眠」而不是普通终端。
public struct AsleepSession: Codable, Equatable, Sendable {
    public let sessionID: String
    public let kind: AgentKind
    public let at: Date
    /// 休眠前对话里最后一条真正消息的时间：侧栏的时间和「最近活跃」按它算，休眠本身不算活动。
    public var lastActive: Date?

    public init(sessionID: String, kind: AgentKind, at: Date, lastActive: Date? = nil) {
        self.sessionID = sessionID
        self.kind = kind
        self.at = at
        self.lastActive = lastActive
    }

    /// 侧栏显示用的时间。
    public var shownAt: Date { lastActive ?? at }
}

public enum AsleepStore {
    public static let defaultsKey = "asleepTerminals"

    public static func load(_ defaults: UserDefaults = .standard) -> [UUID: AsleepSession] {
        guard let data = defaults.data(forKey: defaultsKey),
              let raw = try? JSONDecoder().decode([String: AsleepSession].self, from: data) else { return [:] }
        return Dictionary(uniqueKeysWithValues: raw.compactMap { key, value in UUID(uuidString: key).map { ($0, value) } })
    }

    public static func save(_ sessions: [UUID: AsleepSession], _ defaults: UserDefaults = .standard) {
        let raw = Dictionary(uniqueKeysWithValues: sessions.map { ($0.key.uuidString, $0.value) })
        if let data = try? JSONEncoder().encode(raw) { defaults.set(data, forKey: defaultsKey) }
    }
}
