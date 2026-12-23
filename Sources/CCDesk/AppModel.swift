import AppKit
import Combine
import CCDeskCore

/// 状态中心。只在主线程访问；后台队列只做文件读取和子进程调用。
final class AppModel: ObservableObject {
    @Published var groups: [SessionGroup] = []
    /// 侧栏的显示时钟（相对时间、用量文字）。单独的对象：只有观察它的视图跟着重绘；
    /// 只在某个可见文字真的会变的时刻（或侧栏内容变了时）前进，不每秒发布（设计 §26.3）。
    let clock = AppClock()
    /// 最近一次轮询的时刻（状态合并、历史面板用；不发布，不引起重绘）。
    var now = Date()
    /// 侧栏上随时间变化的文字下一次会变的时刻；nil 表示没有会变的文字。
    var nextDisplayChange: Date?
    /// 侧栏内容（分组 / 用量）变过，下次轮询时让显示时钟对齐并重新计算 `nextDisplayChange`。
    var displayDirty = true
    /// 每个会话当前这次等批准的编号与开始时刻（通知按钮 / 语音批准核对仍是同一次等待）。
    var waitingEpisodes = WaitingEpisodes(base: Int(Date().timeIntervalSince1970) * 1000)
    /// 注册表出现未知 / 缺失 status 时沿用该会话上一次的已知状态。
    var registryStatus = RegistryStatusMemory()
    @Published var selectedID: String? {
        didSet {
            if selectedID != oldValue { AssistantDiag.log("select \(selectedID ?? "nil")") }
            if let id = selectedID {
                clearUnread(id)
                recentSelections = SessionSwitcher.noteSelected(id, in: recentSelections)
            }
            // 记住选中的内嵌终端，下次启动恢复时选回它。
            if let terminalID = selectedTerminalID {
                UserDefaults.standard.set(terminalID.uuidString, forKey: Self.lastSelectedTerminalKey)
            }
            // 对话模式只作用于选中的内嵌 session；没有选中内嵌 session 时自动关闭。
            if selectedTerminalID == nil { conversation.turnOff() }
            layoutFollowSelection()
            // 点开休眠的会话：在原终端里接上。
            if let terminalID = selectedTerminalID, selectedID != oldValue { wakeIfAsleep(terminalID) }
        }
    }
    @Published var showNewSession = false
    /// 由 ContentView 在 onAppear 时注入，用于在窗口已关闭时重新打开（App 设计上关闭窗口不退出）。
    var openMainWindow: (() -> Void)?
    /// 用户主动打开主窗口（由 AppDelegate 注入 showMainWindow：结束登录启动时的收起、激活并显示）。
    var revealMainWindow: (() -> Void)?
    /// 正按着 ⌘（单独按住，不含其他修饰键）：侧栏显示 ⌘1–9 对应的编号。
    @Published var commandHeld = false
    var commandMonitor: Any?
    /// 每次修饰键 / 按键变化加一，用来取消还没到时间的「显示编号」。
    var commandHintToken = 0
    /// 「不活跃」分区是否展开（默认收起，记在 UserDefaults）。
    /// 侧栏 v2 起休眠默认收起（换了存储键，v1 留下的「展开」不再沿用）。
    @Published var asleepExpanded: Bool = UserDefaults.standard.object(forKey: "sidebarAsleepExpandedV2") as? Bool ?? false {
        didSet { UserDefaults.standard.set(asleepExpanded, forKey: "sidebarAsleepExpandedV2") }
    }
    /// 侧栏 v2 起每个项目都有标题行，换了存储键：v1 的折叠记录（单会话目录看不出折叠）不再沿用。
    /// 没存过时「终端」组默认收起（普通终端多，展开会占半屏）。
    @Published var collapsed: Set<String> = Set(UserDefaults.standard.stringArray(forKey: "collapsedGroupsV2")
                                                ?? [SidebarBuilder.terminalsGroupID]) {
        didSet { UserDefaults.standard.set(Array(collapsed), forKey: "collapsedGroupsV2") }
    }
    /// 新建会话默认使用的 agent（上次使用的）；只会记住可启动的种类。
    @Published var lastAgent: AgentKind = {
        let stored = UserDefaults.standard.string(forKey: "lastAgent").flatMap(AgentKind.init(rawValue:))
        return stored.flatMap { AgentAdapters.adapter(for: $0) != nil || $0 == .other ? $0 : nil } ?? .claude
    }()
    /// 本机检测到的 codex / pi；nil 表示尚未检测完成。
    @Published var installedAgents: Set<AgentKind>?
    var probingAgents = false
    var agentsProbedAt: Date?
    @Published var recentDirs: [String] = UserDefaults.standard.stringArray(forKey: "recentDirs") ?? []
    /// 历史会话（不含当前运行中的），按时间倒序；后台每 30 秒刷新，打开历史弹出层 / 搜索面板时立即刷新。
    @Published var historyEntries: [HistoryEntry] = []
    /// 快速切换会话面板（⌘P，设计 §32）。
    @Published var showSessionSwitcher = false
    /// Claude 后台任务（设计 §4.1）：还活着的后台任务（会话 id → 任务），每次轮询更新。
    var claudeLiveJobs: [String: ClaudeBackgroundJobs.Job] = [:]
    /// 确认有对话记录的 Claude 会话 id（缓存）。
    var claudeTranscriptSeen: Set<String> = []
    /// 停放关系（前台原会话 id → 后台任务会话 id），记在 UserDefaults：前台进程退出后登记就没了，
    /// 之后从历史 / 已结束的会话恢复时仍要知道该接哪个后台任务。
    var parkedAliases: [String: String] = (UserDefaults.standard.dictionary(forKey: "claudeParkedAliases") as? [String: String]) ?? [:]
    /// 最近选中过的会话 id（新的在前）：快速切换默认选中上一个。
    var recentSelections: [String] = []
    @Published var showHistoryPalette = false {
        didSet { if showHistoryPalette && !oldValue { refreshHistory() } }
    }
    /// 外部会话行 id -> 宿主 App 的 .app 路径（由进程链推出），用于显示真实 App 图标。
    var hostAppPaths: [String: String] = [:]
    let pool = TerminalPool()
    /// 详情区的分屏布局（设计 §20）。
    let panes = PaneLayoutModel()
    /// 分离到独立窗口的终端（设计 §20.3）。
    private(set) lazy var detachedWindows: DetachedWindows = {
        let windows = DetachedWindows()
        windows.model = self
        return windows
    }()
    let notifier = Notifier()
    /// 推送到手机（设置 › 通知），与系统通知在同一处触发。
    let push = PhonePushCenter()
    let pushReplies = PushReplyListener()

    /// 选了 ntfy 才订阅回传；没选时不读钥匙串。
    func refreshPushReplies() {
        let settings = PushSettings.load()
        pushReplies.update(settings.provider == .ntfy ? PushReply.endpoint(settings: settings, secrets: push.secrets) : nil)
    }
    /// 对话模式（免按键：唤醒词 + 持续监听，语音指令发送 / 清空 / 批准）。开启时忽略按住说话。
    private(set) lazy var conversation = ConversationMode(
        pool: pool, voice: voice, inputs: inputs,
        selectedTerminalID: { [weak self] in self?.selectedTerminalID },
        statusOf: { [weak self] tid in self?.status(ofTerminal: tid) },
        acceptsApproval: { [weak self] tid in self?.session(ofTerminal: tid)?.acceptsApproval ?? false })
    /// 往内嵌终端输入的未发送文字与撤销记录（对话模式与助手工具共用）。
    let inputs = AssistantInputs()
    /// 助手工具的执行者（控制接口 `~/.cc-desk/control.sock` 的方法，设计 §13）。
    private(set) lazy var toolbox = AssistantToolbox(model: self)
    /// 顾问、派活、专业 agent 与主动提醒（设计 §14）。
    private(set) lazy var work = AssistantWork(model: self)
    /// 通用助手：生活、常识、新闻天气、情绪与闲聊（设计 §24）。
    private(set) lazy var companion = CompanionWork(model: self)
    /// 「改动的文件」面板（设计 §17）。
    private(set) lazy var touchedFiles = TouchedFilesModel(model: self)
    /// 技能库（设计 §21）。
    private(set) lazy var skills = SkillLibrary(model: self)
    /// MCP 一览（设计 §31），在技能库窗口的「MCP」页。
    private(set) lazy var mcp = MCPLibrary(model: self)
    var controlServer: ControlServer?
    let resolver = ProjectResolver(git: SystemProbe.git)
    let queue = DispatchQueue(label: "cc-desk.poll")
    /// App 启动的时刻（单调时钟）：启动后一小段时间里状态从各来源陆续到齐，「处理中 → 空闲」不算完成一轮。
    let launchedUptime = ProcessInfo.processInfo.systemUptime
    /// 只在 `queue` 上使用（非线程安全）。
    let transcripts = TranscriptIndex()
    /// CC Desk 的对话记录备份（设计 §33）与它的 Claude 部分的索引（只在 `queue` 上使用）。
    let archiver = TranscriptArchiver()
    /// 定时任务（设计 §38）。
    let scheduler = TaskScheduler()
    /// 收件箱（设计 §39）。
    let inbox = InboxModel()
    let team = TeamModel()
    /// 机器人（设计 docs/specs/2026-12-17-bots-design.md）。
    let bots = BotsModel()
    let slack = SlackListener()
    let archivedTranscripts = TranscriptIndex(root: TranscriptArchive.defaultRoot.appendingPathComponent("claude", isDirectory: true))
    /// Codex / pi 会话文件索引；只在 `queue` 上使用。
    let agentIndex = AgentSessionIndex()
    /// OpenCode 会话的 jsonl 镜像（设计 §30）；只在 `queue` 上使用。数据库没变时一次同步只是两次 stat。
    let openCodeMirror = OpenCodeMirror()
    /// pid -> (启动时间, cwd) 缓存；只在 `queue` 上使用。
    var processDetails: [Int32: ProcessDetails] = [:]
    /// Claude 套餐与用量（来自 Claude Code 写在 ~/.claude.json 的缓存，只读）；nil 时不显示。
    @Published var claudeUsage: ClaudeUsage?
    /// 只在 `queue` 上使用；文件 mtime 未变时不重新解析。
    let usageSource = ClaudeUsageSource()
    var refreshingUsage = false
    let usageRefresher = UsageRefresher()
    /// token 统计（设计 §27）：只在 `tokenQueue` 上使用；首次扫描约 1 秒 CPU，单独的低优先级队列，不拖慢轮询。
    let tokenLedger = TokenLedger()
    let tokenQueue = DispatchQueue(label: "cc-desk.tokens", qos: .utility)
    var tokenRefreshing = false
    var tokenLastRefresh: TimeInterval = -.infinity
    /// sessionId -> 累计用量（侧栏行的悬停提示）。
    @Published var sessionTokens: [String: SessionTokenSummary] = [:]
    @Published var tokenOverview: TokenOverview?
    var sidebarOrder = SidebarOrder.load() ?? SidebarOrder()
    /// Codex / pi 状态集成的安装状态；nil 键表示尚未检测。
    @Published var integrationStatus: [AgentKind: IntegrationStatus] = [:]
    /// 正在安装 / 卸载的集成。
    @Published var integrationBusy: Set<AgentKind> = []
    var refreshingHistory = false
    /// 侧栏上已有对应行的 Claude sessionId（运行中的 + 内嵌终端里已结束、可原地恢复的）；
    /// 历史列表排除这些，并据此在主线程上再过滤一次（后台结果可能已过时）。
    var liveSessionIDs: Set<String> = []
    /// 轮询节奏：看着 CC Desk 时每秒一次，否则每 4 秒，状态文件变化时立即补一次（设计 §26.2）。
    private(set) lazy var pacer = PollPacer { [weak self] in self?.poll() }
    /// 按真实时间的低频任务（轮询变慢后仍按秒计）：每 30 秒存 workspace / 刷新历史与用量，每 10 分钟清理旧 hook 状态。
    var periodicRefresh = PeriodicGate(period: 30)
    var periodicPrune = PeriodicGate(period: 600)
    /// 空闲休眠（AppModel+IdleSleep）每分钟检查一次。
    var periodicSleep = PeriodicGate(period: 60)
    /// 休眠中的终端（重启后仍显示「休眠」）与标了「保持常驻」的终端。
    var asleepTerminals: [UUID: AsleepSession] = AsleepStore.load()
    /// 每个终端最后一次显示在眼前的时间（空闲休眠从它和最后一条消息里较晚的算起）。
    var lastSeenTerminals: [UUID: Date] = [:]
    @Published var keepAwakeTerminals: Set<UUID> = Set((UserDefaults.standard.stringArray(forKey: "keepAwakeTerminals") ?? [])
        .compactMap(UUID.init(uuidString:)))
    /// 正在为重启交接（不再写 workspace、不再启动控制接口）。
    var relaunchSuspended = false
    var polling = false
    var sessions: [AgentSession] = []
    var lastStatuses: [String: AgentStatus]?
    var missing: [WorkspaceEntry] = []
    /// 每个内嵌终端最近一次对应的 agent sessionId 及其种类，用于持久化恢复。
    var knownSessionIDs: [UUID: String] = [:]
    var knownKinds: [UUID: AgentKind] = [:]
    /// 正在接管中的外部进程 pid，防止同一进程被重复接管。
    var takingOver: Set<Int32> = []
    /// 曾经在某个内嵌终端里观测到过 agent 会话的终端 id；用于区分"agent 已退出留下普通 shell"
    /// 与"刚恢复、agent 还没来得及注册"两种情况。
    var observedAgent: Set<UUID> = []
    /// 内嵌终端里 agent 已退出、终端仍留着 shell 时，最近一次的 sessionId、种类与退出时间；侧栏显示为「已结束」并可原地恢复。
    var endedSessionIDs: [UUID: EndedSession] = [:]
    /// 最近一次拿到的 transcript 标题，供刚结束的会话在后台尚未补齐标题时沿用。
    var titleCache: [String: TranscriptMeta] = [:]
    /// 已发出原地恢复命令、claude 尚未注册的终端 -> 发出时间；期间隐藏恢复按钮，防止重复发送。
    @Published var resumingEnded: [UUID: Date] = [:]
    /// 最近一次 poll 的进程表，供「激活 .other 宿主」时查找宿主 App。
    var lastProcesses: ProcessTable?
    /// 「测试通知与角标」期间暂时显示示例角标，到期后恢复真实计数。
    var badgePreviewUntil: Date?
    /// 「已完成·未读」的行 id：Claude 完成一轮（working → idle）时用户没在看它。仅内存中保存。
    var unreadKeys: Set<String> = []
    /// 完成一轮时不提醒的内嵌终端（右键「完成时不提醒」）：不弹通知、不推送、不标未读；等批准照常提醒。
    /// 给定时跑一段提示词的会话用（比如每几分钟看一轮消息），免得每轮都提醒。存在 UserDefaults，终端 id 重启后不变。
    @Published var quietTerminals: Set<UUID> = Set((UserDefaults.standard.stringArray(forKey: "quietTerminals") ?? [])
        .compactMap(UUID.init(uuidString:)))

    func isQuiet(_ terminal: UUID) -> Bool { quietTerminals.contains(terminal) }

    func setQuiet(_ terminal: UUID, _ quiet: Bool) {
        if quiet { quietTerminals.insert(terminal) } else { quietTerminals.remove(terminal) }
        UserDefaults.standard.set(quietTerminals.map(\.uuidString).sorted(), forKey: "quietTerminals")
    }
    /// 最近一次 poll 的项目解析结果，供未读状态变化时立即重建侧栏。
    var lastProjects: [String: ProjectRef] = [:]

    /// 语音输入（按住右 ⌥ / 麦克风按钮，本机 Whisper 识别后插入选中的内嵌终端）。
    private(set) lazy var voice = VoiceInput(
        pool: pool,
        selectedTerminalID: { [weak self] in self?.selectedTerminalID },
        canListen: { [weak self] in self?.canListenForVoice ?? false })

    func testNotificationAndBadge() {
        badgePreviewUntil = Date().addingTimeInterval(5)
        notifier.setBadge(3)
        notifier.sendTest { allowed in
            guard !allowed else { return }
            let alert = NSAlert()
            alert.messageText = L("alert.notificationsOff.title")
            alert.informativeText = L("alert.notificationsOff.message")
            alert.addButton(withTitle: L("action.openSystemSettings"))
            alert.addButton(withTitle: L("action.cancel"))
            if alert.runModal() == .alertFirstButtonReturn, let url = Notifier.systemSettingsURL {
                NSWorkspace.shared.open(url)
            }
        }
    }

    // MARK: 生命周期

    func start() {
        conversation.host = self
        startCommandHintMonitor()
        archiver.start()
        CLICommand.installShim()
        scheduler.model = self
        scheduler.start()
        inbox.model = self
        inbox.start()
        team.model = self
        team.start()
        bots.model = self
        bots.start()
        slack.model = self
        slack.start()
        work.start()
        companion.start()
        startControlServer()
        // OpenAI 兼容接口后端在进程内执行同一套工具（与控制接口同一个入口与权限检查，设计 §22）。
        let toolbox = self.toolbox
        AssistantClient.shared.toolExecutor = { [weak toolbox] name, arguments, turn, done in
            guard let toolbox else { return done(MCPServerCore.ToolOutcome(text: "CC Desk is shutting down", isError: true)) }
            toolbox.call(name, arguments, turn: turn) { done(MCPServerCore.outcome(from: $0)) }
        }
        installTerminalPathClicks()
        notifier.onOpen = { [weak self] key in self?.openFromNotification(key) }
        notifier.onOpenInbox = { [weak self] id in self?.inbox.showWindow(select: id) }
        notifier.onInboxAI = { [weak self] id, auto in self?.inbox.askAI(id: id, auto ? .autoReply : .draft) }
        // 手机上点了推送里的按钮（ntfy 回传）。
        pushReplies.onCommand = { [weak self] command in
            self?.inbox.askAI(id: command.itemID, command.auto ? .autoReply : .draft)
        }
        push.onSecretsChange = { [weak self] in self?.refreshPushReplies() }
        NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: .main) {
            [weak self] _ in self?.refreshPushReplies()
        }
        refreshPushReplies()
        notifier.onOpenTeam = { [weak self] id in self?.team.showWindow(select: id) }
        notifier.onApproval = { [weak self] key, reason, episode, approve in
            self?.respondFromNotification(key, expectedReason: reason, expectedEpisode: episode, approve: approve)
        }
        notifier.setup()
        pool.tmux = TmuxHost.shared
        restore()
        if pool.tmux == nil { TerminalRestore.showUnavailableHintOnce() }
        pool.onScreenStatusChange = { [weak self] in self?.pacer.changed() }
        pacer.start()
        refreshHistory()
        refreshUsage()
        voice.start()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.conversation.autoStartIfEnabled() }
    }

    /// 只在主窗口为 key、且没有弹出表单 / 历史面板 / 面板窗口时响应右 ⌥。
    private var canListenForVoice: Bool {
        guard NSApp.isActive, let window = NSApp.keyWindow, !(window is NSPanel),
              window.attachedSheet == nil else { return false }
        return !showNewSession && !showHistoryPalette && !showSessionSwitcher && panes.picker == nil && !conversation.isOn
    }

    // MARK: 查询

    /// 会话行 / 历史行是否显示 agent 名：规则集中在 `AgentLabelPolicy`。
    var showAgentLabel: Bool {
        let kinds = Set(sessions.map(\.kind).filter(\.isAgent)).union(historyEntries.map(\.item.kind))
        return AgentLabelPolicy.shows(presentKinds: kinds)
    }

    var selectedTerminalID: UUID? {
        guard let id = selectedID, id.hasPrefix("term:") else { return nil }
        return UUID(uuidString: String(id.dropFirst("term:".count)))
    }

    /// 某个内嵌终端对应行的当前状态。
    func session(ofTerminal tid: UUID) -> AgentSession? {
        groups.lazy.flatMap(\.rows).first { $0.session.host == .embedded(terminalID: tid) }?.session
    }

    func status(ofTerminal tid: UUID) -> AgentStatus? { session(ofTerminal: tid)?.status }

    var selectedRow: SidebarRow? {
        groups.lazy.flatMap(\.rows).first { $0.id == self.selectedID }
    }

    /// 全部历史会话（排除运行中的），按时间倒序。
    var history: [HistoryEntry] {
        historyEntries.filter { !liveSessionIDs.contains($0.item.sessionID) }
    }

    /// 某个项目根目录下的历史会话，按时间倒序。
    func history(forRoot root: String) -> [HistoryEntry] {
        history.filter { $0.root == root }
    }

    /// ⌘1–9 对应的会话：侧栏里从上到下的所有行（收起的组也算，跳过去时自动展开），最多 9 个。
    /// ⌘1–9 / 语音「第 N 个」：只编「最近活跃」栏里的会话，从上到下（设计 §35.1）。
    var numberedRows: [SidebarRow] {
        Array(sidebarLayout.awakeRows.prefix(9))
    }

    /// 侧栏上下两栏（设计 §35.1）：最近活跃 / 其余（含收起的不活跃）。
    var sidebarLayout: SidebarLayout.Result {
        SidebarLayout.build(groups, now: Date())
    }

    /// 设了「完成时不提醒」的会话的行 id。
    var quietRowIDs: Set<String> {
        guard !quietTerminals.isEmpty else { return [] }
        return Set(groups.flatMap(\.rows).compactMap { row in
            row.session.host.terminalID.flatMap { quietTerminals.contains($0) ? row.id : nil }
        })
    }

    /// 侧栏从上到下的顺序，⌘1–9、⌘[ / ⌘]、快速切换都按它。
    var orderedRows: [SidebarRow] { sidebarLayout.orderedRows }

    /// 侧栏里这一行的 ⌘ 编号（1–9），没有编号时 nil。
    func shortcutNumber(of rowID: String) -> Int? {
        numberedRows.firstIndex { $0.id == rowID }.map { $0 + 1 }
    }

    var embeddedRowsInOrder: [SidebarRow] {
        let rows = groups.flatMap(\.rows)
        return pool.terminals.compactMap { t in rows.first { $0.session.host == .embedded(terminalID: t.id) } }
    }
}

/// 侧栏的显示时钟（AppModel 在显示文字会变时更新，见 `updateDisplayClock`）。
final class AppClock: ObservableObject {
    @Published var now = Date()
}
