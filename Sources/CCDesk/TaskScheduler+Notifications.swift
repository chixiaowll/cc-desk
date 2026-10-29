import AppKit
import CCDeskCore

/// 通知触发（设计 §38）：选了「有新通知时也运行」的后台任务，CC Desk 每 15 秒看一次 macOS 的通知记录（本地查询，不用大模型），
/// 选中的 App 有新通知、又在任务的时间范围里，就攒 20 秒（连着来的一起交）后叫醒任务跑一轮，把通知内容附在提示词后面。
/// 任务正在跑时先攒着，跑完接着交。时间范围外来的通知不处理（下一次定时检查会看到）。CC Desk 自己的通知不看。
extension TaskScheduler {
    static let notificationPoll: TimeInterval = 15
    static let notificationDebounce: TimeInterval = 20

    private var watchedTasks: [ScheduledTask] {
        let own = Bundle.main.bundleIdentifier
        return tasks.filter { task in
            task.enabled && ScheduledTasks.runsInBackground(task) && !(task.notifyApps ?? []).filter { $0 != own }.isEmpty
        }
    }

    /// 有任务要看通知时开着计时器，没有就停掉。
    func updateNotificationWatch() {
        if watchedTasks.isEmpty {
            notificationTimer?.invalidate()
            notificationTimer = nil
            return
        }
        guard notificationTimer == nil else { return }
        let t = Timer(timeInterval: Self.notificationPoll, repeats: true) { [weak self] _ in self?.checkNotifications() }
        t.tolerance = 3
        RunLoop.main.add(t, forMode: .common)
        notificationTimer = t
        checkNotifications()
    }

    func checkNotifications() {
        let own = Bundle.main.bundleIdentifier
        let snapshot = watchedTasks.map { (id: $0.id, apps: Set(($0.notifyApps ?? []).filter { $0 != own }), last: $0.lastNotification) }
        guard !snapshot.isEmpty, !notificationCheckInFlight else { return }
        notificationCheckInFlight = true
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let url = SystemNotifications.locate()
            var results: [UUID: Result<(latest: TimeInterval, notices: [SystemNotification]), Error>] = [:]
            for entry in snapshot {
                results[entry.id] = Result {
                    guard let url else { throw SystemNotifications.ReadError.notFound }
                    // 第一次看：从最新的往后看，以前的不处理。
                    guard let last = entry.last else { return (try SystemNotifications.latest(url), []) }
                    let notices = try SystemNotifications.read(url, apps: entry.apps, after: last)
                    return (notices.last?.delivered ?? last, notices)
                }
            }
            DispatchQueue.main.async { self?.applyNotifications(results) }
        }
    }

    private func applyNotifications(_ results: [UUID: Result<(latest: TimeInterval, notices: [SystemNotification]), Error>]) {
        notificationCheckInFlight = false
        let now = Date()
        var changed = false
        for (id, result) in results {
            guard let i = tasks.firstIndex(where: { $0.id == id }) else { continue }
            switch result {
            case .failure(let error):
                if !notificationProblem.contains(id) {
                    notificationProblem.insert(id)
                    lastError[id] = L("tasks.trigger.unreadable")
                    AssistantDiag.log("tasks: cannot read notifications for \"\(tasks[i].name)\": \(error)")
                }
            case .success(let read):
                if notificationProblem.remove(id) != nil, lastError[id] == L("tasks.trigger.unreadable") { lastError[id] = nil }
                if tasks[i].lastNotification != read.latest {
                    noteLastNotification(id, read.latest)
                    changed = true
                }
                guard !read.notices.isEmpty else { continue }
                guard ScheduledTasks.isActive(tasks[i], now: now) else {
                    AssistantDiag.log("tasks: \(read.notices.count) notifications for \"\(tasks[i].name)\" outside its hours")
                    continue
                }
                pendingNotices[id, default: []] += read.notices
                scheduleNoticeRun(id, after: Self.notificationDebounce)
            }
        }
        if changed { persist() }
    }

    func scheduleNoticeRun(_ id: UUID, after delay: TimeInterval) {
        guard !noticeRunScheduled.contains(id) else { return }
        noticeRunScheduled.insert(id)
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            self?.noticeRunScheduled.remove(id)
            self?.runForNotifications(id)
        }
    }

    /// 把攒着的通知交给任务跑一轮；它的会话正忙就先不交（跑完时再叫这里）。
    private func runForNotifications(_ id: UUID) {
        guard let task = tasks.first(where: { $0.id == id }), let notices = pendingNotices[id], !notices.isEmpty else { return }
        guard running[id] == nil, !activeSessions.contains(Self.roundSession(task).id) else { return }
        pendingNotices[id] = nil
        let prompt = ScheduledTasks.render(ScheduledTasks.notificationPrompt(task.prompt, notices, appName: Self.appName),
                                           day: Calendar.current.startOfDay(for: Date()))
        launch(task, prompt: prompt, reason: "\(notices.count) notifications")
    }

    /// App 的名字（找不到就用 bundle id）。
    static func appName(_ bundleID: String) -> String {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else { return bundleID }
        let name = FileManager.default.displayName(atPath: url.path)
        return name.hasSuffix(".app") ? String(name.dropLast(4)) : name
    }

    /// 收到过通知的 App（设置里选），不含 CC Desk 自己；在后台读，completion 在主线程。
    static func notifyingApps(completion: @escaping ([String]) -> Void) {
        let own = Bundle.main.bundleIdentifier
        DispatchQueue.global(qos: .utility).async {
            let apps = (SystemNotifications.locate().flatMap { try? SystemNotifications.apps($0) } ?? [])
                .map(\.identifier).filter { $0 != own }
            DispatchQueue.main.async { completion(apps) }
        }
    }
}
