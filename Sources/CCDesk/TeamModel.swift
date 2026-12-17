import AppKit
import SwiftUI
import CCDeskCore

/// 专家团队（设计 docs/specs/2026-11-05-agent-team-design.md）：项目群、群消息、谁在跑。每 2 秒看一次有没有新的群消息
/// （成员用 `ccdesk group post` 发的、你在窗口里发的），按点名叫醒成员（TeamRunner，规则见 TeamRules）。
/// 处理到哪条记在数据库里，重启后接着处理；上次没跑完的标成失败（还活着的进程结束掉）。每条消息怎么处理由
/// TeamRouter 判定：一小时叫醒太多次、或两位成员来回点名停不下来时先停下，你在群里说一句就继续（已结束的群也会重新打开）。
/// 有人点名你、群结束、群暂停、成员没做完时发提醒。只在主线程使用。
final class TeamModel: ObservableObject {
    @Published private(set) var groups: [TeamGroup] = []
    @Published var selection: String? { didSet { loadSelected() } }
    @Published private(set) var messages: [TeamMessage] = []
    @Published private(set) var members: [TeamMember] = []
    @Published private(set) var roster: [TeamExpert] = []
    @Published private(set) var templates: [TeamTemplate] = []
    /// 正在跑的成员：「群 id/成员」→ 开始时间。
    @Published private(set) var running: [String: Date] = [:]
    /// 你正在单聊的会话 id（主窗口里开着、没结束的）：这些成员不在后台叫醒。
    @Published private(set) var chatting: Set<String> = []

    weak var model: AppModel?
    private(set) var db: TeamDatabase?
    private let runner = TeamRunner()
    private var lastMessageID: Int64 = 0
    /// 已经提醒过「结束了」的群（重新打开时去掉）。
    private var remindedDone: Set<String> = []
    private var timer: Timer?
    private var window: NSWindow?

    static func key(_ group: String, _ member: String) -> String { group + "/" + member }

    func start() {
        do {
            db = try TeamStore.open()
        } catch {
            AssistantDiag.log("team: cannot open the database: \(error)")
            return
        }
        try? TeamTemplates.install()
        try? TeamTemplates.ensureBuiltInAgents()
        runner.team = self
        roster = TeamRoster.load()
        if let db {
            lastMessageID = db.routedMessageID ?? db.latestMessageID
            try? db.setRoutedMessageID(lastMessageID)
            for run in (try? db.failRunningRuns(detail: L("team.run.interrupted.detail"))) ?? [] {
                if let pid = run.pid { TeamRunner.stopLeftover(pid) }
                try? db.post(TeamMessage(groupID: run.groupID, author: TeamAuthor.system,
                                         text: L("team.run.interrupted", title(of: run.member))))
            }
        }
        refresh()
        guard timer == nil else { return }
        let t = Timer(timeInterval: 2, repeats: true) { [weak self] _ in self?.poll() }
        t.tolerance = 0.5
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    func refresh() {
        guard let db else { return }
        groups = db.groups()
        roster = TeamRoster.load()
        templates = TeamTemplates.load()
        loadSelected()
    }

    private func loadSelected() {
        guard let db, let selection else {
            messages = []
            members = []
            return
        }
        messages = db.recentMessages(in: selection)
        members = db.members(of: selection)
    }

    func poll() {
        guard let db else { return }
        let open = Set((model?.groups ?? []).flatMap(\.rows).filter { $0.session.status != .ended }.compactMap(\.session.sessionID))
        if open != chatting { chatting = open }
        runner.flushPending()
        let fresh = db.messages(after: lastMessageID)
        guard let last = fresh.last else { return }
        lastMessageID = last.id
        try? db.setRoutedMessageID(last.id)
        for message in fresh { route(message) }
        refresh()
    }

    /// 一条新消息：该提醒你的提醒，然后照 TeamRouter 的判定改状态、发系统消息、叫醒人。
    private func route(_ message: TeamMessage) {
        guard let db, var group = db.group(message.groupID) else { return }
        remind(message, in: group)
        let now = Date()
        let routing = TeamRouter.decide(
            message, group: group, members: db.members(of: group.id).map(\.name),
            recent: db.recentMessages(in: group.id, through: message.id, limit: 30),
            runs: db.runs(in: group.id, since: now.addingTimeInterval(-3600)), budgetFrom: db.resumedAt(group.id), now: now)
        if routing.reopen {
            try? db.setStatus(group.id, .active)
            try? db.setResumed(group.id, at: now)
            group.status = .active
            remindedDone.remove(group.id)
        }
        if let pair = routing.handedToOwner {
            try? db.post(TeamMessage(groupID: group.id, author: TeamAuthor.system,
                                     text: L("team.loop.toOwner", title(of: pair.0), title(of: pair.1),
                                             TeamRules.roundTripLimit)))
        }
        for name in routing.wake { wake(name, in: group, trigger: message) }
        switch routing.pause {
        case .loop(let a, let b)?: pause(group, L("team.loop.paused", title(of: a), title(of: b), TeamRules.roundTripLimit))
        case .budget?: pause(group, L("team.budget.paused", TeamRules.wakesPerHour))
        case nil: break
        }
    }

    /// 名册里找不到这位就重新读一遍（刚写好的定义），还找不到就在群里说一声。
    private func wake(_ name: String, in group: TeamGroup, trigger: TeamMessage) {
        if !roster.contains(where: { $0.name == name }) { roster = TeamRoster.load() }
        guard let expert = roster.first(where: { $0.name == name }) else {
            try? db?.post(TeamMessage(groupID: group.id, author: TeamAuthor.system, text: L("team.expert.missing", name, name)))
            return
        }
        runner.wake(expert, in: group, trigger: trigger)
    }

    /// 排队的叫醒轮到了（这位上一轮跑完）：群还在进行、预算有剩才叫。
    func wakeQueued(_ expert: TeamExpert, group id: String, trigger: TeamMessage) {
        guard let db, let group = db.group(id) else { return }
        let now = Date()
        switch TeamRouter.queued(group: group, runs: db.runs(in: id, since: now.addingTimeInterval(-3600)),
                                 budgetFrom: db.resumedAt(id), now: now) {
        case .wake: runner.wake(expert, in: group, trigger: trigger)
        case .pause: pause(group, L("team.budget.paused", TeamRules.wakesPerHour))
        case .drop: break
        }
    }

    func isChatting(_ sessionID: String?) -> Bool { sessionID.map(chatting.contains) ?? false }

    /// 单聊：在主窗口的终端里接着这位成员在这个群里的会话（没有就新开一个并记下）。他正在后台干活时不开。
    func openChat(_ name: String, in groupID: String) {
        guard let db, let group = db.group(groupID), isRunning(name, in: groupID) == nil,
              let member = db.members(of: groupID).first(where: { $0.name == name }) else { return }
        if !roster.contains(where: { $0.name == name }) { roster = TeamRoster.load() }
        guard let expert = roster.first(where: { $0.name == name }) else { return }
        let session: ScheduledTasks.BackgroundSession
        if let id = member.sessionID {
            session = .resume(id)
        } else {
            session = .new(UUID().uuidString)
            try? db.setSession(session.id, member: name, group: groupID)
        }
        let command = TeamRun.chatCommand(expert: expert, group: group, session: session, ownerTitle: title(of: group.owner),
                                          binDirectory: CLICommand.binDirectory.path)
        chatting.insert(session.id)
        model?.openTeamChat(cwd: group.directory, command: command, sessionID: session.id)
    }

    /// App 退出时结束还在跑的成员。
    func stop() { runner.stopAll() }

    private func pause(_ group: TeamGroup, _ reason: String) {
        guard let db else { return }
        try? db.setStatus(group.id, .paused)
        try? db.post(TeamMessage(groupID: group.id, author: TeamAuthor.system, text: reason))
        model?.notifier.postTeam(title: L("team.notify.paused", group.name), body: reason, group: group.id)
    }

    /// 成员点名你、群结束了（每次结束只提醒一次）：发提醒。
    private func remind(_ message: TeamMessage, in group: TeamGroup) {
        guard let notifier = model?.notifier else { return }
        let body = String(message.text.prefix(200))
        if message.author != TeamAuthor.you, message.author != TeamAuthor.system, message.mentions.contains(TeamAuthor.you) {
            notifier.postTeam(title: L("team.notify.mention", group.name, title(of: message.author)), body: body,
                              group: group.id)
        } else if message.author == TeamAuthor.system, group.status == .done, !remindedDone.contains(group.id) {
            remindedDone.insert(group.id)
            notifier.postTeam(title: L("team.notify.done", group.name), body: body, group: group.id)
        }
    }

    /// 一位成员这次没做完：提醒你。
    func remindFailure(of expert: TeamExpert, in group: TeamGroup, detail: String) {
        model?.notifier.postTeam(title: L("team.notify.failed", group.name, expert.title), body: String(detail.prefix(200)),
                                 group: group.id)
    }

    func setRunning(_ key: String, _ at: Date?) { running[key] = at }

    func isRunning(_ member: String, in group: String) -> Date? { running[Self.key(group, member)] }

    func title(of author: String) -> String {
        switch author {
        case TeamAuthor.you: return L("team.you")
        case TeamAuthor.system: return L("team.system")
        default: return roster.first { $0.name == author }?.title ?? author
        }
    }

    // MARK: 你在窗口里的操作

    func createGroup(name: String, template: TeamTemplate, owner: TeamExpert, requirement: String) {
        guard let db else { return }
        do {
            let group = try TeamService.createGroup(db: db, name: name, template: template, requirement: requirement,
                                                    owner: owner)
            selection = group.id
            poll()
        } catch {
            AssistantDiag.log("team: cannot create a group: \(error)")
        }
    }

    func post(_ text: String) {
        guard let db, let selection else { return }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        _ = try? TeamService.post(db: db, group: selection, author: TeamAuthor.you, text: trimmed, roster: roster)
        poll()
    }

    func openFolder(_ group: TeamGroup) {
        NSWorkspace.shared.open(URL(fileURLWithPath: group.directory, isDirectory: true))
    }

    func showWindow(select group: String? = nil) {
        if let group { selection = group }
        if let window {
            if window.isMiniaturized { window.deminiaturize(nil) }
            window.makeKeyAndOrderFront(nil)
        } else {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1040, height: 680),
                                  styleMask: [.titled, .closable, .miniaturizable, .resizable],
                                  backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.isRestorable = false
            window.tabbingMode = .disallowed
            window.identifier = NSUserInterfaceItemIdentifier("team")
            window.title = L("team.title")
            window.minSize = NSSize(width: 780, height: 460)
            let content = NSHostingView(rootView: TeamView(team: self).uiScaleRoot())
            content.sizingOptions = []
            window.contentView = content
            if !window.setFrameUsingName("CCDeskTeam") { window.center() }
            window.setFrameAutosaveName("CCDeskTeam")
            self.window = window
            window.makeKeyAndOrderFront(nil)
        }
        refresh()
        NSApp.activate(ignoringOtherApps: true)
    }
}
