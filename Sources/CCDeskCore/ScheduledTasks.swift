import Foundation

/// 定时任务（设计 §38）：到点在指定目录新开一个 agent 会话，发一句话。CC Desk 只管「什么时候、在哪个目录、用哪个
/// agent、发什么、放行哪些工具」，具体做什么由提示词（和其中用到的技能）决定；会话像别的会话一样出现在侧栏，状态、
/// 通知、手机推送都照常。任务存在 `~/.cc-desk/scheduled-tasks.json`，只在本机。
public struct ScheduledTask: Codable, Equatable, Identifiable, Sendable {
    public enum Schedule: Codable, Equatable, Sendable {
        /// 每天几点（从 0 点起的分钟数）；weekdaysOnly 时只在周一到周五。
        case daily(minutes: Int, weekdaysOnly: Bool)
        /// 每周星期几（Calendar 的 weekday：1 = 周日 … 7 = 周六）几点。
        case weekly(weekday: Int, minutes: Int)
        /// 在每天 from…to（从 0 点起的分钟数）之间每隔 every 分钟一次；weekdaysOnly 时只在周一到周五。
        case interval(every: Int, from: Int, to: Int, weekdaysOnly: Bool)
    }

    public var id: UUID
    public var name: String
    public var enabled: Bool
    public var schedule: Schedule
    /// 会话的工作目录（可以写 `~`）；不存在时运行前自动建。
    public var directory: String
    public var agent: AgentKind
    /// 发给 agent 的第一句话，可以用 `{{date}}` 之类的占位（见 `ScheduledTasks.render`）。
    public var prompt: String
    /// 免确认的工具（只对 Claude 有效，传给 `--settings` 的 `permissions.allow`）；其余工具后台运行时自动拒绝。
    public var allowedTools: [String]
    /// 用哪个模型（只对 Claude：`opus` / `sonnet` / `haiku` 或完整模型名，传给 `--model`）；nil 跟 Claude 自己的设置。
    /// 每几分钟跑一次的巡检用便宜的模型能省很多额度。
    public var model: String?
    /// 这些 App（bundle id）有新的系统通知时也运行一轮（只在任务的时间范围内）：CC Desk 直接看 macOS 的通知记录，
    /// 不用大模型；通知内容一起交给 agent。nil / 空 = 不看通知。
    public var notifyApps: [String]?
    /// 已经看过的最后一条通知送来的时间（通知记录里的原值）；nil = 还没开始看（开始时从最新的往后看，不处理以前的）。
    public var lastNotification: TimeInterval?
    /// 额外的环境变量。
    public var environment: [String: String]
    /// 最近一次按时运行的是哪一天（`yyyyMMdd`；按间隔的任务是那一个时段 `yyyyMMddHHmm`）。
    public var lastRun: String?
    /// 每次都在同一个会话里接着做（nil = 按间隔的默认是，其余默认否）：会话空闲时把提示词发进去，忙时跳过这一次。
    public var reuseSession: Bool?
    /// 复用的那个会话（终端 id）。
    public var session: String?

    public init(id: UUID = UUID(), name: String, enabled: Bool = false, schedule: Schedule, directory: String,
                agent: AgentKind = .claude, prompt: String, allowedTools: [String] = [], environment: [String: String] = [:],
                lastRun: String? = nil, reuseSession: Bool? = nil, session: String? = nil, model: String? = nil,
                notifyApps: [String]? = nil) {
        self.model = model
        self.notifyApps = notifyApps
        self.id = id
        self.name = name
        self.enabled = enabled
        self.schedule = schedule
        self.directory = directory
        self.agent = agent
        self.prompt = prompt
        self.allowedTools = allowedTools
        self.environment = environment
        self.lastRun = lastRun
        self.reuseSession = reuseSession
        self.session = session
    }

    /// 是否在同一个会话里接着做（按间隔的任务默认是：每几分钟开一个新会话会把侧栏塞满）。
    public var reusesSession: Bool {
        if let reuseSession { return reuseSession }
        if case .interval = schedule { return true }
        return false
    }

    /// 展开 `~` 后的工作目录。
    public var expandedDirectory: String { (directory as NSString).expandingTildeInPath }
}

public enum ScheduledTasks {
    // MARK: 到点

    static func isWorkday(_ date: Date, calendar: Calendar) -> Bool {
        let weekday = calendar.component(.weekday, from: date)
        return weekday != 1 && weekday != 7
    }

    static func slot(_ day: Date, minutes: Int, calendar: Calendar) -> Date {
        calendar.startOfDay(for: day).addingTimeInterval(TimeInterval(minutes * 60))
    }

    /// 一次运行：替哪一天（0 点，用来替换提示词里的日期）、记成哪个时段（`lastRun`）。
    public struct Run: Equatable, Sendable {
        public let day: Date
        public let key: String
    }

    /// 现在该替哪一天运行这个任务（nil = 不用）。
    /// - 每天：今天到点且还没跑过 → 今天；今天还没到点、上一个该跑的日子错过了（App 没开 / 电脑睡着）→ 补那一天，
    ///   只往回找 3 天。
    /// - 每周：最近一个已到点的那天（7 天内）还没跑过 → 它。
    /// - 按间隔：今天的时间段内，当前这个时段（from + k × every）还没跑过 → 它；不补错过的时段。
    /// 从没跑过（刚建好 / 刚打开）时不补过去的，等下一次到点。
    public static func due(_ task: ScheduledTask, now: Date, calendar: Calendar = .current) -> Run? {
        guard task.enabled else { return nil }
        let today = calendar.startOfDay(for: now)
        if case .interval(let every, let from, let to, let weekdaysOnly) = task.schedule {
            guard every > 0, !weekdaysOnly || isWorkday(today, calendar: calendar) else { return nil }
            let c = calendar.dateComponents([.hour, .minute], from: now)
            let minute = (c.hour ?? 0) * 60 + (c.minute ?? 0)
            guard minute >= from, minute <= to else { return nil }
            let slotMinute = from + (minute - from) / every * every
            let key = Activity.dayKey(today, calendar: calendar) + String(format: "%02d%02d", slotMinute / 60, slotMinute % 60)
            return task.lastRun == key ? nil : Run(day: today, key: key)
        }
        return dueDay(task, now: now, today: today, calendar: calendar)
            .map { Run(day: $0, key: Activity.dayKey($0, calendar: calendar)) }
    }

    /// 现在是不是在任务的时间范围里（通知触发用）：按间隔的在时间段内（只在工作日的看是不是工作日），每天的看是不是工作日，
    /// 每周的不限。
    public static func isActive(_ task: ScheduledTask, now: Date, calendar: Calendar = .current) -> Bool {
        guard task.enabled else { return false }
        let workday = isWorkday(calendar.startOfDay(for: now), calendar: calendar)
        switch task.schedule {
        case .interval(_, let from, let to, let weekdaysOnly):
            let c = calendar.dateComponents([.hour, .minute], from: now)
            let minute = (c.hour ?? 0) * 60 + (c.minute ?? 0)
            return (!weekdaysOnly || workday) && minute >= from && minute <= to
        case .daily(_, let weekdaysOnly):
            return !weekdaysOnly || workday
        case .weekly:
            return true
        }
    }

    /// 被新通知叫醒的这一轮的提示词：任务的提示词（替换好占位）后面附上这些通知；提示词里有 `{{notifications}}` 就放在那儿。
    public static func notificationPrompt(_ prompt: String, _ notices: [SystemNotification], appName: (String) -> String,
                                          calendar: Calendar = .current) -> String {
        let lines = notices.map { n -> String in
            let c = calendar.dateComponents([.hour, .minute], from: n.date)
            let head = [n.title, n.subtitle].filter { !$0.isEmpty }.joined(separator: " · ")
            let body = n.body.count > 300 ? String(n.body.prefix(300)) + "…" : n.body
            return String(format: "- %02d:%02d ", c.hour ?? 0, c.minute ?? 0) + "[\(appName(n.app))] " + head
                + (body.isEmpty ? "" : "：" + body.replacingOccurrences(of: "\n", with: " "))
        }
        let block = L("tasks.trigger.header") + "\n" + lines.joined(separator: "\n")
        if prompt.contains("{{notifications}}") { return prompt.replacingOccurrences(of: "{{notifications}}", with: block) }
        return prompt + "\n\n" + block
    }

    static func dueDay(_ task: ScheduledTask, now: Date, today: Date, calendar: Calendar) -> Date? {
        switch task.schedule {
        case .daily(let minutes, let weekdaysOnly):
            let eligible = { (day: Date) in !weekdaysOnly || isWorkday(day, calendar: calendar) }
            if eligible(today), now >= slot(today, minutes: minutes, calendar: calendar) {
                return task.lastRun == Activity.dayKey(today, calendar: calendar) ? nil : today
            }
            guard let last = task.lastRun else { return nil }
            for back in 1...3 {
                guard let day = calendar.date(byAdding: .day, value: -back, to: today), eligible(day) else { continue }
                return Activity.dayKey(day, calendar: calendar) > last ? day : nil
            }
            return nil
        case .weekly(let weekday, let minutes):
            for back in 0...6 {
                guard let day = calendar.date(byAdding: .day, value: -back, to: today),
                      calendar.component(.weekday, from: day) == weekday else { continue }
                guard now >= slot(day, minutes: minutes, calendar: calendar) else { return nil }
                let key = Activity.dayKey(day, calendar: calendar)
                if task.lastRun == key { return nil }
                if task.lastRun == nil, back > 0 { return nil }
                return day
            }
            return nil
        case .interval:
            return nil
        }
    }

    // MARK: 提示词

    /// 提示词里可以用的占位（都按要运行的那一天算）。
    public static let placeholders = ["{{date}}", "{{date_label}}", "{{day}}", "{{month}}", "{{week_start}}", "{{prev_workday}}",
                                      "{{notifications}}"]

    /// 替换占位：`{{date}}` 2026-10-28、`{{date_label}}` 2026-10-28（周三）、`{{day}}` 20261028、`{{month}}` 2026-10、
    /// `{{week_start}}` 那一周的周一、`{{prev_workday}}` 上一个工作日；`{{notifications}}` 只在被通知叫醒时有内容，其余时候去掉。
    public static func render(_ prompt: String, day: Date, calendar: Calendar = .current) -> String {
        let iso = { (d: Date) -> String in
            let c = calendar.dateComponents([.year, .month, .day], from: d)
            return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
        }
        let date = iso(day)
        let weekday = calendar.component(.weekday, from: day)
        let weekStart = calendar.date(byAdding: .day, value: -((weekday + 5) % 7), to: day) ?? day
        var prev = calendar.date(byAdding: .day, value: -1, to: day) ?? day
        while !isWorkday(prev, calendar: calendar) { prev = calendar.date(byAdding: .day, value: -1, to: prev) ?? prev }
        return prompt
            .replacingOccurrences(of: "{{notifications}}", with: "")
            .replacingOccurrences(of: "{{date_label}}", with: Activity.dateLabel(day, calendar: calendar))
            .replacingOccurrences(of: "{{date}}", with: date)
            .replacingOccurrences(of: "{{day}}", with: Activity.dayKey(day, calendar: calendar))
            .replacingOccurrences(of: "{{month}}", with: String(date.prefix(7)))
            .replacingOccurrences(of: "{{week_start}}", with: iso(weekStart))
            .replacingOccurrences(of: "{{prev_workday}}", with: iso(prev))
    }

    /// 补跑过去的日子：在一个会话里按日期从早到晚依次做（每一天的提示词各自替换好日期），做完一天再做下一天。
    public static func backfillPrompt(_ task: ScheduledTask, days: [Date], calendar: Calendar = .current) -> String {
        guard days.count > 1, let first = days.first else {
            return render(task.prompt, day: days.first ?? Date(), calendar: calendar)
        }
        let steps = days.enumerated().map { i, day in "\(i + 1). \(render(task.prompt, day: day, calendar: calendar))" }
        return L("tasks.backfill.intro", days.count, Activity.dateLabel(first, calendar: calendar),
                 Activity.dateLabel(days.last ?? first, calendar: calendar)) + " " + steps.joined(separator: " ")
    }

    // MARK: 启动命令

    /// 在会话里执行的命令：`PATH` 里加上 `ccdesk` 所在目录、`CC_DESK_TASK` 设成任务名（写收件箱时作来源）、设好其余
    /// 环境变量，再启动 agent（带第一句话；Claude 另用 `--settings` 带上免确认的工具和全屏显示，放在提示词后面）。
    /// 环境变量名不合法的跳过。
    public static func command(for task: ScheduledTask, prompt: String, binDirectory: String = "$HOME/.cc-desk/bin") -> String? {
        // Claude 的全屏显示合进下面这一个 `--settings`（同一个参数写两次只认一个，权限会丢）。
        guard let launcher = task.agent == .claude ? ClaudeAdapter(fullscreen: false) : AgentAdapters.adapter(for: task.agent)
        else { return nil }
        var parts = ["PATH=\"\(binDirectory):$PATH\"", "CC_DESK_TASK=\(ShellQuote.quote(task.name))"]
        for (key, value) in task.environment.sorted(by: { $0.key < $1.key }) where isEnvironmentName(key) && key != "CC_DESK_TASK" {
            parts.append("\(key)=\(ShellQuote.quote(value))")
        }
        var command = launcher.launchCommand(prompt: prompt)
        if task.agent == .claude, let model = modelName(task) { command += " --model " + ShellQuote.quote(model) }
        if task.agent == .claude, let settings = permissionSettings(task.allowedTools, fullscreen: true) {
            command += " --settings " + ShellQuote.quote(settings)
        }
        return (parts + [command]).joined(separator: " ")
    }

    static func modelName(_ task: ScheduledTask) -> String? {
        guard let model = task.model?.trimmingCharacters(in: .whitespaces), !model.isEmpty else { return nil }
        return model
    }

    /// 免确认的工具写成 Claude 的设置 JSON（`permissions.allow`）。不用 `--allowedTools`：它按空格拆分，
    /// `Bash(git log:*)` 这种带空格的规则会被拆坏。`Write(…)` 规则 Claude 不认（文件规则只看 Edit），换成 `Edit(…)`。
    /// fullscreen：一起写上 `tui: fullscreen`（交互式会话用，见 ClaudeAdapter）。
    static func permissionSettings(_ tools: [String], fullscreen: Bool = false) -> String? {
        var allow: [String] = []
        for tool in tools {
            var rule = tool.trimmingCharacters(in: .whitespaces)
            if rule.hasPrefix("Write(") { rule = "Edit(" + rule.dropFirst("Write(".count) }
            if !rule.isEmpty, !allow.contains(rule) { allow.append(rule) }
        }
        var object: [String: Any] = [:]
        if !allow.isEmpty { object["permissions"] = ["allow": allow] }
        if fullscreen { object["tui"] = "fullscreen" }
        guard !object.isEmpty,
              let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
        else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    // MARK: 后台运行（Claude）

    /// Claude 的任务在后台用 `claude -p` 跑（无人值守模式）：不开交互式会话，不会卡在「信任这个文件夹吗」之类的确认上；
    /// 免确认列表以外要确认的操作自动拒绝（`--permission-prompts none`），不会停下来等人。其他 agent 仍开会话跑。
    public static func runsInBackground(_ task: ScheduledTask) -> Bool { task.agent == .claude }

    /// 后台这一次是开新会话（指定 id，写收件箱时带上，之后可以接着做），还是接着某个会话做（`--resume`）。
    public enum BackgroundSession: Equatable, Sendable {
        case new(String)
        case resume(String)

        public var id: String {
            switch self {
            case .new(let id), .resume(let id): return id
            }
        }
    }

    /// `claude` 的参数：提示词、会话、JSON 输出（拿最后的回答和会话 id）、不等人确认、免确认的工具。
    public static func backgroundArguments(for task: ScheduledTask, prompt: String, session: BackgroundSession) -> [String] {
        var args = ["-p", prompt]
        switch session {
        case .new(let id): args += ["--session-id", id]
        case .resume(let id): args += ["--resume", id]
        }
        args += ["--output-format", "json", "--permission-prompts", "none"]
        if let model = modelName(task) { args += ["--model", model] }
        if let settings = permissionSettings(task.allowedTools) { args += ["--settings", settings] }
        return args
    }

    /// 后台运行的环境变量：在 App 的环境上，PATH 换成登录 shell 的（前面加上 `ccdesk` 所在目录），再加任务名、任务 id、
    /// 会话 id（`ccdesk inbox add` 自动带上，之后能接着这个会话处理你的回复）和任务自己的环境变量。去掉终端 id（不在终端里）。
    public static func backgroundEnvironment(for task: ScheduledTask, sessionID: String, base: [String: String],
                                             binDirectory: String, searchPath: String?) -> [String: String] {
        var env = base
        env["CC_DESK_TERMINAL_ID"] = nil
        let path = searchPath ?? base["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"
        env["PATH"] = binDirectory + ":" + path
        for (key, value) in task.environment where isEnvironmentName(key) { env[key] = value }
        env["CC_DESK_TASK"] = task.name
        env["CC_DESK_TASK_ID"] = task.id.uuidString
        env["CC_DESK_SESSION_ID"] = sessionID
        return env
    }

    /// `claude -p --output-format json` 的结果：最后的回答、会话 id、是否出错。
    public struct BackgroundResult: Equatable, Sendable {
        public var text: String?
        public var sessionID: String?
        public var isError: Bool

        /// 解析输出（可能前面混了别的行，取最后一个能解析的 JSON 对象）；不是 JSON 时 nil。
        public static func parse(_ output: String) -> BackgroundResult? {
            for line in output.split(whereSeparator: \.isNewline).reversed() {
                guard line.first == "{", let data = line.data(using: .utf8),
                      let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
                return BackgroundResult(text: object["result"] as? String, sessionID: object["session_id"] as? String,
                                        isError: (object["is_error"] as? Bool) ?? false)
            }
            return nil
        }
    }

    /// 「免确认的工具」输入框的内容拆成一条条规则：空格、逗号、换行分隔，括号里的不拆（`Bash(git log:*)` 是一条）。
    public static func toolList(from text: String) -> [String] {
        var rules: [String] = []
        var current = ""
        var depth = 0
        for ch in text {
            if ch == "(" { depth += 1 }
            if ch == ")" { depth = max(0, depth - 1) }
            if depth == 0, ch == " " || ch == "," || ch == "\n" || ch == "\t" {
                if !current.isEmpty { rules.append(current) }
                current = ""
            } else {
                current.append(ch)
            }
        }
        if !current.isEmpty { rules.append(current) }
        return rules
    }

    static func isEnvironmentName(_ name: String) -> Bool {
        guard let first = name.unicodeScalars.first, first == "_" || (first.isASCII && first.properties.isAlphabetic) else {
            return false
        }
        return name.unicodeScalars.allSatisfy { $0 == "_" || ($0.isASCII && ($0.properties.isAlphabetic || ("0"..."9").contains($0))) }
    }

    // MARK: 模板

    /// 内置模板：不依赖任何别的软件，结果写成当前目录下的 Markdown 文件。新建时复制一份，用户可以随意改。
    public static var templates: [ScheduledTask] {
        let tools = ["Bash(ccdesk:*)", "Read(./**)", "Edit(./**)"]
        let base = "~/Documents/CC Desk/"
        return [
            ScheduledTask(name: L("tasks.template.daily.name"), schedule: .daily(minutes: 18 * 60 + 30, weekdaysOnly: true),
                          directory: base + L("tasks.template.daily.folder"), prompt: L("tasks.template.daily.prompt"),
                          allowedTools: tools),
            ScheduledTask(name: L("tasks.template.weekly.name"), schedule: .weekly(weekday: 6, minutes: 18 * 60 + 45),
                          directory: base + L("tasks.template.weekly.folder"), prompt: L("tasks.template.weekly.prompt"),
                          allowedTools: tools),
            ScheduledTask(name: L("tasks.template.standup.name"), schedule: .daily(minutes: 9 * 60 + 15, weekdaysOnly: true),
                          directory: base + L("tasks.template.standup.folder"), prompt: L("tasks.template.standup.prompt"),
                          allowedTools: tools),
        ]
    }

    // MARK: 存储

    public static let defaultStore = URL(fileURLWithPath: NSHomeDirectory())
        .appendingPathComponent(".cc-desk/scheduled-tasks.json")

    public static func load(from url: URL = defaultStore) -> [ScheduledTask] {
        guard let data = try? Data(contentsOf: url) else { return [] }
        return (try? JSONDecoder().decode([ScheduledTask].self, from: data)) ?? []
    }

    public static func save(_ tasks: [ScheduledTask], to url: URL = defaultStore) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try encoder.encode(tasks).write(to: url, options: .atomic)
    }
}
