import Foundation
import CCDeskCore

/// 你在 Mac 上开的会话 ↔ Slack：你离开后会话停下来（等批准、提问、做完一轮），在 Slack 里给你自己发一条；
/// 你在那个 thread 里说的话送回会话，它的下一次停下也回到同一个 thread。跟「在 Slack 里确认」同一个开关。
/// 发什么、怎么认你的回答在 CCDeskCore（`SlackSession`）。只在主线程使用。
final class SlackSessionBridge {
    weak var model: AppModel?

    private struct Pending { let event: StatusEvent; let at: Date }
    /// 停下来时你还在电脑前的：离开后还停着再发。
    private var pending: [UUID: Pending] = [:]
    /// 这一轮是你从 Slack 里说的：停下来时不管人在不在都回到 thread 里。
    private var fromSlack: Set<UUID> = []
    /// 最近一次发到 Slack、看得到内容的那次等批准的编号：你回「批准」时必须还是这一次。
    private var shown: [UUID: Int] = [:]
    /// 一个终端的消息按顺序发（第一条发出去才有 thread）。
    private let queue = DispatchQueue(label: "cc-desk.slack-session", qos: .userInitiated)
    private static let handledKey = "slackSessionHandled"

    private var threads: [String: String] {
        get { UserDefaults.standard.dictionary(forKey: SlackSession.threadsKey) as? [String: String] ?? [:] }
        set { UserDefaults.standard.set(newValue, forKey: SlackSession.threadsKey) }
    }

    private var active: Bool {
        guard let slack = model?.slack else { return false }
        return slack.enabled && slack.confirmsInSlack && SlackListen.executable() != nil
    }

    /// 设了「完成时不提醒」的会话，这一轮是从 Slack 里说的也要回。
    func expectsReply(_ terminal: UUID) -> Bool { fromSlack.contains(terminal) }

    // MARK: 会话停下来

    /// 每次轮询调用。`push` 是要推送到手机的事件：发到 Slack 的那些等拿到链接再推，手机上点开直接到那条。
    func observe(events: [StatusEvent], push: [StatusEvent], rows: [SidebarRow], presence known: PushPresence?) {
        guard let model else { return }
        guard active else {
            pending = [:]
            return model.push.handle(push, rows: rows, presence: known)
        }
        guard !events.isEmpty || !push.isEmpty || !pending.isEmpty else { return }
        let presence = known ?? PresenceProbe.current()
        let away = PushPolicy.isAway(presence)
        var direct = push
        let now = Date()
        for event in events {
            guard let row = rows.first(where: { $0.id == event.sessionKey }), let tid = row.session.host.terminalID,
                  row.session.kind.isAgent, !handledElsewhere(tid) else { continue }
            pending[tid] = nil
            guard away || fromSlack.contains(tid) else {
                pending[tid] = Pending(event: event, at: now)
                continue
            }
            let pushes = push.contains(event)
            direct.removeAll { $0 == event }
            post(event, row: row, terminal: tid) { [weak model] link in
                if pushes { model?.push.handle([event], rows: rows, presence: presence, link: link) }
            }
        }
        model.push.handle(direct, rows: rows, presence: presence)
        for (tid, waiting) in pending {
            guard let row = rows.first(where: { $0.session.host.terminalID == tid }),
                  SlackSession.stillStopped(waiting.event.kind, status: row.session.status, since: waiting.at, now: now) else {
                pending[tid] = nil
                continue
            }
            guard away else { continue }
            pending[tid] = nil
            // 停下来那一刻已经推送过了，这里只补发到 Slack。
            post(waiting.event, row: row, terminal: tid) { _ in }
        }
    }

    /// 处理 Slack 消息的会话自己会在原来的 thread 里说话，不重复发。
    private func handledElsewhere(_ terminal: UUID) -> Bool {
        model?.inbox.items.contains { $0.id.hasPrefix("slack:") && $0.terminalID == terminal.uuidString } ?? false
    }

    private func post(_ event: StatusEvent, row: SidebarRow, terminal tid: UUID, completion: @escaping (String?) -> Void) {
        if event.kind == .finished { fromSlack.remove(tid) }
        // 等一下再读：批准框刚出现时屏幕可能还没画完，会话记录也可能差最后一条。
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self, let model = self.model else { return completion(nil) }
            self.stop(event, row: row, terminal: tid) { stop in
                if case .approval(.some) = stop, let episode = model.waitingEpisodes.episode(row.id)?.id {
                    self.shown[tid] = episode
                } else {
                    self.shown[tid] = nil
                }
                self.send(SlackSession.text(name: row.notificationName, project: row.groupTitle, stop: stop), terminal: tid) { link in
                    AssistantDiag.log("slack session: \(event.kind) \(link == nil ? "not sent" : "sent")")
                    completion(link)
                }
            }
        }
    }

    private func stop(_ event: StatusEvent, row: SidebarRow, terminal tid: UUID, completion: @escaping (SlackSession.Stop) -> Void) {
        let screen = model?.pool.terminal(tid)?.currentScreenText() ?? ""
        let kind = row.session.kind
        let waiting = WaitingKind.of(reason: event.reason, agent: kind)
        if event.kind == .needsInput, waiting == .approval {
            // Codex 上报的原因就是要执行的命令。
            return completion(.approval(dialog: SlackSession.dialog(screen: screen) ?? WaitingKind.detail(reason: event.reason, agent: kind)))
        }
        if event.kind == .needsInput, waiting == .other { return completion(.other(SlackSession.bottom(screen: screen))) }
        let empty: SlackSession.Stop = event.kind == .finished ? .finished(nil) : .question(SlackSession.bottom(screen: screen))
        guard let sid = row.session.sessionID, let model else { return completion(empty) }
        model.locateTranscript(kind: kind, sessionID: sid) { url in
            guard let url else { return completion(empty) }
            DispatchQueue.global(qos: .userInitiated).async {
                let tail = TranscriptReader.readTail(url)
                let stop: SlackSession.Stop = event.kind == .finished
                    ? .finished(SlackSession.lastWords(kind: kind, tail: tail))
                    : SlackSession.question(tail: tail).map { .question($0) } ?? empty
                DispatchQueue.main.async { completion(stop) }
            }
        }
    }

    /// 发到这个终端的 thread；还没有就给自己发一条私信开一个。completion 在主线程，给出那条消息的链接。
    private func send(_ text: String, terminal tid: UUID, completion: @escaping (String?) -> Void) {
        guard let tool = SlackListen.executable() else { return completion(nil) }
        queue.async { [weak self] in
            func run(_ args: [String]) -> String? {
                guard case .exited(let out) = ProcessRunner.capture(tool, args, environment: nil, cwd: nil, timeout: 30,
                                                                    maxOutputBytes: 200_000), out.status == 0 else { return nil }
                return out.stdout
            }
            let identity = run(["auth", "test"]).flatMap(SlackListen.identity(authTest:))
            let thread = DispatchQueue.main.sync { self.flatMap { SlackSession.thread(of: tid, in: $0.threads) } }
            var sent: (channel: String, ts: String)?
            if let thread {
                sent = run(["message", "send", "--thread-ts", thread.ts, "--", thread.channel, text]).flatMap(SlackListen.sentMessage(output:))
            } else if let identity {
                sent = run(["message", "send", "--", identity.userID, text]).flatMap(SlackListen.sentMessage(output:))
            }
            DispatchQueue.main.sync {
                if let sent, thread == nil, let self {
                    self.threads = SlackSession.threads(self.threads, adding: "\(sent.channel):\(sent.ts)", terminal: tid)
                }
                guard let sent, let workspace = identity?.workspace else { return completion(nil) }
                let link = SlackListen.permalink(workspace: workspace, channel: sent.channel, ts: sent.ts)
                completion(thread.map { "\(link)?thread_ts=\($0.ts)&cid=\(sent.channel)" } ?? link)
            }
        }
    }

    // MARK: 你在 thread 里回的话

    /// 是会话 thread 里的消息就返回 true（不再当普通消息处理）。
    func handleReply(_ message: SlackListen.Message) -> Bool {
        guard message.fromSelf else { return false }
        guard let thread = message.threadTS, thread != message.ts else {
            // 刚发出去的第一条会从监听里回来：不当成你说的话。
            return threads["\(message.channel):\(message.ts)"] != nil
        }
        guard let tid = threads["\(message.channel):\(thread)"].flatMap(UUID.init(uuidString:)) else { return false }
        let words = (message.textPlain ?? message.text).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !words.isEmpty, !SlackListen.isAgentMessage(words) else { return true }
        // 断线重连会把最近的消息再推一遍：同一句话只送一次。
        let key = "\(message.channel):\(message.ts)"
        let handled = UserDefaults.standard.stringArray(forKey: Self.handledKey) ?? []
        guard !handled.contains(key) else { return true }
        UserDefaults.standard.set(Array((handled + [key]).suffix(200)), forKey: Self.handledKey)
        deliver(words, terminal: tid)
        return true
    }

    private func say(_ text: String, terminal tid: UUID) {
        send("\(SlackListen.agentMark) \(text)", terminal: tid) { _ in }
    }

    private func deliver(_ words: String, terminal tid: UUID) {
        guard let model, let terminal = model.pool.terminal(tid), let row = model.row(forTerminal: tid), row.session.kind.isAgent else {
            AssistantDiag.log("slack session: reply -> gone")
            return say(L("slack.session.gone"), terminal: tid)
        }
        pending[tid] = nil
        AssistantDiag.log("slack session: reply -> \(row.session.status.rank)")
        switch row.session.status {
        case .waiting where row.session.waitingKind == .approval:
            let answer = SlackSession.approvalAnswer(words)
            if answer == .approve {
                // 只批准你在 Slack 里看到的那一次；已经换成别的请求了就把现在的发出来。
                guard let episode = model.waitingEpisodes.episode(row.id), shown[tid] == episode.id else {
                    say(L("slack.session.changed"), terminal: tid)
                    return post(StatusEvent(kind: .needsInput, sessionKey: row.id, title: "", body: "",
                                            reason: model.waitingEpisodes.episode(row.id)?.reason), row: row, terminal: tid) { _ in }
                }
            }
            fromSlack.insert(tid)
            shown[tid] = nil
            terminal.respondToPermission(approve: answer == .approve)
            model.clearUnread(row.id)
            switch answer {
            case .approve: say(L("slack.session.approved"), terminal: tid)
            case .deny: say(L("slack.session.denied"), terminal: tid)
            case .words(let text): sendWhenReady(text, terminal: tid)
            }
        case .waiting:
            // 提问：先退出选择框，再把你的话发进去（会话看得到自己问了什么）。
            fromSlack.insert(tid)
            terminal.respondToPermission(approve: false)
            sendWhenReady(L("slack.session.answer", words), terminal: tid)
        case .ended:
            // 休眠 / 已结束：先接上，起来了再发。
            fromSlack.insert(tid)
            model.resumeEnded(row)
            sendWhenReady(words, terminal: tid, timeout: 60, settle: 2)
        default:
            fromSlack.insert(tid)
            terminal.send(text: words, submit: true)
        }
    }

    /// 等会话能收话了（不再等批准 / 提问，或已经接上）再发；等不到就在 thread 里说一声。
    private func sendWhenReady(_ text: String, terminal tid: UUID, timeout: TimeInterval = 15, settle: TimeInterval = 0.5) {
        let deadline = Date().addingTimeInterval(timeout)
        func check() {
            guard let model, let terminal = model.pool.terminal(tid), let status = model.row(forTerminal: tid)?.session.status else {
                return say(L("slack.session.gone"), terminal: tid)
            }
            if status == .idle || status == .working {
                DispatchQueue.main.asyncAfter(deadline: .now() + settle) { terminal.send(text: text, submit: true) }
            } else if Date() > deadline {
                AssistantDiag.log("slack session: reply not delivered")
                say(L("slack.session.undelivered"), terminal: tid)
            } else {
                model.poll()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { check() }
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { check() }
    }
}
