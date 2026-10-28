import Foundation
import CCDeskCore

/// 定时任务（设计 §38）：每分钟看一次哪个任务到点了，到点就在它的目录新开一个 agent 会话、发出提示词（不选中、不抢焦点，
/// 像助手派出的任务一样出现在侧栏；完成 / 等批准时照常通知和推送）。也能立即运行、补跑过去的日子。只在主线程使用。
final class TaskScheduler: ObservableObject {
    @Published private(set) var tasks: [ScheduledTask] = []
    /// 各任务最近一次开出会话的时间（本次运行期间）。
    @Published private(set) var lastLaunch: [UUID: Date] = [:]
    /// 最近一次没能启动的原因（目录建不了、agent 没装…）。
    @Published private(set) var lastError: [UUID: String] = [:]

    weak var model: AppModel?
    private let store: URL
    private var timer: Timer?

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
    }

    /// 到点的任务各开一个会话。先记下「这一天跑过了」再启动，启动失败也不会每分钟重试。
    func check(now: Date = Date()) {
        for task in tasks {
            guard let day = ScheduledTasks.due(task, now: now) else { continue }
            setLastRun(task.id, Activity.dayKey(day))
            launch(task, prompt: ScheduledTasks.render(task.prompt, day: day), reason: "scheduled \(Activity.dayKey(day))")
        }
    }

    /// 立即替今天运行一次（记作今天已运行，到点不再重复）。
    func runNow(_ id: UUID) {
        guard let task = tasks.first(where: { $0.id == id }) else { return }
        let today = Calendar.current.startOfDay(for: Date())
        setLastRun(id, Activity.dayKey(today))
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
        if let i = tasks.firstIndex(where: { $0.id == task.id }) { tasks[i] = task } else { tasks.append(task) }
        persist()
    }

    func delete(_ id: UUID) {
        tasks.removeAll { $0.id == id }
        lastLaunch[id] = nil
        lastError[id] = nil
        persist()
    }

    func setEnabled(_ id: UUID, _ enabled: Bool) {
        guard let i = tasks.firstIndex(where: { $0.id == id }), tasks[i].enabled != enabled else { return }
        tasks[i].enabled = enabled
        persist()
    }

    private func setLastRun(_ id: UUID, _ key: String) {
        guard let i = tasks.firstIndex(where: { $0.id == id }) else { return }
        tasks[i].lastRun = key
        persist()
    }

    private func persist() {
        do {
            try ScheduledTasks.save(tasks, to: store)
        } catch {
            AssistantDiag.log("tasks: save failed: \(error.localizedDescription)")
        }
    }

    // MARK: 启动

    private func launch(_ task: ScheduledTask, prompt: String, reason: String) {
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
        guard let command = ScheduledTasks.command(for: task, prompt: prompt),
              model.newSession(cwd: directory, kind: task.agent, command: command, select: false) != nil else {
            return fail(task, L("tasks.error.launch", task.agent.displayName))
        }
        lastLaunch[task.id] = Date()
        lastError[task.id] = nil
        AssistantDiag.log("tasks: launched \"\(task.name)\" (\(reason)) agent=\(task.agent.rawValue)")
    }

    private func fail(_ task: ScheduledTask, _ message: String) {
        lastError[task.id] = message
        AssistantDiag.log("tasks: \"\(task.name)\" not launched: \(message)")
        model?.notifier.postNotice(title: L("tasks.notify.failed", task.name), body: message, sessionKey: nil)
    }
}
