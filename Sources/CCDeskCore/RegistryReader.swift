import Foundation

/// `~/.claude/sessions/<pid>.json` 中的一条记录。格式无公开文档，解析必须宽松。
public struct RegistryEntry: Equatable, Sendable {
    public let pid: Int32
    public let sessionID: String
    public let cwd: String
    public let name: String?
    public let nameIsDerived: Bool
    public var status: AgentStatus
    public let statusUpdatedAt: Date
    public let entrypoint: String?
    /// 注册表里的原始 status 字符串（缺失时为 nil）。
    public let rawStatus: String?
    /// 这一轮已结束、在等用户，但仍有后台任务在跑（Claude Code 的 `"shell"`：「1 shell still running」）。
    /// 此时 status 为 `.idle`。
    public var backgroundWork: Bool

    public init(pid: Int32, sessionID: String, cwd: String, name: String?, nameIsDerived: Bool,
                status: AgentStatus, statusUpdatedAt: Date, entrypoint: String?,
                rawStatus: String? = nil, backgroundWork: Bool = false) {
        self.pid = pid
        self.sessionID = sessionID
        self.cwd = cwd
        self.name = name
        self.nameIsDerived = nameIsDerived
        self.status = status
        self.statusUpdatedAt = statusUpdatedAt
        self.entrypoint = entrypoint
        self.rawStatus = rawStatus
        self.backgroundWork = backgroundWork
    }

    /// 原始 status 是否是已知取值（未知 / 缺失时由 `RegistryStatusMemory` 兜底）。
    public var hasKnownStatus: Bool { RegistryReader.status(raw: rawStatus, waitingFor: nil) != nil }
}

public enum RegistryReader {
    public static let defaultDirectory = URL(fileURLWithPath: NSHomeDirectory())
        .appendingPathComponent(".claude/sessions", isDirectory: true)

    public static func parse(_ data: Data) -> RegistryEntry? {
        guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        return entry(obj)
    }

    /// 一组登记（同一目录下的所有文件）→ 会话。Claude Code 的「后台任务」：前台交互进程把对话停放到后台后，
    /// 自己的登记带 `parkedJobId`、状态停在停放那一刻不再更新；真正跑这段对话的是 `kind: "bg"`、`jobId` 相同的
    /// 后台进程（由 Claude 的守护进程托管，前台终端只是显示它）。这时会话的状态、会话 id、名字取自后台那条，
    /// 进程与终端仍是前台那个（侧栏对应用户看到的终端）。后台登记本身不单独成行。
    public static func entries(_ objects: [[String: Any]]) -> [RegistryEntry] {
        var jobs: [String: [String: Any]] = [:]
        for obj in objects where obj["kind"] as? String == "bg" {
            if let job = obj["jobId"] as? String, !job.isEmpty { jobs[job] = obj }
        }
        return objects.compactMap { obj in
            guard let job = obj["parkedJobId"] as? String, let bg = jobs[job] else { return entry(obj) }
            var merged = obj
            for key in ["sessionId", "status", "waitingFor", "statusUpdatedAt", "updatedAt", "name", "nameSource"] {
                merged[key] = bg[key]
            }
            return entry(merged)
        }
    }

    static func entry(_ obj: [String: Any], allowBackground: Bool = false) -> RegistryEntry? {
        guard let pid = (obj["pid"] as? NSNumber)?.int32Value,
              let sessionID = obj["sessionId"] as? String, !sessionID.isEmpty,
              let cwd = obj["cwd"] as? String, !cwd.isEmpty
        else { return nil }
        if let kind = obj["kind"] as? String, kind != "interactive", !(allowBackground && kind == "bg") { return nil }
        if (obj["spare"] as? Bool) == true { return nil }

        let raw = obj["status"] as? String
        let mapped = status(raw: raw, waitingFor: obj["waitingFor"] as? String)

        let millis = ["statusUpdatedAt", "updatedAt", "startedAt"]
            .lazy
            .compactMap { (obj[$0] as? NSNumber)?.doubleValue }
            .first
        let statusUpdatedAt = millis.map { Date(timeIntervalSince1970: $0 / 1000) } ?? .distantPast

        return RegistryEntry(
            pid: pid,
            sessionID: sessionID,
            cwd: cwd,
            name: obj["name"] as? String,
            nameIsDerived: (obj["nameSource"] as? String) == "derived",
            status: mapped?.status ?? .unknown,
            statusUpdatedAt: statusUpdatedAt,
            entrypoint: obj["entrypoint"] as? String,
            rawStatus: raw,
            backgroundWork: mapped?.background ?? false
        )
    }

    /// 原始 status → 状态；未知 / 缺失返回 nil。
    /// `"shell"`：Claude 这一轮的回复已结束，但后台 shell 仍在跑——按「处理中」算（任务还没真正做完），
    /// 带上「后台任务」标记；后台任务结束、变为空闲时才算完成一轮（发完成通知 / 推送、标未读）。
    public static func status(raw: String?, waitingFor: String?) -> (status: AgentStatus, background: Bool)? {
        switch raw {
        case "busy": return (.working, false)
        case "idle": return (.idle, false)
        case "shell": return (.working, true)
        case "waiting": return (.waiting(waitingFor), false)
        default: return nil
        }
    }

    public static func readAll(directory: URL = defaultDirectory) -> [RegistryEntry] {
        readAllWithJobs(directory: directory).entries
    }

    /// 会话，以及登记里的后台任务（停放关系与各后台任务）。
    public static func readAllWithJobs(directory: URL = defaultDirectory) -> (entries: [RegistryEntry], jobs: ClaudeBackgroundJobs) {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        let objects = files
            .filter { $0.pathExtension == "json" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
            .compactMap { url in
                (try? Data(contentsOf: url)).flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] }
            }
        return (entries(objects), jobs(objects))
    }

    /// 登记里的后台任务：每个后台任务的会话 id → (任务 id, 进程)，以及停放关系（前台原会话 id → 后台任务会话 id）。
    public static func jobs(_ objects: [[String: Any]]) -> ClaudeBackgroundJobs {
        var result = ClaudeBackgroundJobs()
        var sessionByJob: [String: String] = [:]
        for obj in objects where obj["kind"] as? String == "bg" {
            guard let job = obj["jobId"] as? String, !job.isEmpty, let sid = obj["sessionId"] as? String, !sid.isEmpty,
                  let pid = (obj["pid"] as? NSNumber)?.int32Value else { continue }
            result.bySession[sid] = .init(jobID: job, pid: pid, entry: entry(obj, allowBackground: true))
            sessionByJob[job] = sid
        }
        for obj in objects {
            guard let job = obj["parkedJobId"] as? String, let original = obj["sessionId"] as? String,
                  let target = sessionByJob[job], original != target else { continue }
            result.parked[original] = target
        }
        return result
    }
}

/// 注册表出现未知 status（Claude Code 新增的取值）或缺失 status 时的兜底：沿用该会话上一次已知的状态，
/// 而不是跳到「未知」。Claude 会话没有屏幕检测 / hook 兜底，而上一次的状态通常仍然成立（新取值多半是
/// 现有状态的细分，如 "shell" 之于空闲）。例外：上一次是「等批准」时降为「处理中」——不能让一个已离开的
/// 批准请求继续亮着（通知上的批准按钮会向终端发回车）。从没见过已知状态的会话仍为 `.unknown`。
/// 只在一个线程上使用（App 在主线程，每次轮询后 `resolve`）。
public struct RegistryStatusMemory: Sendable {
    private var last: [String: (status: AgentStatus, background: Bool)] = [:]

    public init() {}

    private static func key(_ entry: RegistryEntry) -> String { "\(entry.pid):\(entry.sessionID)" }

    /// 补全本轮记录的状态，并忘掉已消失的会话。
    public mutating func resolve(_ entries: [RegistryEntry]) -> [RegistryEntry] {
        var next: [String: (status: AgentStatus, background: Bool)] = [:]
        let resolved = entries.map { entry -> RegistryEntry in
            let key = Self.key(entry)
            var out = entry
            if entry.hasKnownStatus {
                next[key] = (entry.status, entry.backgroundWork)
            } else if let previous = last[key] {
                out.status = previous.status.isWaiting ? .working : previous.status
                out.backgroundWork = previous.status.isWaiting ? false : previous.background
                next[key] = (out.status, out.backgroundWork)
            }
            return out
        }
        last = next
        return resolved
    }
}

/// Claude Code 的后台任务（`kind: "bg"` 的登记）。
public struct ClaudeBackgroundJobs: Equatable, Sendable {
    public struct Job: Equatable, Sendable {
        public let jobID: String
        public let pid: Int32
        /// 后台任务自己的登记（状态、名字、目录）；比较时不看它。
        public let entry: RegistryEntry?
        public init(jobID: String, pid: Int32, entry: RegistryEntry? = nil) {
            self.jobID = jobID
            self.pid = pid
            self.entry = entry
        }

        public static func == (a: Job, b: Job) -> Bool { a.jobID == b.jobID && a.pid == b.pid }
    }

    /// 后台任务的会话 id → 任务。
    public var bySession: [String: Job] = [:]
    /// 前台原会话 id → 停放到的后台任务会话 id。
    public var parked: [String: String] = [:]

    public init(bySession: [String: Job] = [:], parked: [String: String] = [:]) {
        self.bySession = bySession
        self.parked = parked
    }
}

/// 恢复 Claude 会话时用哪条命令（设计 §4.1）：被停放过的会话（前台进程把对话交给了后台任务）后半段只在后台任务的会话里，
/// 按原会话 id `--resume` 会回到停放之前、看起来像丢了一大段。
/// - 先按记下的停放关系换成后台任务的会话（可连续停放，最多跟 5 层）；
/// - 那个后台任务还活着：`claude attach <任务 id>` 把它接到这个终端（不另起一个进程抢同一个会话）；
/// - 已结束：`claude --resume <后台任务的会话 id>`（停放之后的内容只在这里；开头可能是停放前对话的摘要而非全文）。
public enum ClaudeResume {
    public static func target(sessionID: String, aliases: [String: String]) -> String {
        var current = sessionID
        var hops = 0
        while let next = aliases[current], next != current, hops < 5 {
            current = next
            hops += 1
        }
        return current
    }

    public static func command(sessionID: String, aliases: [String: String],
                               liveJobs: [String: ClaudeBackgroundJobs.Job]) -> (command: String, sessionID: String) {
        let target = target(sessionID: sessionID, aliases: aliases)
        if let job = liveJobs[target] { return ("claude attach \(ShellQuote.quote(job.jobID))", target) }
        return (ClaudeAdapter().resumeCommand(sessionID: target), target)
    }
}

/// `claude attach <任务 id>`：把后台任务接到某个终端里显示的客户端进程。它自己不登记会话，
/// 侧栏这一行按它接的后台任务显示（状态、会话 id、名字取自后台任务的登记，进程用 attach 客户端，对应这个终端）。
public enum ClaudeAttachClients {
    /// 命令行是 `claude attach <id>`（可执行名为 claude / claude.exe）时返回 id。
    public static func jobID(argv: [String]) -> String? {
        guard argv.count >= 3 else { return nil }
        let exe = (argv[0] as NSString).lastPathComponent
        guard exe == "claude" || exe == "claude.exe", argv[1] == "attach", !argv[2].hasPrefix("-") else { return nil }
        return argv[2]
    }

    /// 进程表里 attach 客户端（有 tty 的）→ 合成的会话登记；对不上活着的后台任务的不算。
    public static func entries(processes: ProcessTable, jobs: [String: ClaudeBackgroundJobs.Job]) -> [RegistryEntry] {
        let byJob = Dictionary(jobs.values.map { ($0.jobID, $0) }, uniquingKeysWith: { a, _ in a })
        return processes.byPID.values.sorted { $0.pid < $1.pid }.compactMap { p in
            guard p.tty != nil, let id = jobID(argv: p.argv),
                  let job = byJob[id] ?? byJob.first(where: { $0.key.hasPrefix(id) || id.hasPrefix($0.key) })?.value,
                  let bg = job.entry else { return nil }
            return RegistryEntry(pid: p.pid, sessionID: bg.sessionID, cwd: bg.cwd, name: bg.name, nameIsDerived: bg.nameIsDerived,
                                 status: bg.status, statusUpdatedAt: bg.statusUpdatedAt, entrypoint: bg.entrypoint,
                                 rawStatus: bg.rawStatus, backgroundWork: bg.backgroundWork)
        }
    }
}

/// 侧栏里的后台任务（设计 §34）：还活着、但没有接在任何终端里（既不是停放它的前台进程，也没有 attach 客户端）的
/// Claude 后台任务，各成一行，宿主为 `.background`。CC Desk 自己的助手目录里的不列。
public enum BackgroundJobSessions {
    public static func sessions(jobs: [String: ClaudeBackgroundJobs.Job], existing: [AgentSession],
                                internalDirectory: String = SessionBuilder.internalDirectory) -> [AgentSession] {
        let shown = Set(existing.compactMap(\.sessionID))
        return jobs.keys.sorted().compactMap { sid in
            guard !shown.contains(sid), let job = jobs[sid], let entry = job.entry,
                  !SessionBuilder.isInternal(cwd: entry.cwd, internalDirectory: internalDirectory) else { return nil }
            return AgentSession(id: "claude-job:\(job.jobID)", kind: .claude, sessionID: sid, pid: job.pid, tty: nil,
                                cwd: entry.cwd, name: entry.name ?? "", nameIsDerived: entry.nameIsDerived,
                                host: .background(jobID: job.jobID), status: entry.status,
                                statusChangedAt: entry.statusUpdatedAt, backgroundWork: entry.backgroundWork)
        }
    }
}
