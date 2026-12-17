import AppKit
import SwiftUI
import CCDeskCore

/// 机器人（设计 docs/specs/2026-12-17-bots-design.md §8、§9）：读 `~/Documents/CC Desk/机器人/` 下的机器人和
/// `~/.cc-desk/bots.sqlite` 里的 Items，给侧栏的机器人条和机器人窗口用。数据库读写都在自己的串行队列上做，
/// 每 5 秒刷新一次，结果回到主线程发布；侧栏只观察这个模型，机器人有变化不会让会话列表重算。
final class BotsModel: ObservableObject {
    struct Summary: Equatable, Identifiable {
        var home: BotHome
        var open: Int
        var waiting: Int
        var needsYou: Int
        var lastRun: BotRun?
        var mode: BotMode = .assist
        var modeWhy: String = ""
        /// 停了的常驻任务（侧栏标出来）。
        var residentDown: [String] = []
        var id: String { home.name }
    }

    @Published private(set) var bots: [Summary] = []
    @Published private(set) var broken: [String] = []
    /// 所有机器人里等你的单（需要你），先进来的在前。
    @Published private(set) var needsYou: [BotItem] = []
    @Published var selection: String? {
        didSet { if oldValue != selection { selectedItem = nil; historyItems = []; refresh(); searchHistory() } }
    }
    @Published var selectedItem: Int64? { didSet { if oldValue != selectedItem { loadItemDetail() } } }
    /// 选中机器人的单（没关的 + 最近关的）和最近运行。
    @Published private(set) var items: [BotItem] = []
    @Published private(set) var runs: [BotRun] = []
    @Published private(set) var itemComments: [BotItemComment] = []
    @Published private(set) var itemEvents: [BotItemEvent] = []
    /// 选中机器人家目录最近的提交（记忆、SOUL 的改动）：哈希、时间、说明、改了哪些文件。
    @Published private(set) var history: [Commit] = []
    @Published private(set) var services: [BotServices.Status] = []
    /// 选中机器人的对话（有会话的），「进入会话」用。
    @Published private(set) var conversations: [BotDatabase.Conversation] = []
    /// 打开交互式会话用。
    weak var model: AppModel?
    @Published var serviceMessage: String?
    @Published private(set) var lastError: String?
    /// 全部历史（搜索结果）：选中机器人的单，新的在前，一页 50 张。
    @Published var showingHistory = false { didSet { if showingHistory != oldValue { searchHistory() } } }
    @Published var historyQuery = ""
    @Published private(set) var historyItems: [BotItem] = []
    @Published private(set) var historyHasMore = false
    private var historySearchID = 0

    struct Commit: Equatable, Identifiable {
        var sha: String
        var date: String
        var subject: String
        var files: String
        var id: String { sha }
    }

    private let queue = DispatchQueue(label: "ccdesk.bots", qos: .utility)
    private var db: BotDatabase?
    private var timer: Timer?
    private var window: NSWindow?
    private var lastSignature = ""

    var totalNeedsYou: Int { needsYou.count }
    /// 自检渲染时没有窗口，也要读详情。
    var alwaysShowDetail = false
    private var showsDetail: Bool { alwaysShowDetail || window?.isVisible == true }

    func start() {
        refresh()
        guard timer == nil else { return }
        let t = Timer(timeInterval: 5, repeats: true) { [weak self] _ in self?.refresh() }
        t.tolerance = 1
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    /// 在队列上读一遍；和上次一样就不发布（不触发重绘）。
    func refresh() {
        // 窗口没开时只读侧栏要的汇总，不读选中机器人的单、运行记录和 git 改动（不每 5 秒起 git 进程）。
        let selected = showsDetail ? selection : nil
        queue.async { [weak self] in
            guard let self else { return }
            let (homes, brokenList) = BotHome.all()
            guard let db = self.database() else { return }
            var summaries: [Summary] = []
            var waitingYou: [BotItem] = []
            for home in homes {
                let open = db.items(.init(bot: home.name, statuses: BotDatabase.Filter.openStatuses, limit: 500))
                let needs = open.filter { $0.status == .needsYou }
                waitingYou += needs
                let mode = BotMode.resolve(home.config, overrides: db.modeOverrides(bot: home.name), now: Date())
                let down = home.config.services.contains(where: \.isResident)
                    ? self.serviceManager.status(home).filter { st in st.pid == nil && home.config.services.first { $0.name == st.service }?.isResident == true }.map(\.service)
                    : []
                summaries.append(Summary(home: home, open: open.filter { $0.status == .open }.count,
                                         waiting: open.filter { $0.status == .waiting }.count, needsYou: needs.count,
                                         lastRun: db.runs(bot: home.name, limit: 1).first, mode: mode.mode, modeWhy: mode.why,
                                         residentDown: down))
            }
            waitingYou.sort { $0.updatedAt < $1.updatedAt }
            var items: [BotItem] = []
            var runs: [BotRun] = []
            var history: [Commit] = []
            var services: [BotServices.Status] = []
            var conversations: [BotDatabase.Conversation] = []
            if let selected, let home = homes.first(where: { $0.name == selected }) {
                conversations = db.conversations(bot: selected)
                services = self.serviceManager.status(home)
                items = db.items(.init(bot: selected, statuses: BotDatabase.Filter.openStatuses, limit: 200))
                    + db.items(.init(bot: selected, statuses: [.done, .canceled], limit: 20))
                runs = db.runs(bot: selected, limit: 20)
                history = Self.gitHistory(home.directory)
            }
            let brokenNames = brokenList.map { "\($0.name)：\($0.error)" }
            let signature = "\(summaries.map { "\($0.id)\($0.open)\($0.waiting)\($0.needsYou)\($0.lastRun?.id ?? 0)\($0.lastRun?.status ?? "")\($0.lastRun?.endedAt == nil)\($0.home.config.title)\($0.home.config.avatarHue)\($0.mode)\($0.modeWhy)\($0.residentDown)" })"
                + "\(waitingYou.map { "\($0.id)\($0.updatedAt.timeIntervalSince1970)" })"
                + "\(items.map { "\($0.id)\($0.updatedAt.timeIntervalSince1970)" })\(runs.map { "\($0.id)\($0.status)" })"
                + "\(history.map(\.sha))\(brokenNames)\(selected ?? "")\(services.map { $0.service + $0.text })\(conversations.map { $0.key + ($0.sessionID ?? "") })"
            DispatchQueue.main.async {
                guard signature != self.lastSignature else { return }
                self.lastSignature = signature
                self.bots = summaries
                self.broken = brokenNames
                self.needsYou = waitingYou
                self.items = items
                self.runs = runs
                self.history = history
                self.services = services
                self.conversations = conversations
                if self.selection == nil, self.showsDetail, let first = summaries.first { self.selection = first.id }
                self.loadItemDetail()
            }
        }
    }

    /// 统一搜索用：在主线程上同步搜单子（单独一个连接，库很小、带 LIMIT，很快）。
    private var searchDB: BotDatabase?
    func quickSearch(_ query: String, limit: Int) -> [BotItem] {
        if searchDB == nil { searchDB = try? BotDatabase() }
        return searchDB?.search(bot: nil, query: query, limit: limit) ?? []
    }

    private func database() -> BotDatabase? {
        if let db { return db }
        do {
            db = try BotDatabase()
        } catch {
            AssistantDiag.log("bots: cannot open the database: \(error)")
        }
        return db
    }

    private func loadItemDetail() {
        guard let id = selectedItem else { itemComments = []; itemEvents = []; return }
        queue.async { [weak self] in
            guard let self, let db = self.database() else { return }
            let comments = db.comments(id)
            let events = db.events(id)
            DispatchQueue.main.async {
                guard self.selectedItem == id else { return }
                self.itemComments = comments
                self.itemEvents = events
            }
        }
    }

    func item(_ id: Int64) -> BotItem? {
        needsYou.first { $0.id == id } ?? items.first { $0.id == id } ?? historyItems.first { $0.id == id }
    }

    static let historyPage = 50

    /// 按关键词搜选中机器人的全部单（标题、完成标准、问题、来源、评论）；more = 接着往前翻一页。
    func searchHistory(more: Bool = false) {
        guard showingHistory, let bot = selection else { return }
        let query = historyQuery
        let before = more ? historyItems.last?.id : nil
        historySearchID += 1
        let id = historySearchID
        queue.async { [weak self] in
            guard let self, let db = self.database() else { return }
            let page = db.search(bot: bot, query: query, before: before, limit: Self.historyPage)
            DispatchQueue.main.async {
                guard id == self.historySearchID else { return }  // 已经有更新的搜索了
                self.historyItems = more ? self.historyItems + page : page
                self.historyHasMore = page.count == Self.historyPage
            }
        }
    }

    // MARK: 主人的操作

    /// 回答一张等你的单：写成评论，单子回到「进行中」。阶段 3 的运行器做好后会顺带叫醒机器人。
    func answer(_ id: Int64, text: String) {
        let body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty else { return }
        write { db in
            try db.comment(id, author: "owner", text: body)
            if db.item(id)?.status == .needsYou { try db.setStatus(id, .open, actor: "owner") }
        }
    }

    func comment(_ id: Int64, text: String) {
        let body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty else { return }
        write { db in try db.comment(id, author: "owner", text: body) }
    }

    func close(_ id: Int64, done: Bool, reason: String? = nil) {
        write { db in
            if done {
                let blocking = db.item(id)?.blockingLinks ?? []
                try db.setStatus(id, .done, actor: "owner", reason: blocking.isEmpty ? nil : (reason ?? L("bots.item.forceReason")),
                                 force: !blocking.isEmpty)
            } else {
                try db.setStatus(id, .canceled, actor: "owner", reason: reason ?? L("bots.item.cancelReason"))
            }
        }
    }

    private func write(_ body: @escaping (BotDatabase) throws -> Void) {
        queue.async { [weak self] in
            guard let self, let db = self.database() else { return }
            do {
                try body(db)
                DispatchQueue.main.async { self.lastError = nil }
            } catch {
                DispatchQueue.main.async { self.lastError = "\(error)" }
            }
            DispatchQueue.main.async {
                self.lastSignature = ""
                self.refresh()
                self.loadItemDetail()
            }
        }
    }

    /// 主人在窗口里切模式（整个机器人；until 为 nil = 一直这样，直到再切）。
    func setMode(_ bot: String, _ mode: BotMode?) {
        write { db in try db.setMode(bot: bot, mode: mode, by: "owner", reason: L("bots.mode.byWindow")) }
    }

    // MARK: 进入会话

    /// 在 CC Desk 里打开这个对话的会话（交互式，工作目录是家目录），可以看过程、插话。
    /// 会话文件不在家目录对应的项目目录里时（迁移前的老会话）先复制过来。
    func openConversation(_ home: BotHome, _ c: BotDatabase.Conversation) {
        guard let sid = c.sessionID, let model else { return }
        _ = BotRunner(cli: BotCLI()).ensureSession(sid, cwd: home.directory.path)
        let command = ClaudeAdapter().launchCommand() + " --resume " + sid
        _ = model.newSession(cwd: home.directory.path, kind: .claude, command: command, select: true)
        if let reveal = model.revealMainWindow { reveal() } else { NSApp.activate(ignoringOtherApps: true); model.openMainWindow?() }
    }

    /// 对话键说成人话：item:4 →「#4 标题」、slack:频道:线程 →「Slack 线程」、inbox:… →「收件箱：…」。
    func conversationLabel(_ key: String) -> String {
        if key.hasPrefix("item:"), let id = Int64(key.dropFirst(5)) {
            return "#\(id) " + (items.first { $0.id == id }?.title ?? L("bots.conv.item"))
        }
        if key.hasPrefix("inbox:") { return L("bots.conv.inbox", String(key.dropFirst(6))) }
        if key.hasPrefix("slack:") { return L("bots.conv.slack", String(key.split(separator: ":").last ?? "")) }
        return key
    }

    // MARK: 后台任务

    let serviceManager = BotServiceManager()

    /// 按 bot.toml 装好后台任务，结果显示在窗口里。
    func syncServices(_ home: BotHome) {
        queue.async { [weak self] in
            guard let self else { return }
            let msg: String
            do {
                let done = try self.serviceManager.sync(home)
                msg = done.isEmpty ? L("bots.services.upToDate") : done.joined(separator: "\n")
            } catch {
                msg = "\(error)"
            }
            DispatchQueue.main.async {
                self.serviceMessage = msg
                self.lastSignature = ""
                self.refresh()
            }
        }
    }

    func restartService(_ home: BotHome, _ name: String) {
        queue.async { [weak self] in
            guard let self else { return }
            let (_, msg) = self.serviceManager.restart(home, service: name)
            DispatchQueue.main.async {
                self.serviceMessage = msg
                self.lastSignature = ""
                self.refresh()
            }
        }
    }

    // MARK: 家目录

    func openFolder(_ home: BotHome) { NSWorkspace.shared.open(home.directory) }
    func openFile(_ url: URL) { NSWorkspace.shared.open(url) }

    /// 撤销家目录的一次提交（git revert）。冲突时放弃撤销并报错，不留半截状态。
    func revert(_ commit: Commit, in home: BotHome) {
        queue.async { [weak self] in
            let dir = home.directory
            let r = BotCLI.shellDefault(["git", "-c", "user.name=CC Desk", "-c", "user.email=ccdesk@localhost",
                                         "revert", "--no-edit", commit.sha], dir)
            if r.code != 0 { _ = BotCLI.shellDefault(["git", "revert", "--abort"], dir) }
            DispatchQueue.main.async {
                self?.lastError = r.code == 0 ? nil : L("bots.history.revertFailed", r.output.trimmingCharacters(in: .whitespacesAndNewlines))
                self?.lastSignature = ""
                self?.refresh()
            }
        }
    }

    static func gitHistory(_ dir: URL) -> [Commit] {
        guard FileManager.default.fileExists(atPath: dir.appendingPathComponent(".git").path) else { return [] }
        let r = BotCLI.shellDefault(["git", "log", "-15", "--date=format:%m-%d %H:%M", "--format=%x1e%h%x1f%ad%x1f%s", "--name-only"], dir)
        guard r.code == 0 else { return [] }
        return r.output.split(separator: "\u{1e}").compactMap { chunk in
            let lines = chunk.split(separator: "\n", omittingEmptySubsequences: true)
            guard let head = lines.first else { return nil }
            let parts = head.split(separator: "\u{1f}", omittingEmptySubsequences: false).map(String.init)
            guard parts.count == 3 else { return nil }
            return Commit(sha: parts[0], date: parts[1], subject: parts[2], files: lines.dropFirst().joined(separator: "、"))
        }
    }

    // MARK: 窗口

    func showWindow(select bot: String? = nil, item: Int64? = nil) {
        if let bot { selection = bot }
        if let item { selectedItem = item }
        if let window {
            if window.isMiniaturized { window.deminiaturize(nil) }
            window.makeKeyAndOrderFront(nil)
        } else {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1120, height: 700),
                                  styleMask: [.titled, .closable, .miniaturizable, .resizable],
                                  backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.isRestorable = false
            window.tabbingMode = .disallowed
            window.identifier = NSUserInterfaceItemIdentifier("bots")
            window.title = L("bots.title")
            window.minSize = NSSize(width: 860, height: 480)
            let content = NSHostingView(rootView: BotsView(bots: self).uiScaleRoot())
            content.sizingOptions = []
            window.contentView = content
            if !window.setFrameUsingName("CCDeskBots") { window.center() }
            window.setFrameAutosaveName("CCDeskBots")
            self.window = window
            window.makeKeyAndOrderFront(nil)
        }
        lastSignature = ""
        refresh()
        NSApp.activate(ignoringOtherApps: true)
    }
}
