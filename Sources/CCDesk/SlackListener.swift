import Foundation
import CCDeskCore

/// Slack 实时消息（可选）：托管一个 `slackeye listen --mentions-or-dms` 进程，别人发来的私信 / @我 的消息记进收件箱
/// （状态「需要你」），收件箱照常弹通知。只读，不替你回复。随 App 启停；意外退出几秒后重启（逐次加长，最长 60 秒），
/// 凭据失效 / 配置不对（slackeye 自己报的）时不重启，在设置里显示原因。只在主线程使用。
final class SlackListener: ObservableObject {
    enum State: Equatable {
        case off, notInstalled, connecting, online(String?), failed(String)
    }

    @Published private(set) var state: State = .off
    weak var model: AppModel? { didSet { sessions.model = model } }
    /// 你在 Mac 上开的会话停下来时发到 Slack、把你的回话送回去。
    let sessions = SlackSessionBridge()
    private var process: Process?
    private var buffer = Data()
    private var fatal: String?
    private var restarts = 0
    private var startedAt = Date()
    /// 连续几次一启动就退出（没连上过）。
    private var crashes = 0
    private var generation = 0

    var enabled: Bool {
        get { UserDefaults.standard.bool(forKey: SlackListen.enabledKey) }
        set {
            UserDefaults.standard.set(newValue, forKey: SlackListen.enabledKey)
            newValue ? start() : stop()
        }
    }

    func start() {
        guard enabled, process == nil else { return }
        guard let path = SlackListen.executable() else {
            state = .notInstalled
            return
        }
        if let db = model?.inbox.db {
            let tidy = SlackListen.consolidated(db.list(status: .needsYou, source: "Slack"))
            for item in tidy.save { _ = try? db.save(item) }
            for id in tidy.delete { try? db.delete(id) }
        }
        generation += 1
        let run = generation
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        let files = NSHomeDirectory() + "/.cc-desk/slack-files"
        try? FileManager.default.createDirectory(atPath: files, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        for stale in SlackListen.staleFiles(in: files) { try? FileManager.default.removeItem(atPath: stale) }
        p.arguments = SlackListen.arguments(downloadDirectory: files)
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        p.standardInput = FileHandle.nullDevice
        out.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty else { return }
            DispatchQueue.main.async { self?.received(data, run: run) }
        }
        p.terminationHandler = { [weak self] finished in
            out.fileHandleForReading.readabilityHandler = nil
            DispatchQueue.main.async { self?.exited(status: finished.terminationStatus, run: run) }
        }
        fatal = nil
        buffer = Data()
        do {
            try p.run()
            process = p
            startedAt = Date()
            state = .connecting
            AssistantDiag.log("slack listen: started pid=\(p.processIdentifier)")
        } catch {
            state = .failed(error.localizedDescription)
        }
    }

    func stop() {
        generation += 1
        process?.terminate()
        process = nil
        state = .off
    }

    private func received(_ data: Data, run: Int) {
        guard run == generation else { return }
        buffer.append(data)
        while let newline = buffer.firstIndex(of: 0x0A) {
            let line = String(decoding: buffer[buffer.startIndex..<newline], as: UTF8.self)
            buffer.removeSubrange(buffer.startIndex...newline)
            handle(line)
        }
    }

    private func handle(_ line: String) {
        switch SlackListen.parse(line: line) {
        case .connected(let workspace):
            restarts = 0
            crashes = 0
            state = .online(workspace)
        case .fatal(let reason):
            fatal = reason
        case .message(let message):
            // 你自己说的话：只接到这段对话还没处理的那一条上（让对话完整），不新建、不提醒。
            if message.fromSelf {
                if handleConfirmReply(message) { return }
                if handleCommandThread(message) { return }
                if sessions.handleReply(message) { return }
                if SlackListen.commandsEnabled(), let command = SlackListen.command(in: message) {
                    return startCommand(message, command: command)
                }
                guard let db = model?.inbox.db,
                      let open = SlackListen.openItem(for: message, among: db.list(status: .needsYou, source: "Slack")) else { return }
                _ = try? db.save(SlackListen.mergingOwn(message, into: open))
                return
            }
            guard let item = SlackListen.inboxItem(for: message), let db = model?.inbox.db else { return }
            // slack-watch 已经记过（可能已经处理了）的不覆盖。
            guard db.item(item.id) == nil else { return }
            // 同一个线程 / 同一个人（私信直接聊，7 天内）/ 同一段群聊（不在线程中，10 分钟内）的话回到原来那条：有会话在管的，并进去并交给那个会话接着处理
            // （上下文都在）；没有会话的，并进去、重新标成「需要你」。不再每条各记各的、每次新开会话。
            if let home = SlackListen.homeItem(for: message, among: db.list(source: "Slack")),
               var merged = SlackListen.merging(message, into: home) {
                let sender = message.userName ?? message.user
                if let inbox = model?.inbox, inbox.hasSession(home) {  // 终端会话，或在机器人手里（机器人的没有 terminalID）
                    _ = try? db.save(merged)
                    // 对方可能连着发好几条：等他说完（停 45 秒，最多 3 分钟）再一起交给会话。
                    let words = (message.textPlain ?? message.text).trimmingCharacters(in: .whitespacesAndNewlines)
                    whenDone(talking: "session:" + merged.id, text: words) { [weak self] texts in
                        guard let inbox = self?.model?.inbox, let latest = inbox.db?.item(merged.id) else { return }
                        inbox.respond(latest, .incoming(from: sender, text: texts.joined(separator: "\n")))
                        AssistantDiag.log("slack: \(texts.count) message(s) back to the session of \(latest.id)")
                    }
                } else {
                    merged.status = .needsYou
                    merged.terminalID = nil
                    _ = try? db.save(merged)
                }
                findTodoWhenDone(message, itemID: merged.id)
                if InboxModel.autoMode == .off { notifyWhenDone(merged.id) } else { triageWhenDone(merged.id, text: message.textPlain ?? message.text) }
                return
            }
            // 同一个会话里还有没处理的：并进那一条，再提醒一次（收件箱只在一条新出现时提醒）。
            if let open = SlackListen.openItem(for: message, among: db.list(status: .needsYou, source: "Slack")),
               let merged = SlackListen.merging(message, into: open) {
                _ = try? db.save(merged)
                findTodoWhenDone(message, itemID: merged.id)
                if InboxModel.autoMode == .off { notifyWhenDone(merged.id) } else { triageWhenDone(merged.id, text: message.textPlain ?? message.text) }
            } else {
                _ = try? db.save(item)
                findTodoWhenDone(message, itemID: item.id)
                triageWhenDone(item.id, text: message.textPlain ?? message.text)
            }
        case .reactionRemoved(let reaction, let channel, let ts):
            handleConfirmReaction(reaction, channel: channel, ts: ts)
        case nil:
            break
        }
    }

    // MARK: 等对方说完

    private var bursts: [String: SlackListen.Burst] = [:]
    private var burstWork: [String: DispatchWorkItem] = [:]

    /// 同一段对话里连着来的消息攒起来，对方停下来（或等够 3 分钟）再一起处理；key 区分不同的对话和用途。
    private func whenDone(talking key: String, text: String?, now: Date = Date(), _ action: @escaping ([String]) -> Void) {
        var burst = bursts[key] ?? SlackListen.Burst(text: nil, at: now)
        burst.add(text, at: now)
        bursts[key] = burst
        burstWork[key]?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, let done = self.bursts.removeValue(forKey: key) else { return }
            self.burstWork[key] = nil
            action(done.texts)
        }
        burstWork[key] = work
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0, burst.dueAt.timeIntervalSince(now)), execute: work)
    }

    /// 新消息并进已有一条后的提醒：对方说完了只提醒一次。
    private func notifyWhenDone(_ itemID: String) {
        whenDone(talking: "notify:" + itemID, text: nil) { [weak self] _ in
            guard let self, let item = self.model?.inbox.db?.item(itemID) else { return }
            let from = ["Slack", item.sender].compactMap { $0 }.joined(separator: " · ")
            self.model?.notifier.postInbox(title: L("inbox.notify.needsYou", from), body: item.title, itemID: item.id,
                                           aiActions: InboxModel.offersAI(item))
        }
    }

    /// 开了「自动交给助理」时：对方说完（停 45 秒，最多 3 分钟）再交给助理分类处理。
    private func triageWhenDone(_ itemID: String, text: String) {
        guard InboxModel.autoMode != .off else { return }
        whenDone(talking: "triage:" + itemID, text: text) { [weak self] _ in
            guard let inbox = self?.model?.inbox, let latest = inbox.db?.item(itemID) else { return }
            inbox.autoTriage(latest)
        }
    }

    /// 识别待办要调一次模型：对方说完了再看整段对话一次，不每条都调。
    private func findTodoWhenDone(_ message: SlackListen.Message, itemID: String) {
        whenDone(talking: "todo:" + itemID, text: nil) { [weak self] _ in self?.findTodo(in: message, itemID: itemID) }
    }

    /// 看这条消息是不是在让你做事（开了「自动识别待办」时），是就记在那一条上。
    private func findTodo(in message: SlackListen.Message, itemID: String) {
        guard InboxTodoExtractor.enabled else { return }
        // 看整段对话（同一会话里连着发的几句），归纳成一件事；每来一句重新归纳一次，替换原来的。
        let conversation = model?.inbox.db?.item(itemID).map { Inbox.threadEntries($0.body).map(\.text).joined(separator: "\n") }
        InboxTodoExtractor.extract(from: conversation ?? message.textPlain ?? message.text, sender: message.userName) { [weak self] found in
            guard let found, let db = self?.model?.inbox.db, var item = db.item(itemID) else { return }
            item.todo = found.todo
            item.todoDue = found.due ?? ""
            item.todoDoneAt = ""
            _ = try? db.save(item)
            AssistantDiag.log("inbox todo: found one in \(itemID) due=\(found.due ?? "-")")
        }
    }

    private func exited(status: Int32, run: Int) {
        guard run == generation else { return }
        process = nil
        AssistantDiag.log("slack listen: exited status=\(status) fatal=\(fatal ?? "-")")
        guard enabled else { return state = .off }
        if let fatal { return state = .failed(fatal) }
        guard status != 0 else { return state = .off }
        // 一启动就退出、连续三次：多半是可执行文件坏了（比如运行中被覆盖，macOS 会直接杀掉），不再重启。
        crashes = Date().timeIntervalSince(startedAt) < 3 ? crashes + 1 : 0
        if crashes >= 3 { return state = .failed(L("settings.slack.state.broken")) }
        restarts += 1
        state = .connecting
        let delay = min(60.0, 5.0 * Double(restarts))
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, run == self.generation else { return }
            self.start()
        }
    }
}
