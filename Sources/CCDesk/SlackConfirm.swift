import Foundation
import CCDeskCore

/// 在 Slack 里确认（设置里可开）：收件箱来了别人的消息、要往手机推送时，用你自己的账号给你自己发一条私信，
/// 你点一下那条下面的 🤖 / 📝 / 🔕（或回 1 / 2 / 3），就在这台 Mac 上启动 AI 自动回复 / AI 拟回复，或把它标成已忽略。回话由 Slack 实时监听带回来（SlackListener）。
/// 文字和解析在 CCDeskCore（`SlackListen`）；这里只跑 slackeye、记下哪条私信对应哪个条目。只在主线程使用。
extension SlackListener {
    var confirmsInSlack: Bool {
        get { UserDefaults.standard.bool(forKey: SlackListen.confirmKey) }
        set { UserDefaults.standard.set(newValue, forKey: SlackListen.confirmKey) }
    }

    private var pendingConfirms: [String: String] {
        get { UserDefaults.standard.dictionary(forKey: SlackListen.confirmPendingKey) as? [String: String] ?? [:] }
        set { UserDefaults.standard.set(newValue, forKey: SlackListen.confirmPendingKey) }
    }

    /// 发确认私信；completion 在主线程，给出那条私信的链接（发不出去时是 nil，照常只推送）。
    func confirm(_ item: InboxItem, completion: @escaping (String?) -> Void) {
        guard enabled, confirmsInSlack, let tool = SlackListen.executable() else { return completion(nil) }
        let text = SlackListen.confirmText(for: item)
        DispatchQueue.global(qos: .userInitiated).async {
            func run(_ args: [String]) -> String? {
                guard case .exited(let out) = ProcessRunner.capture(tool, args, environment: nil, cwd: nil, timeout: 30,
                                                                    maxOutputBytes: 200_000), out.status == 0 else { return nil }
                return out.stdout
            }
            var link: String?
            var sent: (channel: String, ts: String)?
            if let identity = run(["auth", "test"]).flatMap(SlackListen.identity(authTest:)),
               let message = run(["message", "send", "--", identity.userID, text]).flatMap(SlackListen.sentMessage(output:)) {
                sent = message
                // 两个表情当按钮：你点一下就是把它点掉，监听收到后启动对应的 AI。
                for reaction in SlackListen.confirmReactions {
                    _ = run(["message", "react", "add", message.channel, message.ts, reaction.name])
                }
                link = identity.workspace.map { SlackListen.permalink(workspace: $0, channel: message.channel, ts: message.ts) }
            }
            DispatchQueue.main.async {
                AssistantDiag.log("slack confirm: \(sent == nil ? "not sent" : "sent")")
                if let sent {
                    self.pendingConfirms = SlackListen.pending(self.pendingConfirms, adding: sent.ts, itemID: item.id)
                }
                completion(link)
            }
        }
    }

    /// 你自己 @自己 交代的事：记进收件箱，开一个会话去做（做完由会话写汇报、提醒你）；在原消息上点个 👀 表示收到了。
    func startCommand(_ message: SlackListen.Message, command: String) {
        guard let inbox = model?.inbox, let db = inbox.db else { return }
        let item = SlackListen.commandItem(for: message, command: command)
        // 断线重连会把最近的消息再推一遍：已经接过的不再开。
        guard db.item(item.id) == nil, (try? db.save(item)) != nil else { return }
        let known = UserDefaults.standard.stringArray(forKey: SlackListen.commandItemsKey) ?? []
        UserDefaults.standard.set(Array((known + [item.id]).suffix(100)), forKey: SlackListen.commandItemsKey)
        var threads = UserDefaults.standard.dictionary(forKey: SlackListen.commandThreadsKey) as? [String: String] ?? [:]
        threads[SlackListen.threadKey(message)] = item.id
        if threads.count > 100 { threads = threads.filter { known.suffix(99).contains($0.value) || $0.value == item.id } }
        UserDefaults.standard.set(threads, forKey: SlackListen.commandThreadsKey)
        inbox.askAI(item, .command)
        AssistantDiag.log("slack command: started for \(item.id)")
        guard let tool = SlackListen.executable() else { return }
        DispatchQueue.global(qos: .utility).async {
            _ = ProcessRunner.capture(tool, ["message", "react", "add", message.channel, message.ts, "eyes"],
                                      environment: nil, cwd: nil, timeout: 30, maxOutputBytes: 20_000)
        }
    }

    /// 你在交代事情的那个 thread 里接着说的话：转给做这件事的会话（休眠了会先接上），它在 thread 里回你。
    /// 会话自己发的（以 🤖 开头）不转。是这个 thread 里的话就返回 true（不再当普通消息处理）。
    func handleCommandThread(_ message: SlackListen.Message) -> Bool {
        guard let thread = message.threadTS, thread != message.ts else { return false }
        let commands = UserDefaults.standard.stringArray(forKey: SlackListen.commandItemsKey) ?? []
        let threads = UserDefaults.standard.dictionary(forKey: SlackListen.commandThreadsKey) as? [String: String] ?? [:]
        guard SlackListen.commandItem(inThread: "slack:\(message.channel):\(thread)", commands: commands, threads: threads) != nil
        else { return false }
        guard let id = SlackListen.commandThread(of: message, among: commands, threads: threads),
              let inbox = model?.inbox, let item = inbox.db?.item(id) else { return true }
        var words = message.textPlain ?? message.text
        if let me = message.userName, !me.isEmpty { words = words.replacingOccurrences(of: "@" + me, with: "") }
        words = words.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !words.isEmpty else { return true }
        inbox.respond(item, .followUp(words))
        AssistantDiag.log("slack command: follow-up for \(id)")
        if let tool = SlackListen.executable() {
            DispatchQueue.global(qos: .utility).async {
                _ = ProcessRunner.capture(tool, ["message", "react", "add", message.channel, message.ts, "eyes"],
                                          environment: nil, cwd: nil, timeout: 30, maxOutputBytes: 20_000)
            }
        }
        return true
    }

    /// 你自己发的一条消息是不是在回某条确认私信：是就启动 AI 并在那条下面回一句结果，返回 true（不再当普通消息处理）。
    func handleConfirmReply(_ message: SlackListen.Message) -> Bool {
        guard message.fromSelf, let thread = message.threadTS, pendingConfirms[thread] != nil else { return false }
        if let choice = SlackListen.confirmChoice(message.textPlain ?? message.text) {
            settleConfirm(thread: thread, channel: message.channel, choice: choice)
        }
        return true
    }

    /// 某条消息上的表情被点掉了：是待确认私信上的 🤖 / 📝 / 🔕 就照办。
    func handleConfirmReaction(_ reaction: String, channel: String, ts: String) {
        guard pendingConfirms[ts] != nil, let choice = SlackListen.confirmChoice(reaction: reaction) else { return }
        settleConfirm(thread: ts, channel: channel, choice: choice)
    }

    private func settleConfirm(thread: String, channel: String, choice: SlackListen.ConfirmChoice) {
        guard let itemID = pendingConfirms[thread] else { return }
        // 先清掉记录：下面收走剩下的表情也会触发「表情被点掉」，那时已经不算数了。
        pendingConfirms[thread] = nil
        let answer: String
        switch choice {
        case .skip:
            // 忽略：还没处理的才标成「已忽略」，已经回过 / 交给 AI 的不动。
            if let inbox = model?.inbox, let item = inbox.db?.item(itemID), item.status == .needsYou {
                inbox.setStatus(item, .skipped)
                answer = L("slack.confirm.skipped")
            } else {
                answer = L("slack.confirm.gone")
            }
        case .auto, .draft:
            let started = model?.inbox.askAI(id: itemID, choice == .auto ? .autoReply : .draft) ?? false
            answer = !started ? L("slack.confirm.gone")
                : choice == .auto ? L("slack.confirm.startedAuto") : L("slack.confirm.startedDraft")
        }
        AssistantDiag.log("slack confirm: \(choice) -> \(answer == L("slack.confirm.gone") ? "nothing to do" : "done")")
        guard let tool = SlackListen.executable() else { return }
        DispatchQueue.global(qos: .utility).async {
            func run(_ args: [String]) {
                _ = ProcessRunner.capture(tool, args, environment: nil, cwd: nil, timeout: 30, maxOutputBytes: 20_000)
            }
            run(["message", "send", "--thread-ts", thread, "--", channel, answer])
            for reaction in SlackListen.confirmReactions {
                run(["message", "react", "remove", channel, thread, reaction.name])
            }
        }
    }
}
