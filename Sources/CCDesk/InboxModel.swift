import AppKit
import SwiftUI
import CCDeskCore

/// 收件箱（设计 §39）：每 2 秒看一次数据库里有没有新变化（只读 seq 更大的）；新的「待审批 / 需要你决定」弹通知并推送到
/// 手机。你的处理（批准回复、改过再回复、指示）转交给写入那一条的会话（还开着的终端会话；后台跑的定时任务就接着它那一轮的
/// 会话再跑一次），由它去真正回复；「不回复 / 标记已处理」只改本地状态。
/// 搜索查全部历史。只在主线程使用。
final class InboxModel: ObservableObject {
    enum Filter: String, CaseIterable {
        /// 要你出手的：待审批、需要你决定，以及等批准的会话。
        case attention
        case replied, skipped, all
    }

    @Published private(set) var items: [InboxItem] = []
    @Published var filter: Filter = .attention
    /// 按来源筛选（`Inbox.origin`：消息按平台，其余按写入它的）；nil 是全部。
    @Published var origin: String?
    @Published var selection: String?
    /// 搜索框里的词（非空时列表显示全部历史里的搜索结果）。
    @Published var query = "" {
        didSet { searchResults = query.trimmingCharacters(in: .whitespaces).isEmpty ? [] : (db?.search(query) ?? []) }
    }
    @Published private(set) var searchResults: [InboxItem] = []
    /// 已经转交给会话、等它处理的条目（这次运行期间）。
    @Published private(set) var handedOff: [String: Date] = [:]
    /// 各条的对话（看过的才读进来）。
    @Published private(set) var conversations: [String: [InboxMessage]] = [:]
    /// 交给后台任务、还在等它回答的条目 → 是否排在别的处理后面。
    @Published private(set) var awaiting: [String: Bool] = [:]

    weak var model: AppModel?
    private var db: InboxDatabase?
    private var byID: [String: InboxItem] = [:]
    private var seq: Int64 = 0
    private var noticeID: Int64 = 0
    private var timer: Timer?
    private var window: NSWindow?

    var attentionCount: Int { items.filter { Inbox.needsAttention($0.status) }.count }
    var origins: [String] { Array(Set(items.map(Inbox.origin))).sorted() }

    func start() {
        do {
            db = try InboxStore.open()
        } catch {
            AssistantDiag.log("inbox: cannot open the database: \(error)")
            return
        }
        reload()
        guard timer == nil else { return }
        let t = Timer(timeInterval: 2, repeats: true) { [weak self] _ in self?.poll() }
        t.tolerance = 0.5
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    /// 从头读一遍（启动时）：不提醒已经在的。
    private func reload() {
        guard let db else { return }
        byID = Dictionary(db.list().map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        seq = db.latestSeq
        noticeID = db.latestNoticeID
        publish()
    }

    private func poll() {
        guard let db else { return }
        let changes = db.changes(after: seq)
        seq = changes.seq
        for (item, deleted) in changes.items {
            let old = byID[item.id]
            if deleted {
                byID[item.id] = nil
                continue
            }
            byID[item.id] = item
            if Inbox.becameActionable(item, old: old) { remind(item) }
            if item.status != old?.status { handedOff[item.id] = nil }
        }
        let notices = db.notices(after: noticeID)
        noticeID = notices.last?.id ?? noticeID
        for (_, notice) in notices where Date().timeIntervalSince(notice.at) < 600 { remind(notice) }
        if !changes.items.isEmpty {
            publish()
            if !query.isEmpty { searchResults = db.search(query) }
        }
    }

    private func publish() {
        items = Inbox.sorted(Array(byID.values))
        if let selection, byID[selection] == nil, !selection.hasPrefix("session:") { self.selection = nil }
    }

    // MARK: 提醒

    private func remind(_ item: InboxItem) {
        // 「Slack · 张三：拟好了回复」；不是消息的按写入它的。
        let from = ([Inbox.origin(item)] + (item.platform != nil ? [item.sender].compactMap { $0 } : [])).joined(separator: " · ")
        let title = item.status == .draft ? L("inbox.notify.draft", from) : L("inbox.notify.needsYou", from)
        model?.notifier.postInbox(title: title, body: item.title, itemID: item.id)
        model?.push.notice(.notice(title: title, body: item.title, source: Inbox.origin(item), url: item.link), key: item.id)
        AssistantDiag.log("inbox: \(item.status.rawValue) from \(item.source)")
    }

    private func remind(_ notice: Inbox.Notice) {
        model?.notifier.postInbox(title: notice.title, body: notice.body, itemID: nil)
        model?.push.notice(.notice(title: notice.title, body: notice.body, source: "CC Desk", url: notice.link),
                           key: notice.title)
    }

    // MARK: 写入（CC Desk 自己的条目，如定时任务）

    func add(_ item: InboxItem) {
        do {
            try db?.save(item)
        } catch {
            AssistantDiag.log("inbox: write failed: \(error)")
        }
        poll()
    }

    // MARK: 你的处理

    /// 写入它的会话还在（或是后台任务写的）：可以把回复 / 指示交给它。
    func canRespond(_ item: InboxItem) -> Bool {
        assumeRespondable || terminal(for: item) != nil || model?.scheduler.canHandOff(item) == true
    }

    /// 截图检查界面时（`--inbox-snapshot`）当作会话都还在。
    var assumeRespondable = false

    /// 截图检查界面时直接读一遍数据库。
    func loadForSnapshot() {
        db = try? InboxStore.open()
        reload()
    }

    private func terminal(for item: InboxItem) -> EmbeddedTerminal? {
        guard let id = item.terminalID.flatMap(UUID.init(uuidString:)) else { return nil }
        return model?.pool.terminal(id)
    }

    /// 把回复（批准 / 改过的）或你的话交给那个会话：开着的终端会话直接发进去（它正忙时排在它的输入队列里）；
    /// 后台任务写的接着那个会话再跑一次，它的回答回到这一条的对话里。你说的也记进对话。
    func respond(_ item: InboxItem, _ response: Inbox.Response) {
        let text = Inbox.message(response, for: item)
        if let terminal = terminal(for: item) {
            terminal.send(text: text, submit: true)
        } else if let handOff = model?.scheduler.handOff(item, message: text) {
            awaiting[item.id] = handOff == .queued
        } else {
            return
        }
        switch response {
        case .send(let reply): addMessage(InboxMessage(itemID: item.id, role: .you, text: L("inbox.chat.approved", reply)))
        case .instruct(let words): addMessage(InboxMessage(itemID: item.id, role: .you, text: words))
        }
        handedOff[item.id] = Date()
        AssistantDiag.log("inbox: handed \(response.isSend ? "reply" : "instruction") to session for \(item.source)")
    }

    /// 这一条的对话（第一次看时从数据库读）。
    func messages(for id: String) -> [InboxMessage] {
        if let cached = conversations[id] { return cached }
        let loaded = db?.messages(for: id) ?? []
        DispatchQueue.main.async { [weak self] in
            if self?.conversations[id] == nil { self?.conversations[id] = loaded }
        }
        return loaded
    }

    private func addMessage(_ message: InboxMessage) {
        var saved = message
        do {
            if let db { saved = try db.addMessage(message) }
        } catch {
            AssistantDiag.log("inbox: cannot save a message: \(error)")
        }
        if conversations[message.itemID] != nil {
            conversations[message.itemID]?.append(saved)
        } else {
            conversations[message.itemID] = db?.messages(for: message.itemID) ?? [saved]
        }
    }

    /// 后台任务处理完你的话：回答记进对话；你没在看这一条时提醒一下。
    func agentReplied(_ id: String, text: String, failed: Bool) {
        awaiting[id] = nil
        let body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        addMessage(InboxMessage(itemID: id, role: failed ? .error : .agent,
                                text: failed ? L("inbox.chat.failed", body) : (body.isEmpty ? L("inbox.chat.empty") : body)))
        poll()
        let viewing = window?.isKeyWindow == true && selection == id
        if !viewing, let item = byID[id] {
            model?.notifier.postInbox(title: L("inbox.chat.notify", item.source), body: String(body.prefix(200)), itemID: id)
        }
    }

    func setStatus(_ item: InboxItem, _ status: InboxItem.Status) {
        var updated = item
        updated.status = status
        updated.updatedAt = Date()
        add(updated)
    }

    func delete(_ item: InboxItem) {
        try? db?.delete(item.id)
        poll()
    }

    func open(_ item: InboxItem) {
        guard let link = item.link, let url = URL(string: link) else { return }
        NSWorkspace.shared.open(url)
    }

    /// 转到写入它的会话（主窗口里选中）。
    func goToSession(_ item: InboxItem) {
        guard let id = item.terminalID.flatMap(UUID.init(uuidString:)), let model, let row = model.row(forTerminal: id) else { return }
        model.revealMainWindow?()
        model.activateRevealing(row)
    }

    // MARK: 窗口

    func showWindow(select id: String? = nil) {
        if let id, !id.isEmpty {
            selection = id
            if let item = byID[id] { filter = Inbox.needsAttention(item.status) ? .attention : .all }
        }
        if let window {
            if window.isMiniaturized { window.deminiaturize(nil) }
            window.makeKeyAndOrderFront(nil)
        } else if let model {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 980, height: 640),
                                  styleMask: [.titled, .closable, .miniaturizable, .resizable],
                                  backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.isRestorable = false
            window.tabbingMode = .disallowed
            window.identifier = NSUserInterfaceItemIdentifier("inbox")
            window.title = L("inbox.title")
            window.minSize = NSSize(width: 760, height: 440)
            let content = NSHostingView(rootView: InboxWindowContent(inbox: self, model: model).uiScaleRoot())
            content.sizingOptions = []
            window.contentView = content
            if !window.setFrameUsingName("CCDeskInbox") { window.center() }
            window.setFrameAutosaveName("CCDeskInbox")
            self.window = window
            window.makeKeyAndOrderFront(nil)
        }
        NSApp.activate(ignoringOtherApps: true)
    }
}

extension Inbox.Response {
    var isSend: Bool {
        if case .send = self { return true }
        return false
    }
}
