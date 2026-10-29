import AppKit
import CCDeskCore

/// Claude 的定时任务在后台跑（设计 §38）：`claude -p`，不开交互式会话，不会卡在信任文件夹、等批准之类的确认上。
/// 复用会话的任务（按间隔的默认）是一个常驻的会话：每一轮、你在收件箱里对它写的条目说的话，都接着这同一个会话做
/// （`--resume`），它记得处理过什么，每轮只看新的；那个会话找不到了就新开一个并记下。不复用的每轮开一个新会话，
/// 你的话接着写那一条的会话做。同一个会话同时只跑一个：到点时它还在忙就跳过这一轮，你的话排在后面。它的回答回到收件箱的对话里。
/// 每次的结果追加到 `~/.cc-desk/task-logs/<任务 id>.log`；一轮出错（含超时）往收件箱写一条「需要你」。
extension TaskScheduler {
    struct BackgroundJob {
        var prompt: String
        var session: ScheduledTasks.BackgroundSession
        var reason: String
        /// 做完往收件箱写一条「做完了」（附最后的回答）；按间隔的任务不写，免得每几分钟一条。
        var reportsResult: Bool
        /// 你在收件箱里对这一条说的话（nil 是一轮）：跑完把回答交回这一条的对话。
        var itemID: String?
    }

    enum HandOff {
        case started, queued
    }

    struct BackgroundOutcome {
        var session: String
        var status: Int32?
        var output: String
        var errors: String
        var failure: String?
        var duration: TimeInterval
    }

    static let backgroundTimeout: TimeInterval = 30 * 60
    static let logDirectory = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".cc-desk/task-logs", isDirectory: true)

    static func logURL(_ task: UUID) -> URL { logDirectory.appendingPathComponent("\(task.uuidString).log") }

    /// 到点 / 立即运行 / 补跑的一轮：复用会话的接着它的常驻会话做，否则开一个新会话。
    func runRound(_ task: ScheduledTask, prompt: String, reason: String) {
        var interval = false
        if case .interval = task.schedule { interval = true }
        runInBackground(task, BackgroundJob(prompt: prompt, session: Self.roundSession(task), reason: reason,
                                            reportsResult: !interval, itemID: nil))
    }

    /// 复用会话的任务的常驻会话（还没有就新开一个）；不复用的每轮新开。
    static func roundSession(_ task: ScheduledTask) -> ScheduledTasks.BackgroundSession {
        if task.reusesSession, let id = task.session, UUID(uuidString: id) != nil { return .resume(id) }
        return .new(UUID().uuidString)
    }

    /// 这一条是后台任务写的、能把你的处理交给它。
    func canHandOff(_ item: InboxItem) -> Bool {
        backgroundTask(for: item) != nil
    }

    /// 把你对这一条说的话交给写它的后台任务：接着排查它的那个会话做（找不到那个会话就新开一个）。nil：不是后台任务写的。
    func handOff(_ item: InboxItem, message: String) -> HandOff? {
        guard let task = backgroundTask(for: item) else { return nil }
        // 常驻会话的任务都交给那一个会话（它记得这一条）；否则接着写这一条的会话。
        let sessionID = task.reusesSession ? (task.session ?? item.sessionID) : item.sessionID
        let session: ScheduledTasks.BackgroundSession = sessionID.map { .resume($0) } ?? .new(UUID().uuidString)
        let busy = activeSessions.contains(session.id)
        runInBackground(task, BackgroundJob(prompt: message, session: session, reason: "inbox \(item.id)",
                                            reportsResult: false, itemID: item.id))
        return busy ? .queued : .started
    }

    private func backgroundTask(for item: InboxItem) -> ScheduledTask? {
        guard let id = item.taskID.flatMap(UUID.init(uuidString:)),
              let task = tasks.first(where: { $0.id == id }), ScheduledTasks.runsInBackground(task) else { return nil }
        return task
    }

    func runInBackground(_ task: ScheduledTask, _ job: BackgroundJob) {
        if job.itemID == nil {
            guard running[task.id] == nil, !activeSessions.contains(job.session.id) else {
                AssistantDiag.log("tasks: \"\(task.name)\" skipped (\(job.reason)): still running")
                return
            }
            running[task.id] = Date()
            lastLaunch[task.id] = Date()
            lastError[task.id] = nil
        } else if activeSessions.contains(job.session.id) {
            pending[job.session.id, default: []].append(job)
            AssistantDiag.log("tasks: \"\(task.name)\" session busy, queued (\(job.reason))")
            return
        }
        activeSessions.insert(job.session.id)
        AssistantDiag.log("tasks: running \"\(task.name)\" in the background (\(job.reason)) session=\(job.session.id)")
        let directory = URL(fileURLWithPath: task.expandedDirectory, isDirectory: true)
        let base = ProcessInfo.processInfo.environment
        let bin = CLICommand.binDirectory.path
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let outcome = Self.execute(task, job, directory: directory, base: base, bin: bin)
            DispatchQueue.main.async { self?.finished(task, job, outcome) }
        }
    }

    /// 在后台线程上跑完一次。接着某个会话做却失败了（会话不在了…），换新会话再试一次。
    private static func execute(_ task: ScheduledTask, _ job: BackgroundJob, directory: URL, base: [String: String],
                                bin: String) -> BackgroundOutcome {
        let started = Date()
        guard let claude = AssistantClient.shared.claudeExecutable() else {
            return BackgroundOutcome(session: job.session.id, status: nil, output: "", errors: "",
                                     failure: L("tasks.error.agent", task.agent.displayName), duration: 0)
        }
        func attempt(_ session: ScheduledTasks.BackgroundSession) -> BackgroundOutcome {
            let env = ScheduledTasks.backgroundEnvironment(for: task, sessionID: session.id, base: base, binDirectory: bin,
                                                           searchPath: claude.searchPath)
            let args = ScheduledTasks.backgroundArguments(for: task, prompt: job.prompt, session: session)
            switch ProcessRunner.capture(claude.path, args, environment: env, cwd: directory, timeout: backgroundTimeout,
                                         maxOutputBytes: 4_000_000) {
            case .exited(let out):
                return BackgroundOutcome(session: session.id, status: out.status, output: out.stdout, errors: out.stderr,
                                         failure: nil, duration: Date().timeIntervalSince(started))
            case .failed(let message):
                return BackgroundOutcome(session: session.id, status: nil, output: "", errors: "", failure: message,
                                         duration: Date().timeIntervalSince(started))
            case .timedOut:
                return BackgroundOutcome(session: session.id, status: nil, output: "", errors: "",
                                         failure: L("tasks.error.timeout", Int(backgroundTimeout / 60)),
                                         duration: Date().timeIntervalSince(started))
            }
        }
        let first = attempt(job.session)
        if case .resume = job.session, first.status != 0, first.failure == nil {
            return attempt(.new(UUID().uuidString))
        }
        return first
    }

    private func finished(_ task: ScheduledTask, _ job: BackgroundJob, _ outcome: BackgroundOutcome) {
        activeSessions.remove(job.session.id)
        if job.itemID == nil { running[task.id] = nil }
        // 常驻会话换了（原来的找不到，新开了一个）：记下新的。
        if let current = tasks.first(where: { $0.id == task.id }), current.reusesSession, outcome.status == 0,
           current.session != outcome.session, job.itemID == nil || current.session == job.session.id || current.session == nil {
            setBackgroundSession(task.id, outcome.session)
        }
        let result = ScheduledTasks.BackgroundResult.parse(outcome.output)
        Self.appendLog(task, job, outcome, result)
        let failed = outcome.failure != nil || outcome.status != 0 || result?.isError == true
        AssistantDiag.log("tasks: \"\(task.name)\" finished in \(Int(outcome.duration))s status=\(outcome.status.map(String.init) ?? "-") error=\(failed)")
        let detail = outcome.failure
            ?? (result?.text).flatMap { $0.isEmpty ? nil : $0 }
            ?? String(outcome.errors.suffix(1500)).trimmingCharacters(in: .whitespacesAndNewlines)
        if let itemID = job.itemID {
            model?.inbox.agentReplied(itemID, text: failed ? detail : (result?.text ?? ""), failed: failed)
        } else if failed {
            fail(task, L("tasks.error.run", outcome.status.map { Int($0) } ?? -1, detail))
        } else {
            lastResult[task.id] = result?.text.map(Self.firstLine)
            if job.reportsResult {
                model?.inbox.add(InboxItem(id: "task:\(task.id.uuidString):\(outcome.session)", source: L("tasks.inbox.source"),
                                           status: .done, title: L("tasks.inbox.finished", task.name),
                                           body: String((result?.text ?? "").prefix(4000)), taskID: task.id.uuidString,
                                           sessionID: result?.sessionID ?? outcome.session))
            }
        }
        if pendingNotices[task.id] != nil { scheduleNoticeRun(task.id, after: 2) }
        if var queue = pending[job.session.id], !queue.isEmpty {
            let next = queue.removeFirst()
            pending[job.session.id] = queue.isEmpty ? nil : queue
            if let current = tasks.first(where: { $0.id == task.id }) { runInBackground(current, next) }
        }
    }

    private static func firstLine(_ text: String) -> String {
        let line = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        return line.count > 120 ? String(line.prefix(120)) + "…" : line
    }

    /// 追加一段到任务的日志（超过 1 MB 时只留后面 512 KB）。
    private static func appendLog(_ task: ScheduledTask, _ job: BackgroundJob, _ outcome: BackgroundOutcome,
                                  _ result: ScheduledTasks.BackgroundResult?) {
        let url = logURL(task.id)
        try? FileManager.default.createDirectory(at: logDirectory, withIntermediateDirectories: true)
        var text = "── \(Date().formatted(date: .numeric, time: .standard)) · \(job.reason) · session \(outcome.session)"
            + " · \(Int(outcome.duration))s · exit \(outcome.status.map(String.init) ?? "-")\n"
        if let failure = outcome.failure { text += failure + "\n" }
        if let answer = result?.text { text += answer + "\n" } else if !outcome.output.isEmpty { text += String(outcome.output.suffix(4000)) + "\n" }
        if !outcome.errors.isEmpty { text += "[stderr]\n" + String(outcome.errors.suffix(4000)) + "\n" }
        var data = (try? Data(contentsOf: url)) ?? Data()
        data.append(Data((text + "\n").utf8))
        if data.count > 1_000_000 { data = data.suffix(512_000) }
        try? data.write(to: url, options: .atomic)
        chmod(url.path, 0o600)
    }

    func openLog(_ id: UUID) {
        let url = Self.logURL(id)
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        NSWorkspace.shared.open(url)
    }

    func hasLog(_ id: UUID) -> Bool { FileManager.default.fileExists(atPath: Self.logURL(id).path) }
}
