import SwiftUI
import AppKit
import CCDeskCore

/// 设置 › 定时任务（设计 §38）：任务列表（开关、立即运行、编辑）、从模板新建；活动记录不包含的目录、预览今天的记录。
struct SettingsTasksTab: View {
    @ObservedObject var scheduler: TaskScheduler
    @State private var editing: ScheduledTask?
    @State private var previewing = false
    @AppStorage(ActivityCollector.excludedKey) private var excluded = ""

    var body: some View {
        SettingsForm {
            Section {
                if scheduler.tasks.isEmpty {
                    SettingsNote(text: L("tasks.empty"))
                }
                ForEach(scheduler.tasks) { task in
                    TaskRow(task: task, scheduler: scheduler) { editing = task }
                }
                Menu(L("tasks.new")) {
                    Button(L("tasks.new.blank")) {
                        editing = ScheduledTask(name: L("tasks.new.blankName"),
                                                schedule: .daily(minutes: 18 * 60 + 30, weekdaysOnly: true),
                                                directory: "~", prompt: "")
                    }
                    Divider()
                    ForEach(ScheduledTasks.templates, id: \.name) { template in
                        Button(template.name) { editing = template }
                    }
                }
                .fixedSize()
            } header: {
                Text(L("tasks.section"))
            } footer: {
                SettingsNote(text: L("tasks.note"))
            }
            Section(L("tasks.activity")) {
                SettingsNote(text: L("tasks.activity.note"))
                VStack(alignment: .leading, spacing: 4) {
                    TextField(L("tasks.activity.excluded"), text: $excluded, axis: .vertical)
                        .lineLimit(2...5)
                    SettingsNote(text: L("tasks.activity.excludedNote"))
                }
                HStack(spacing: 8) {
                    Button(L("tasks.activity.preview")) { preview() }
                        .disabled(previewing)
                    if previewing { ProgressView().controlSize(.small) }
                }
            }
        }
        .sheet(item: $editing) { task in
            TaskEditor(task: task, isNew: !scheduler.tasks.contains { $0.id == task.id }, scheduler: scheduler)
                .uiScaleRoot()
        }
    }

    /// 生成今天的活动记录，写到临时文件后用默认程序打开（看看定时任务会拿到什么）。
    private func preview() {
        previewing = true
        let excluded = ActivityCollector.excludedSetting
        DispatchQueue.global(qos: .userInitiated).async {
            let today = Calendar.current.startOfDay(for: Date())
            let text = Activity.render(day: today, projects: ActivityCollector(excluded: excluded).projects(on: today))
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("ccdesk-activity-\(Activity.dayKey(today)).md")
            try? text.write(to: url, atomically: true, encoding: .utf8)
            DispatchQueue.main.async {
                previewing = false
                NSWorkspace.shared.open(url)
            }
        }
    }
}

/// 列表里的一个任务：开关、名字、何时 / 用哪个 agent / 在哪、上次运行或出错原因；立即运行、编辑；右键删除。
private struct TaskRow: View {
    let task: ScheduledTask
    @ObservedObject var scheduler: TaskScheduler
    let edit: () -> Void

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            Toggle("", isOn: Binding(get: { task.enabled }, set: { scheduler.setEnabled(task.id, $0) }))
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
                .help(L("tasks.enabled.help"))
            VStack(alignment: .leading, spacing: 2) {
                Text(task.name).uiFont(size: 13, weight: .medium)
                Text(([TaskText.schedule(task.schedule)]
                      + [(task.notifyApps ?? []).isEmpty ? nil
                         : L("tasks.trigger.summary", (task.notifyApps ?? []).map(TaskScheduler.appName).joined(separator: "、"))]
                        .compactMap { $0 }
                      + [task.agent.displayName, task.directory]).joined(separator: " · "))
                    .uiFont(size: 11)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if let since = scheduler.running[task.id] {
                    Text(L("tasks.running", since.formatted(date: .omitted, time: .shortened)))
                        .uiFont(size: 11).foregroundStyle(.secondary)
                } else if let error = scheduler.lastError[task.id] {
                    Text(error).uiFont(size: 11).foregroundStyle(.orange).lineLimit(2)
                } else if let at = scheduler.lastLaunch[task.id] {
                    Text(([L("tasks.lastLaunch", at.formatted(date: .omitted, time: .shortened))]
                          + [scheduler.lastResult[task.id]].compactMap { $0 }).joined(separator: " · "))
                        .uiFont(size: 11).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Spacer(minLength: 8)
            if ScheduledTasks.runsInBackground(task), scheduler.hasLog(task.id) {
                Button(L("tasks.log")) { scheduler.openLog(task.id) }
                    .help(L("tasks.log.help"))
            }
            Button(L("tasks.runNow")) { scheduler.runNow(task.id) }
                .help(L("tasks.runNow.help"))
            Button(L("tasks.edit"), action: edit)
        }
        .contextMenu {
            Button(L("tasks.delete"), role: .destructive) { scheduler.delete(task.id) }
        }
    }
}

/// 新建 / 编辑一个任务（sheet）。
private struct TaskEditor: View {
    @State var task: ScheduledTask
    let isNew: Bool
    @ObservedObject var scheduler: TaskScheduler
    @Environment(\.dismiss) private var dismiss
    @State private var toolsText: String
    /// 这台 Mac 上收到过通知的 App（通知触发里选）。
    @State private var notifyingApps: [String] = []
    @State private var environmentText: String
    @State private var backfillFrom = Calendar.current.date(byAdding: .day, value: -7, to: Date()) ?? Date()
    @State private var backfillTo = Calendar.current.date(byAdding: .day, value: -1, to: Date()) ?? Date()

    init(task: ScheduledTask, isNew: Bool, scheduler: TaskScheduler) {
        _task = State(initialValue: task)
        self.isNew = isNew
        self.scheduler = scheduler
        _toolsText = State(initialValue: task.allowedTools.joined(separator: " "))
        _environmentText = State(initialValue: task.environment.sorted { $0.key < $1.key }
            .map { "\($0.key)=\($0.value)" }.joined(separator: "\n"))
    }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section {
                    TextField(L("tasks.field.name"), text: $task.name)
                    Picker(L("tasks.field.repeat"), selection: kind) {
                        Text(L("tasks.repeat.daily")).tag(Kind.daily)
                        Text(L("tasks.repeat.weekly")).tag(Kind.weekly)
                        Text(L("tasks.repeat.interval")).tag(Kind.interval)
                    }
                    switch kind.wrappedValue {
                    case .daily:
                        Toggle(L("tasks.field.weekdaysOnly"), isOn: weekdaysOnly)
                        DatePicker(L("tasks.field.time"), selection: time, displayedComponents: .hourAndMinute)
                    case .weekly:
                        Picker(L("tasks.field.weekday"), selection: weekday) {
                            ForEach(TaskText.weekdays, id: \.day) { Text($0.name).tag($0.day) }
                        }
                        DatePicker(L("tasks.field.time"), selection: time, displayedComponents: .hourAndMinute)
                    case .interval:
                        Stepper(L("tasks.field.every", every.wrappedValue), value: every, in: 1...720)
                        DatePicker(L("tasks.field.from"), selection: windowTime(\.from), displayedComponents: .hourAndMinute)
                        DatePicker(L("tasks.field.to"), selection: windowTime(\.to), displayedComponents: .hourAndMinute)
                        Toggle(L("tasks.field.weekdaysOnly"), isOn: weekdaysOnly)
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        Toggle(L("tasks.field.reuse"), isOn: reuse)
                        SettingsNote(text: ScheduledTasks.runsInBackground(task) ? L("tasks.field.reuseNote.background")
                                                                                 : L("tasks.field.reuseNote"))
                    }
                    if ScheduledTasks.runsInBackground(task) {
                        SettingsNote(text: L("tasks.field.backgroundNote"))
                    }
                }
                if ScheduledTasks.runsInBackground(task) {
                    Section(L("tasks.trigger.title")) {
                        Toggle(L("tasks.trigger.toggle"), isOn: notifyOn)
                        if task.notifyApps != nil {
                            let apps = Array(Set(notifyingApps + (task.notifyApps ?? []))).sorted {
                                TaskScheduler.appName($0).localizedStandardCompare(TaskScheduler.appName($1)) == .orderedAscending
                            }
                            if apps.isEmpty {
                                SettingsNote(text: L("tasks.trigger.none"))
                            }
                            ForEach(apps, id: \.self) { app in
                                Toggle(TaskScheduler.appName(app), isOn: notifyApp(app))
                            }
                        }
                        SettingsNote(text: L("tasks.trigger.note"))
                    }
                    .onAppear { TaskScheduler.notifyingApps { notifyingApps = $0 } }
                }
                Section {
                    Picker(L("tasks.field.agent"), selection: $task.agent) {
                        ForEach(AgentKind.launchable, id: \.self) { Text($0.displayName).tag($0) }
                    }
                    if task.agent == .claude {
                        VStack(alignment: .leading, spacing: 4) {
                            Picker(L("tasks.field.model"), selection: $task.model) {
                                Text(L("tasks.field.model.default")).tag(String?.none)
                                Text("Opus").tag(String?.some("opus"))
                                Text("Sonnet").tag(String?.some("sonnet"))
                                Text("Haiku").tag(String?.some("haiku"))
                                if let custom = task.model, !["opus", "sonnet", "haiku"].contains(custom) {
                                    Text(custom).tag(String?.some(custom))
                                }
                            }
                            SettingsNote(text: L("tasks.field.modelNote"))
                        }
                    }
                    HStack {
                        TextField(L("tasks.field.directory"), text: $task.directory)
                        Button(L("tasks.field.choose")) { chooseDirectory() }
                    }
                }
                Section(L("tasks.field.prompt")) {
                    TextEditor(text: $task.prompt)
                        .uiFont(size: 12.5)
                        .frame(minHeight: 120)
                    SettingsNote(text: L("tasks.field.promptNote", ScheduledTasks.placeholders.joined(separator: " ")))
                }
                Section(L("tasks.field.advanced")) {
                    VStack(alignment: .leading, spacing: 4) {
                        TextField(L("tasks.field.tools"), text: $toolsText)
                            .disabled(task.agent != .claude)
                        SettingsNote(text: L("tasks.field.toolsNote"))
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        TextField(L("tasks.field.environment"), text: $environmentText, axis: .vertical)
                            .lineLimit(1...4)
                        SettingsNote(text: L("tasks.field.environmentNote"))
                    }
                }
                if !isNew {
                    Section(L("tasks.backfill")) {
                        DatePicker(L("tasks.backfill.from"), selection: $backfillFrom, in: ...Date(), displayedComponents: .date)
                        DatePicker(L("tasks.backfill.to"), selection: $backfillTo, in: ...Date(), displayedComponents: .date)
                        let count = Activity.days(from: backfillFrom, to: backfillTo, limit: 31).count
                        VStack(alignment: .leading, spacing: 4) {
                            Button(L("tasks.backfill.start", count)) {
                                commit()
                                scheduler.backfill(task.id, from: backfillFrom, to: backfillTo)
                                dismiss()
                            }
                            .disabled(count == 0)
                            SettingsNote(text: L("tasks.backfill.note"))
                        }
                    }
                }
            }
            .formStyle(.grouped)
            HStack {
                if !isNew {
                    Button(L("tasks.delete"), role: .destructive) {
                        scheduler.delete(task.id)
                        dismiss()
                    }
                }
                Spacer()
                Button(L("action.cancel")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(L("tasks.save")) {
                    commit()
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(task.name.trimmingCharacters(in: .whitespaces).isEmpty
                          || task.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .padding(14)
        }
        .frame(width: 580, height: 660)
    }

    private func commit() {
        task.allowedTools = ScheduledTasks.toolList(from: toolsText)
        var environment: [String: String] = [:]
        for line in environmentText.split(separator: "\n") {
            let parts = line.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            if parts.count == 2, !parts[0].isEmpty { environment[parts[0]] = parts[1] }
        }
        task.environment = environment
        scheduler.save(task)
    }

    private func chooseDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.directoryURL = URL(fileURLWithPath: task.expandedDirectory)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let home = NSHomeDirectory()
        task.directory = url.path.hasPrefix(home) ? "~" + url.path.dropFirst(home.count) : url.path
    }

    // MARK: 时间表的绑定

    enum Kind: Hashable { case daily, weekly, interval }

    /// 按间隔的各项（换成按间隔时的默认：每 5 分钟、10:00–19:00、只在工作日）。
    struct Window {
        var every = 5
        var from = 10 * 60
        var to = 19 * 60
        var weekdaysOnly = true
    }

    private var window: Window {
        if case .interval(let e, let f, let t, let w) = task.schedule { return Window(every: e, from: f, to: t, weekdaysOnly: w) }
        return Window()
    }

    private func setWindow(_ change: (inout Window) -> Void) {
        var w = window
        change(&w)
        task.schedule = .interval(every: w.every, from: w.from, to: w.to, weekdaysOnly: w.weekdaysOnly)
    }

    private var kind: Binding<Kind> {
        Binding(get: {
            switch task.schedule {
            case .daily: return .daily
            case .weekly: return .weekly
            case .interval: return .interval
            }
        }, set: { kind in
            let minutes = Self.minutes(task.schedule)
            switch kind {
            case .daily: task.schedule = .daily(minutes: minutes, weekdaysOnly: true)
            case .weekly: task.schedule = .weekly(weekday: 6, minutes: minutes)
            case .interval: setWindow { _ in }
            }
        })
    }

    private var weekdaysOnly: Binding<Bool> {
        Binding(get: {
            switch task.schedule {
            case .daily(_, let w), .interval(_, _, _, let w): return w
            case .weekly: return false
            }
        }, set: { value in
            if case .interval = task.schedule {
                setWindow { $0.weekdaysOnly = value }
            } else {
                task.schedule = .daily(minutes: Self.minutes(task.schedule), weekdaysOnly: value)
            }
        })
    }

    private var weekday: Binding<Int> {
        Binding(get: {
            if case .weekly(let d, _) = task.schedule { return d }
            return 6
        }, set: { task.schedule = .weekly(weekday: $0, minutes: Self.minutes(task.schedule)) })
    }

    private var every: Binding<Int> {
        Binding(get: { window.every }, set: { value in setWindow { $0.every = max(1, value) } })
    }

    /// 打开通知触发：先是一个空的选择（nil = 关）。
    private var notifyOn: Binding<Bool> {
        Binding(get: { task.notifyApps != nil }, set: { task.notifyApps = $0 ? (task.notifyApps ?? []) : nil })
    }

    private func notifyApp(_ app: String) -> Binding<Bool> {
        Binding(get: { task.notifyApps?.contains(app) == true }, set: { on in
            var apps = task.notifyApps ?? []
            apps.removeAll { $0 == app }
            if on { apps.append(app) }
            task.notifyApps = apps
        })
    }

    private var reuse: Binding<Bool> {
        Binding(get: { task.reusesSession }, set: { task.reuseSession = $0 })
    }

    private func windowTime(_ key: WritableKeyPath<Window, Int>) -> Binding<Date> {
        Binding(get: {
            Calendar.current.startOfDay(for: Date()).addingTimeInterval(TimeInterval(window[keyPath: key] * 60))
        }, set: { date in
            let c = Calendar.current.dateComponents([.hour, .minute], from: date)
            setWindow { $0[keyPath: key] = (c.hour ?? 0) * 60 + (c.minute ?? 0) }
        })
    }

    private var time: Binding<Date> {
        Binding(get: {
            Calendar.current.startOfDay(for: Date()).addingTimeInterval(TimeInterval(Self.minutes(task.schedule) * 60))
        }, set: { date in
            let c = Calendar.current.dateComponents([.hour, .minute], from: date)
            let minutes = (c.hour ?? 0) * 60 + (c.minute ?? 0)
            switch task.schedule {
            case .daily(_, let w): task.schedule = .daily(minutes: minutes, weekdaysOnly: w)
            case .weekly(let d, _): task.schedule = .weekly(weekday: d, minutes: minutes)
            case .interval: break
            }
        })
    }

    private static func minutes(_ schedule: ScheduledTask.Schedule) -> Int {
        switch schedule {
        case .daily(let m, _), .weekly(_, let m): return m
        case .interval(_, let from, _, _): return from
        }
    }
}

/// 时间表的说明文字与星期名（周一排在最前）。
enum TaskText {
    static var weekdays: [(day: Int, name: String)] {
        [(2, L("tasks.weekday.mon")), (3, L("tasks.weekday.tue")), (4, L("tasks.weekday.wed")), (5, L("tasks.weekday.thu")),
         (6, L("tasks.weekday.fri")), (7, L("tasks.weekday.sat")), (1, L("tasks.weekday.sun"))]
    }

    static func schedule(_ schedule: ScheduledTask.Schedule) -> String {
        switch schedule {
        case .daily(let m, let weekdaysOnly):
            let time = String(format: "%02d:%02d", m / 60, m % 60)
            return weekdaysOnly ? L("tasks.schedule.weekdays", time) : L("tasks.schedule.daily", time)
        case .weekly(let d, let m):
            let name = weekdays.first { $0.day == d }?.name ?? "\(d)"
            return L("tasks.schedule.weekly", name, String(format: "%02d:%02d", m / 60, m % 60))
        case .interval(let every, let from, let to, let weekdaysOnly):
            let range = String(format: "%02d:%02d–%02d:%02d", from / 60, from % 60, to / 60, to % 60)
            return weekdaysOnly ? L("tasks.schedule.intervalWeekdays", range, every) : L("tasks.schedule.interval", range, every)
        }
    }
}
