import AppKit
import CCDeskCore

/// 空闲休眠（判断规则见 CCDeskCore 的 IdleSleep）：每分钟看一遍，空闲太久、不在眼前的 Claude 会话发 SIGTERM 让它正常退出，
/// 终端里留下 shell，侧栏这一行由「已结束」的机制保留下来、显示「休眠」；选中它时在原终端里接上。
/// 用 SIGTERM 而不是 `/exit`：`/exit` 遇到未发送的反馈草稿会弹确认，按 Esc 会把草稿删掉。
extension AppModel {
    func isKeepAwake(_ terminal: UUID) -> Bool { keepAwakeTerminals.contains(terminal) }

    func setKeepAwake(_ terminal: UUID, _ on: Bool) {
        if on { keepAwakeTerminals.insert(terminal) } else { keepAwakeTerminals.remove(terminal) }
        UserDefaults.standard.set(keepAwakeTerminals.map(\.uuidString).sorted(), forKey: "keepAwakeTerminals")
    }

    func setAsleep(_ terminal: UUID, _ session: AsleepSession?) {
        asleepTerminals[terminal] = session
        AsleepStore.save(asleepTerminals)
    }

    func sleepIdleSessions(now: Date = Date()) {
        let minutes = IdleSleep.minutes()
        guard minutes > 0 else { return }
        let visible = Set(panes.layout.leaves).union(selectedTerminalID.map { [$0] } ?? [])
            .union(pool.terminals.map(\.id).filter { detachedWindows.owns($0) })
        let reserved = Set(scheduler.tasks.compactMap { task in task.reusesSession ? task.session.flatMap(UUID.init(uuidString:)) : nil })
        for tid in visible { lastSeenTerminals[tid] = now }
        let dryRun = UserDefaults.standard.bool(forKey: "idleSleepDryRun")
        func skip(_ session: AgentSession, _ why: String) {
            if dryRun, session.kind == .claude, session.host.isEmbedded { AssistantDiag.log("idle sleep (dry run): skip \(why) cwd=\(session.cwd)") }
        }
        for session in sessions {
            guard case .embedded(let tid) = session.host else { continue }
            guard IdleSleep.eligible(session, visible: visible.contains(tid), keepAwake: isKeepAwake(tid),
                                     reservedByTask: reserved.contains(tid)) else {
                skip(session, "status=\(session.status) bg=\(session.backgroundWork) visible=\(visible.contains(tid)) keep=\(isKeepAwake(tid)) reserved=\(reserved.contains(tid))")
                continue
            }
            guard let pid = session.pid, let sid = session.sessionID, let terminal = pool.terminal(tid),
                  let url = IdleSleep.transcriptURL(sessionID: sid), let tail = IdleSleep.transcriptTail(at: url) else {
                skip(session, "no transcript"); continue
            }
            let last = IdleSleep.lastMessageTime(transcriptTail: tail)
            guard IdleSleep.idleLongEnough(lastMessage: last, lastSeen: lastSeenTerminals[tid], now: now,
                                           threshold: TimeInterval(minutes * 60)) else {
                skip(session, "recent last=\(last.map { "\($0)" } ?? "nil") seen=\(lastSeenTerminals[tid].map { "\($0)" } ?? "nil")"); continue
            }
            let screen = terminal.currentScreenText()
            guard IdleSleep.screenAllowsSleep(screen) else {
                skip(session, "screen bottom=\(screen.split(separator: "\n").suffix(4).joined(separator: " | "))"); continue
            }
            guard !IdleSleep.hasLiveSchedule(transcriptTail: tail, now: now) else { skip(session, "schedule"); continue }
            guard NativeProcessReader.executablePath(pid: pid)?.contains("claude") == true else { continue }
            // 排查用：`defaults write <bundle id> idleSleepDryRun -bool YES` 时只记日志不动手。
            if dryRun {
                AssistantDiag.log("idle sleep (dry run): would sleep \(tid.uuidString) session=\(sid) pid=\(pid) cwd=\(session.cwd)")
                continue
            }
            putToSleep(tid, sessionID: sid, kind: session.kind, pid: pid, lastActive: last, now: now)
        }
    }

    private func putToSleep(_ tid: UUID, sessionID: String, kind: AgentKind, pid: Int32, lastActive: Date?, now: Date = Date()) {
        setAsleep(tid, AsleepSession(sessionID: sessionID, kind: kind, at: now, lastActive: lastActive))
        AssistantDiag.log("idle sleep: \(tid.uuidString) session=\(sessionID) pid=\(pid)")
        kill(pid, SIGTERM)
    }

    /// 右键「立即休眠」：空闲的 Claude 会话才可以（处理中 / 等批准的不行）。
    func canSleepNow(_ row: SidebarRow) -> Bool {
        let s = row.session
        guard case .embedded = s.host, s.kind == .claude, s.pid != nil, s.sessionID != nil else { return false }
        return s.status == .idle && !s.backgroundWork
    }

    /// 手动休眠：不管空闲了多久、是否标了常驻；但输入框里有没发的字、有在跑的子 agent / 后台任务、或有定时循环时先问一声。
    func sleepNow(_ row: SidebarRow) {
        guard canSleepNow(row), case .embedded(let tid) = row.session.host, let pid = row.session.pid,
              let sid = row.session.sessionID, let terminal = pool.terminal(tid),
              NativeProcessReader.executablePath(pid: pid)?.contains("claude") == true else { return }
        let tail = IdleSleep.transcriptURL(sessionID: sid).flatMap { IdleSleep.transcriptTail(at: $0) } ?? ""
        let busyScreen = !IdleSleep.screenAllowsSleep(terminal.currentScreenText())
        let schedule = IdleSleep.hasLiveSchedule(transcriptTail: tail, now: Date())
        if busyScreen || schedule {
            let reason = schedule ? L("sleep.confirm.schedule") : L("sleep.confirm.busy")
            guard confirm(L("sleep.confirm.title", row.displayName), reason) else { return }
        }
        putToSleep(tid, sessionID: sid, kind: row.session.kind, pid: pid,
                   lastActive: IdleSleep.lastMessageTime(transcriptTail: tail))
        poll()
    }

    /// 选中了休眠的会话：等它的 claude 已经退出（行是「已结束」）就在原终端里接上。
    func wakeIfAsleep(_ terminal: UUID) {
        guard asleepTerminals[terminal] != nil, let row = row(forTerminal: terminal), row.session.status == .ended else { return }
        AssistantDiag.log("idle sleep: waking \(terminal.uuidString)")
        resumeEnded(row)
    }

    /// App 启动：把休眠的终端重新登记成「已结束」（里面只剩 shell），侧栏照旧显示「休眠」；终端已经不在的忘掉。
    func restoreAsleep() {
        for (tid, var asleep) in asleepTerminals {
            guard pool.terminal(tid) != nil else {
                setAsleep(tid, nil)
                continue
            }
            // 旧记录没有「最后活动时间」：从对话记录里补上。
            if asleep.lastActive == nil,
               let tail = IdleSleep.transcriptURL(sessionID: asleep.sessionID).flatMap({ IdleSleep.transcriptTail(at: $0) }),
               let last = IdleSleep.lastMessageTime(transcriptTail: tail) {
                asleep.lastActive = last
                setAsleep(tid, asleep)
            }
            if knownSessionIDs[tid] == nil, endedSessionIDs[tid] == nil {
                endedSessionIDs[tid] = EndedSession(id: asleep.sessionID, kind: asleep.kind, at: asleep.shownAt)
            }
        }
    }
}
