import Foundation

/// 活动记录（设计 §38）：某一天在各 agent 会话里做了什么——用户消息与每轮结论、改动的文件、本人的 git 提交、当天产出的文档，
/// 疑似密钥已打码。CC Desk 用 `ccdesk activity` 命令（`CCDesk --activity`）对外提供，谁需要谁来取：定时任务、技能、
/// 语音助手都可以用。这里是纯规则：从记录里取哪些行、怎么精简、哪些文件算产出的文档、怎么排版；读文件与 git 在 App 层。
public enum Activity {
    /// `yyyyMMdd`（本地时间）。
    public static func dayKey(_ date: Date, calendar: Calendar = .current) -> String {
        let c = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d%02d%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }

    /// from 到 to 的每一天（含两端，从早到晚），最多 `limit` 天；from 晚于 to 时为空。
    public static func days(from: Date, to: Date, limit: Int = 62, calendar: Calendar = .current) -> [Date] {
        var day = calendar.startOfDay(for: from)
        let end = calendar.startOfDay(for: to)
        var out: [Date] = []
        while day <= end, out.count < limit {
            out.append(day)
            guard let next = calendar.date(byAdding: .day, value: 1, to: day) else { break }
            day = next
        }
        return out
    }

    /// 备份里的记录要不要算进来（设计 §33）：原文件还在时不要（内容相同，免得算两遍）；原文件变短时留下的旧版本
    /// （`<名字>.<yyyyMMdd-HHmmss>.jsonl`）也不要。
    public static func usesArchivedCopy(name: String, originalExists: Bool) -> Bool {
        guard !originalExists else { return false }
        let stem = (name as NSString).deletingPathExtension
        let suffix = (stem as NSString).pathExtension
        let isKeptVersion = suffix.count == 15 && suffix.dropFirst(8).first == "-"
            && suffix.replacingOccurrences(of: "-", with: "").allSatisfy(\.isNumber)
        return !isKeptVersion
    }

    // MARK: 记录

    /// 一天（本地时间）的时间范围。
    public static func dayInterval(_ day: Date, calendar: Calendar = .current) -> DateInterval {
        let start = calendar.startOfDay(for: day)
        return DateInterval(start: start, end: calendar.date(byAdding: .day, value: 1, to: start) ?? start.addingTimeInterval(86400))
    }

    /// 范围内各 UTC 日期的时间戳前缀（`"timestamp":"2026-10-27T`），用来在解析 JSON 前快速跳过别的日子的行。
    static func timestampNeedles(_ range: DateInterval) -> [Data] {
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(identifier: "UTC") ?? .current
        var out: [Data] = []
        var day = utc.startOfDay(for: range.start)
        while day < range.end {
            let c = utc.dateComponents([.year, .month, .day], from: day)
            let text = String(format: "\"timestamp\":\"%04d-%02d-%02dT", c.year ?? 0, c.month ?? 0, c.day ?? 0)
            out.append(Data(text.utf8))
            day = utc.date(byAdding: .day, value: 1, to: day) ?? range.end
        }
        return out
    }

    /// 记录里落在范围内的条目（用户消息、助手文字、改动的文件；命令和工具输出不要）。
    public static func entries(kind: AgentKind, data: Data, range: DateInterval) -> [DigestEntry] {
        let needles = timestampNeedles(range)
        var out: [DigestEntry] = []
        for line in data.split(separator: UInt8(ascii: "\n")) {
            guard needles.contains(where: { line.range(of: $0) != nil }),
                  let obj = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
                  let time = (obj["timestamp"] as? String).flatMap(AgentTranscriptReader.parseISODate),
                  range.contains(time), time < range.end else { continue }
            let entries: [DigestEntry]
            switch kind {
            case .claude: entries = queuedPrompt(obj).map { [.user($0)] } ?? TurnDigest.claude(obj)
            case .codex: entries = TurnDigest.codex(obj)
            case .pi, .opencode: entries = TurnDigest.pi(obj)
            case .other: entries = []
            }
            out += entries.filter {
                switch $0 {
                case .user, .assistant, .edit: return true
                case .command, .tool, .output: return false
                }
            }
        }
        return out
    }

    /// Claude 在助手忙时收到的用户消息不是 `user` 行，而是 `{"type":"attachment","attachment":{"type":"queued_command",
    /// "prompt":…,"origin":{"kind":"human"}}}`；只认用户本人发的（会话之间互发的不算）。
    static func queuedPrompt(_ obj: [String: Any]) -> String? {
        guard obj["type"] as? String == "attachment", let a = obj["attachment"] as? [String: Any],
              a["type"] as? String == "queued_command",
              (a["origin"] as? [String: Any])?["kind"] as? String == "human",
              let prompt = (a["prompt"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !prompt.isEmpty, !prompt.hasPrefix("<") else { return nil }
        return prompt
    }

    /// 改动的文件（记录里的「改动文件」，也用来判断会话实际在哪个仓库干活）。
    public static func editedPaths(_ entries: [DigestEntry]) -> [String] {
        var out: [String] = []
        for case .edit(let path) in entries where !path.isEmpty && !out.contains(path) { out.append(path) }
        return out
    }

    /// 精简成记录行：每条用户消息，加上每轮助手的最后一段文字（结论；中间的「我先看看…」不要），最后列出改动的文件。
    public static func condense(_ entries: [DigestEntry], userLimit: Int = 600, replyLimit: Int = 1500,
                                fileLimit: Int = 20) -> [String] {
        var lines: [String] = []
        var pendingReply: String?
        var files: [String] = []
        func flush() {
            if let reply = pendingReply { lines.append("- Agent：" + oneLine(reply, replyLimit)) }
            pendingReply = nil
        }
        for entry in entries {
            switch entry {
            case .user(let text):
                flush()
                // 「[Image #3]」这类截图占位不要（截图本身不进记录）。
                let cleaned = text.replacingOccurrences(of: #"\[Image #\d+\]"#, with: "", options: .regularExpression)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !cleaned.isEmpty { lines.append("- 用户：" + oneLine(cleaned, userLimit)) }
            case .assistant(let text):
                if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { pendingReply = text }
            case .edit(let path):
                if !files.contains(path) { files.append(path) }
            case .command, .tool, .output:
                break
            }
        }
        flush()
        if !files.isEmpty {
            let shown = files.prefix(fileLimit).joined(separator: "、")
            lines.append("- 改动文件：" + shown + (files.count > fileLimit ? " 等 \(files.count) 个" : ""))
        }
        return lines
    }

    static func oneLine(_ text: String, _ limit: Int) -> String {
        let collapsed = text.replacingOccurrences(of: "\r", with: "")
            .split(separator: "\n", omittingEmptySubsequences: true)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .joined(separator: " ⏎ ")
        return collapsed.count > limit ? String(collapsed.prefix(limit)) + "…" : collapsed
    }

    /// 一个会话在当天的记录。
    public struct Session: Codable, Equatable, Sendable {
        public let kind: AgentKind
        public let title: String
        public let cwd: String
        public let lines: [String]

        public init(kind: AgentKind, title: String, cwd: String, lines: [String]) {
            self.kind = kind
            self.title = title
            self.cwd = cwd
            self.lines = lines
        }
    }

    /// 一个项目：根目录、显示名、当天的会话、本人的提交（`<短 hash> <标题>`）与当天产出的文档。
    public struct Project: Codable, Equatable, Sendable {
        public let root: String
        public let name: String
        public var sessions: [Session]
        public var commits: [String]
        public var documents: [Document]

        public init(root: String, name: String, sessions: [Session] = [], commits: [String] = [],
                    documents: [Document] = []) {
            self.root = root
            self.name = name
            self.sessions = sessions
            self.commits = commits
            self.documents = documents
        }
    }

    /// 当天产出的一个文档（会话写过、或在回复里提到且当天改过的文档类文件）。
    public struct Document: Codable, Equatable, Sendable {
        public let path: String
        public let size: Int64

        public init(path: String, size: Int64) {
            self.path = path
            self.size = size
        }
    }

    /// 文件的基本信息（测试里注入）。
    public struct FileInfo: Equatable, Sendable {
        public let isFile: Bool
        public let modified: Date
        public let size: Int64

        public init(isFile: Bool, modified: Date, size: Int64) {
            self.isFile = isFile
            self.modified = modified
            self.size = size
        }
    }

    static let documentSizeLimit: Int64 = 50 * 1024 * 1024
    static let skippedDirectories: Set<String> = [
        "node_modules", "DerivedData", "__pycache__", "venv", "site-packages", "Pods", "target", "build", "dist",
    ]
    static let screenshotWords = ["screenshot", "screen shot", "截屏", "截图", "屏幕快照"]
    /// 常见的非交付文件（依赖清单、许可证、变更记录之类），按文件名前缀排除。
    static let boilerplatePrefixes = ["requirements", "license", "licence", "changelog", "cmakelists", "robots", "notice", "authors"]

    /// 值得列进记录的文档：文档类扩展名（报告、网页、PDF、表格、图片…，见 `TouchedFiles.isDocument`），不在临时目录 /
    /// 各 agent 与 CC Desk 自己的目录 / 隐藏目录 / 构建与依赖目录里，名字不像截图，不超过 50MB。
    public static func isWorthListing(_ path: String, home: String = NSHomeDirectory()) -> Bool {
        guard path.hasPrefix("/"), TouchedFiles.isDocument(path) else { return false }
        let tempRoots = ["/tmp/", "/private/tmp/", "/private/var/folders/", "/var/folders/"]
        let ownRoots = ["/Library/", "/.cc-desk/", "/.claude/", "/.codex/", "/.pi/", "/.Trash/"].map { home + $0 }
        if (tempRoots + ownRoots).contains(where: { path.hasPrefix($0) }) { return false }
        let components = path.split(separator: "/").dropLast()
        if components.contains(where: { $0.hasPrefix(".") || skippedDirectories.contains(String($0)) }) { return false }
        let name = (path as NSString).lastPathComponent.lowercased()
        if boilerplatePrefixes.contains(where: { name.hasPrefix($0) }) { return false }
        return !screenshotWords.contains { name.contains($0) }
    }

    /// 一个会话当天产出的文档：它写过的文件和回复里提到的文件中，值得列出、确实存在、当天（或之后）改过的。
    public static func documents(edited: [String], mentioned: [String], since: Date,
                                 info: (String) -> FileInfo?) -> [Document] {
        var out: [Document] = []
        for path in edited + mentioned where !out.contains(where: { $0.path == path }) && isWorthListing(path) {
            guard let i = info(path), i.isFile, i.modified >= since, i.size <= documentSizeLimit else { continue }
            out.append(Document(path: path, size: i.size))
        }
        return out
    }

    /// 回复里提到的文件路径（相对路径按会话的工作目录解析）。
    public static func mentionedPaths(_ entries: [DigestEntry], cwd: String,
                                      isFile: (String) -> Bool = MentionedFiles.isRegularFile) -> [String] {
        var out: [String] = []
        for case .assistant(let text) in entries {
            for path in MentionedFiles.paths(in: text, base: cwd, isFile: isFile) where !out.contains(path) { out.append(path) }
        }
        return out
    }

    /// 一天的活动记录（Markdown）：按项目分组，每个会话最多 `sessionLimit` 字（超出时保留最近的部分），总长不超过 `maxChars`。
    /// 输出前统一打码疑似密钥。
    public static func render(day: Date, projects: [Project], sessionLimit: Int = 8000,
                                   maxChars: Int = 80000, calendar: Calendar = .current) -> String {
        var out = "# 活动记录 \(dateLabel(day, calendar: calendar))\n\n"
        out += "> 由 CC Desk 生成：当天各 agent 会话里的用户消息与每轮结论、改动的文件、本人当天的 git 提交，以及当天产出的文档。"
        out += "已去掉工具输出和文件内容，疑似密钥已打码。\n"
        if projects.isEmpty { out += "\n（当天没有会话和提交。）\n" }
        for project in projects {
            var block = "\n## 项目：\(project.name)（\(tilde(project.root))）\n"
            for session in project.sessions {
                block += "\n### 会话：\(session.title)（\(session.kind.displayName)）\n"
                block += clipLines(session.lines, limit: sessionLimit).joined(separator: "\n") + "\n"
            }
            if !project.commits.isEmpty {
                block += "\n### 本人的 git 提交\n" + project.commits.map { "- " + $0 }.joined(separator: "\n") + "\n"
            }
            if !project.documents.isEmpty {
                block += "\n### 当天产出的文档\n" + project.documents.prefix(20).map {
                    "- \($0.path)（\(ByteCountFormatter.string(fromByteCount: $0.size, countStyle: .file))）"
                }.joined(separator: "\n") + "\n"
            }
            if out.count + block.count > maxChars {
                out += "\n（超出长度上限，后面的项目省略。）\n"
                break
            }
            out += block
        }
        return redact(out)
    }

    /// 一段日子的简要活动记录：每天有哪些会话（只列标题），以及每个项目本人的提交。
    public static func renderBrief(days: [(day: Date, projects: [Project])], maxChars: Int = 60000,
                                    calendar: Calendar = .current) -> String {
        guard let first = days.first?.day, let last = days.last?.day else { return "" }
        var out = "# 活动记录 \(dateLabel(first, calendar: calendar)) – \(dateLabel(last, calendar: calendar))\n\n"
        out += "> 由 CC Desk 生成：每天的会话标题和本人的 git 提交（简要版；某一天的详细内容用 `ccdesk activity --date <日期>`）。\n"
        for (day, projects) in days {
            var block = "\n## \(dateLabel(day, calendar: calendar))\n"
            if projects.isEmpty { block += "（没有会话和提交）\n" }
            for project in projects {
                let titles = project.sessions.map { "\($0.title)（\($0.kind.displayName)）" }
                block += "- \(project.name)：" + (titles.isEmpty ? "无会话" : titles.joined(separator: "；"))
                if !project.commits.isEmpty { block += "；提交 \(project.commits.count) 个：" + project.commits.joined(separator: "；") }
                block += "\n"
            }
            if out.count + block.count > maxChars {
                out += "\n（超出长度上限，后面的日子省略。）\n"
                break
            }
            out += block
        }
        return redact(out)
    }

    /// 超出上限时保留最后的部分（最近的几轮），开头注明省略了多少条。
    static func clipLines(_ lines: [String], limit: Int) -> [String] {
        var kept: [String] = []
        var total = 0
        for line in lines.reversed() {
            if total + line.count + 1 > limit { break }
            kept.append(line)
            total += line.count + 1
        }
        let dropped = lines.count - kept.count
        return (dropped > 0 ? ["- （较早的 \(dropped) 条省略）"] : []) + kept.reversed()
    }

    /// `2026-10-28（周三）`。
    public static func dateLabel(_ day: Date, calendar: Calendar = .current) -> String {
        let c = calendar.dateComponents([.year, .month, .day, .weekday], from: day)
        let names = ["日", "一", "二", "三", "四", "五", "六"]
        let weekday = names[((c.weekday ?? 1) - 1 + 7) % 7]
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0) + "（周\(weekday)）"
    }

    static func tilde(_ path: String) -> String {
        let home = NSHomeDirectory()
        return path.hasPrefix(home) ? "~" + path.dropFirst(home.count) : path
    }

    /// `git log` 输出（`%h %s` 每行一个）→ 提交列表。
    public static func commits(fromGitLog output: String) -> [String] {
        output.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    // MARK: 打码

    private static let secretPatterns: [(NSRegularExpression, String)] = {
        let rules: [(String, String)] = [
            (#"\b(sk|rk|pk)-[A-Za-z0-9_\-]{16,}"#, "$1-***"),
            (#"\bgh[pousr]_[A-Za-z0-9]{20,}"#, "gh*_***"),
            (#"\bgithub_pat_[A-Za-z0-9_]{20,}"#, "github_pat_***"),
            (#"\bxox[abprs]-[A-Za-z0-9\-]{10,}"#, "xox*-***"),
            (#"\bAKIA[0-9A-Z]{16}\b"#, "AKIA***"),
            (#"\beyJ[A-Za-z0-9_\-]{10,}\.[A-Za-z0-9_\-]{10,}\.[A-Za-z0-9_\-]{10,}"#, "<jwt ***>"),
            (#"(?i)\b(Bearer)\s+[A-Za-z0-9._~+/=\-]{16,}"#, "$1 ***"),
            (#"(?i)\b(password|passwd|pwd|token|secret|api[_\-]?key|access[_\-]?key)(\s*[:=]\s*)["']?[^\s"'，,；;]{4,}"#, "$1$2***"),
        ]
        return rules.compactMap { pattern, template in
            (try? NSRegularExpression(pattern: pattern)).map { ($0, template) }
        }
    }()

    /// 把疑似密钥（API key、token、JWT、`password=…` 之类）换成 `***`。只是兜底：用活动记录的人仍应避免写出凭据。
    public static func redact(_ text: String) -> String {
        var out = text
        for (regex, template) in secretPatterns {
            out = regex.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..., in: out), withTemplate: template)
        }
        return out
    }

    /// 逐个字段打码（给 JSON 输出用：对整段 JSON 文本做替换可能弄坏转义）。
    public static func redacted(_ projects: [Project]) -> [Project] {
        projects.map { project in
            var p = project
            p.sessions = project.sessions.map {
                Session(kind: $0.kind, title: redact($0.title), cwd: $0.cwd, lines: $0.lines.map(redact))
            }
            p.commits = project.commits.map(redact)
            return p
        }
    }

    // MARK: 不包含的目录

    /// 这个路径在不在「不包含的目录」里（按目录边界前缀匹配，如私人项目）。
    public static func isExcluded(_ path: String, by excluded: [String]) -> Bool {
        excluded.contains { prefix in
            let p = prefix.hasSuffix("/") ? String(prefix.dropLast()) : prefix
            return !p.isEmpty && (path == p || path.hasPrefix(p + "/"))
        }
    }

    /// 「空格、逗号或换行分隔」的文本 → 列表（设置页的输入框）。
    public static func list(from text: String) -> [String] {
        text.split(whereSeparator: { $0 == "\n" || $0 == " " || $0 == "," }).map(String.init).filter { !$0.isEmpty }
    }
}
