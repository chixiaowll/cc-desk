import Foundation
import CCDeskCore

/// 定时任务（设计 §38）：每分钟看一次哪个任务到点了。Claude 的任务在后台用 `claude -p` 跑（见 TaskScheduler+Background，
/// 无人值守、不会停下来等确认）；其他 agent 在它的目录新开一个会话、发出提示词（不选中、不抢焦点；复用会话的把提示词
/// 发进同一个会话，它空闲时；忙就跳过这一次）。也能立即运行、补跑过去的日子。做完一轮、或没能启动时，往收件箱写一条。
/// 只在主线程使用。
final class TaskScheduler: ObservableObject {
    @Published private(set) var tasks: [ScheduledTask] = []
    /// 各任务最近一次开出会话的时间（本次运行期间）。
    @Published var lastLaunch: [UUID: Date] = [:]
    /// 最近一次没能启动的原因（目录建不了、agent 没装…）。
    @Published var lastError: [UUID: String] = [:]
    /// 后台运行的任务最近一次的回答（第一行）。
    @Published var lastResult: [UUID: String] = [:]
    /// 正在后台跑一轮的任务 → 开始时间（同一个任务同时只跑一轮）。
    @Published var running: [UUID: Date] = [:]
    /// 正在跑的会话 id（一轮，或接着某个会话处理你的话）：同一个会话同时只跑一个进程。
    var activeSessions: Set<String> = []
    /// 等那个会话跑完再接着做的（你在收件箱里说的话）。
    var pending: [String: [BackgroundJob]] = [:]
    /// 通知触发（TaskScheduler+Notifications）：攒着、还没交给任务的新通知；已经约好过一会儿交的任务；
    /// 正在后台读通知记录；读不到通知记录的任务（只提示一次）。
    var pendingNotices: [UUID: [SystemNotification]] = [:]
    var noticeRunScheduled: Set<UUID> = []
    var notificationCheckInFlight = false
    var notificationProblem: Set<UUID> = []
    var notificationTimer: Timer?

    weak var model: AppModel?
    private let store: URL
    private var timer: Timer?
    /// 新开的会话（终端 id）→ 哪个任务、何时开的：它第一次做完一轮时往收件箱写一条。
    private var launched: [String: (task: UUID, at: Date)] = [:]
    /// 新开、还没开始干活的会话（终端 id → 任务、何时开的）：太久没动多半卡在要你确认的地方（第一次进这个文件夹
    /// 要确认信任、要登录、要更新…），往收件箱写一条让你去看。
    private var starting: [UUID: (task: UUID, at: Date)] = [:]
    /// 已经写了「没开始」的会话 → 那一条的 id：之后它开始干活了（你处理好了），那一条自动标成已处理。
    private var stalled: [UUID: String] = [:]
    static let startTimeout: TimeInterval = 60

    init(store: URL = ScheduledTasks.defaultStore) {
        self.store = store
    }

    func start() {
        tasks = ScheduledTasks.load(from: store)
        guard timer == nil else { return }
        let t = Timer(timeInterval: 60, repeats: true) { [weak self] _ in self?.check() }
        t.tolerance = 10
        RunLoop.main.add(t, forMode: .common)
        timer = t
        // 启动后等一会再看（补跑错过的不要和启动时的其他工作挤在一起）。
        DispatchQueue.main.asyncAfter(deadline: .now() + 90) { [weak self] in self?.check() }
        updateNotificationWatch()
    }

    /// 到点的任务各开一个会话。先记下「这一天跑过了」再启动，启动失败也不会每分钟重试。
    func check(now: Date = Date()) {
        for task in tasks {
            guard let run = ScheduledTasks.due(task, now: now) else { continue }
            setLastRun(task.id, run.key)
            launch(task, prompt: ScheduledTasks.render(task.prompt, day: run.day), reason: "scheduled \(run.key)")
        }
    }

    /// 立即替今天运行一次（每天 / 每周的记作今天已运行，到点不再重复）。
    func runNow(_ id: UUID) {
        guard let task = tasks.first(where: { $0.id == id }) else { return }
        let today = Calendar.current.startOfDay(for: Date())
        if case .interval = task.schedule {} else { setLastRun(id, Activity.dayKey(today)) }
        launch(task, prompt: ScheduledTasks.render(task.prompt, day: today), reason: "manual")
    }

    /// 补跑 from…to：在一个会话里按日期从早到晚依次做。
    func backfill(_ id: UUID, from: Date, to: Date) {
        guard let task = tasks.first(where: { $0.id == id }) else { return }
        let days = Activity.days(from: from, to: to, limit: 31)
        guard !days.isEmpty else { return }
        launch(task, prompt: ScheduledTasks.backfillPrompt(task, days: days), reason: "backfill \(days.count) days")
    }

    // MARK: 增删改

    func save(_ task: ScheduledTask) {
        if let i = tasks.firstIndex(where: { $0.id == task.id }) {
            // 编辑框里的是打开时的副本：运行中记下的常驻会话、看到哪条通知以现在的为准。
            var edited = task
            edited.session = tasks[i].session
            edited.lastNotification = tasks[i].lastNotification
            tasks[i] = edited
        } else {
            tasks.append(task)
        }
        persist()
        updateNotificationWatch()
    }

    func delete(_ id: UUID) {
        tasks.removeAll { $0.id == id }
        lastLaunch[id] = nil
        lastError[id] = nil
        lastResult[id] = nil
        pendingNotices[id] = nil
        persist()
        updateNotificationWatch()
    }

    func setEnabled(_ id: UUID, _ enabled: Bool) {
        guard let i = tasks.firstIndex(where: { $0.id == id }), tasks[i].enabled != enabled else { return }
        tasks[i].enabled = enabled
        persist()
        updateNotificationWatch()
    }

    private func setLastRun(_ id: UUID, _ key: String) {
        guard let i = tasks.firstIndex(where: { $0.id == id }) else { return }
        tasks[i].lastRun = key
        persist()
    }

    /// 看到的最后一条通知（不保存，调用方攒着一起保存）。
    func noteLastNotification(_ id: UUID, _ value: TimeInterval) {
        guard let i = tasks.firstIndex(where: { $0.id == id }) else { return }
        tasks[i].lastNotification = value
    }

    /// 后台任务的常驻会话（agent 的会话 id）。
    func setBackgroundSession(_ id: UUID, _ session: String) {
        guard let i = tasks.firstIndex(where: { $0.id == id }) else { return }
        tasks[i].session = session
        persist()
    }

    private func setSession(_ id: UUID, _ terminal: UUID) {
        guard let i = tasks.firstIndex(where: { $0.id == id }) else { return }
        tasks[i].session = terminal.uuidString
        persist()
    }

    func persist() {
        do {
            try ScheduledTasks.save(tasks, to: store)
        } catch {
            AssistantDiag.log("tasks: save failed: \(error.localizedDescription)")
        }
    }

    // MARK: 启动

    func launch(_ task: ScheduledTask, prompt: String, reason: String) {
        guard let model else { return }
        let directory = task.expandedDirectory
        do {
            try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        } catch {
            return fail(task, L("tasks.error.directory", directory))
        }
        guard model.availability(of: task.agent) != .notInstalled else {
            return fail(task, L("tasks.error.agent", task.agent.displayName))
        }
        if ScheduledTasks.runsInBackground(task) { return runRound(task, prompt: prompt, reason: reason) }
        if task.reusesSession, let id = task.session.flatMap(UUID.init(uuidString:)), let terminal = model.pool.terminal(id),
           model.row(forTerminal: id)?.session.status != .ended {
            // 还在的会话：空闲就发进去；忙（在做上一轮 / 等批准）、还没认出来（刚开、卡在信任文件夹之类的确认上）、
            // 状态不明都跳过这一次，不另开新会话，也不把提示词敲进不知道是什么的界面。agent 退出了才另开。
            guard let row = model.row(forTerminal: id), row.session.kind == task.agent, row.session.status == .idle else {
                let status = model.row(forTerminal: id).map { "\($0.session.status)" } ?? "not recognised yet"
                AssistantDiag.log("tasks: \"\(task.name)\" skipped (\(reason)): session is \(status)")
                return
            }
            terminal.send(text: Self.singleLine(prompt), submit: true)
            lastLaunch[task.id] = Date()
            lastError[task.id] = nil
            AssistantDiag.log("tasks: sent \"\(task.name)\" into its session (\(reason))")
            return
        }
        guard let command = ScheduledTasks.command(for: task, prompt: prompt),
              let terminal = model.newSession(cwd: directory, kind: task.agent, command: command, select: false) else {
            return fail(task, L("tasks.error.launch", task.agent.displayName))
        }
        if task.reusesSession { setSession(task.id, terminal) } else { launched[terminal.uuidString] = (task.id, Date()) }
        starting[terminal] = (task.id, Date())
        lastLaunch[task.id] = Date()
        lastError[task.id] = nil
        AssistantDiag.log("tasks: launched \"\(task.name)\" (\(reason)) agent=\(task.agent.rawValue)")
    }

    static func singleLine(_ text: String) -> String {
        text.components(separatedBy: .newlines).joined(separator: " ").trimmingCharacters(in: .whitespaces)
    }

    func fail(_ task: ScheduledTask, _ message: String) {
        lastError[task.id] = message
        AssistantDiag.log("tasks: \"\(task.name)\" not launched: \(message)")
        model?.inbox.add(InboxItem(id: "task:\(task.id.uuidString):\(Activity.dayKey(Date()))", source: L("tasks.inbox.source"),
                                   status: .needsYou, title: L("tasks.notify.failed", task.name), body: message))
    }

    // MARK: 启动后卡住

    /// 新开的会话开始干活（工作中 / 等批准）就不管了；超过 `startTimeout` 还没开始，写一条「需要你」，可以转到会话。
    private func checkStarts() {
        guard !starting.isEmpty || !stalled.isEmpty, let model else { return }
        for (terminal, id) in stalled {
            let row = model.row(forTerminal: terminal)
            guard row == nil || row?.session.status.isActive == true else { continue }
            stalled[terminal] = nil
            if row != nil, let item = model.inbox.items.first(where: { $0.id == id }), item.status == .needsYou {
                model.inbox.setStatus(item, .done)
            }
        }
        for (terminal, entry) in starting {
            guard let row = model.row(forTerminal: terminal), row.session.status != .ended else {
                starting[terminal] = nil
                continue
            }
            if row.session.status.isActive {
                starting[terminal] = nil
            } else if Date().timeIntervalSince(entry.at) > Self.startTimeout {
                starting[terminal] = nil
                guard let task = tasks.first(where: { $0.id == entry.task }) else { continue }
                AssistantDiag.log("tasks: \"\(task.name)\" has not started after \(Int(Self.startTimeout))s")
                let id = "task:\(task.id.uuidString):stalled:\(Int(entry.at.timeIntervalSince1970))"
                model.inbox.add(InboxItem(id: id, source: L("tasks.inbox.source"), status: .needsYou,
                                          title: L("tasks.stalled.title", task.name), body: L("tasks.stalled.body"),
                                          terminalID: terminal.uuidString))
                stalled[terminal] = id
            }
        }
    }

    // MARK: 做完一轮

    /// 状态事件（轮询后调用）：新开会话的任务第一次做完一轮时，往收件箱写一条（附它最后说的话）。
    func observe(events: [StatusEvent], rows: [SidebarRow]) {
        checkStarts()
        guard !launched.isEmpty, let model else { return }
        for event in events where event.kind == .finished {
            guard let row = rows.first(where: { $0.id == event.sessionKey }),
                  case .embedded(let terminal) = row.session.host,
                  let entry = launched.removeValue(forKey: terminal.uuidString),
                  let task = tasks.first(where: { $0.id == entry.task }) else { continue }
            let id = "task:\(task.id.uuidString):\(Int(entry.at.timeIntervalSince1970))"
            let base = InboxItem(id: id, source: L("tasks.inbox.source"), status: .done,
                                 title: L("tasks.inbox.finished", task.name), terminalID: terminal.uuidString)
            guard let sid = row.session.sessionID else {
                model.inbox.add(base)
                continue
            }
            model.locateTranscript(kind: row.session.kind, sessionID: sid) { [weak model] url in
                var item = base
                if let url {
                    let entries = TurnDigest.entries(kind: row.session.kind, tail: TranscriptReader.readTail(url))
                    for case .assistant(let text) in entries.reversed() {
                        item.body = String(text.prefix(4000))
                        break
                    }
                }
                model?.inbox.add(item)
            }
        }
    }
}
