import AppKit
import CCDeskCore

/// 会话动作：选中 / 跳转、新建、恢复、关闭、结束外部进程、接管、历史恢复。
extension AppModel {
    func activate(_ row: SidebarRow) {
        clearUnread(row.id)
        switch row.session.host {
        case .embedded(let tid):
            selectedID = row.id
            // 已经选中的休眠会话再点一下也要接上（选中没变时 selectedID 的 didSet 不会去叫醒）。
            wakeIfAsleep(tid)
        case .terminalApp(let tty):
            if !Jumper.jumpToTerminalApp(tty: tty) {
                alertAutomationDenied()
            }
        case .vscode:
            Jumper.openInVSCode(cwd: row.session.cwd)
        case .other:
            if let pid = row.session.pid, let processes = lastProcesses,
               let appPath = HostApps.bundlePath(ofPID: pid, processes: processes) {
                NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: appPath),
                                                   configuration: NSWorkspace.OpenConfiguration())
            } else {
                alert(L("alert.cannotJump.title"), L("alert.cannotJump.message"))
            }
        case .missing:
            break
        case .background(let jobID):
            attachBackgroundJob(jobID, cwd: row.session.cwd)
        }
    }

    /// 后台任务：开一个终端 `claude attach <任务>` 接回（下一轮轮询起这一行就变成这个终端里的会话）。
    func attachBackgroundJob(_ jobID: String, cwd: String) {
        var isDir: ObjCBool = false
        let dir = FileManager.default.fileExists(atPath: cwd, isDirectory: &isDir) && isDir.boolValue ? cwd : NSHomeDirectory()
        AssistantDiag.log("attach background job \(jobID)")
        newSession(cwd: dir, kind: .claude, command: "claude attach \(ShellQuote.quote(jobID))", select: true)
    }

    /// 停止后台任务（`claude stop <任务>`：对话会保留，之后还能 attach / 从历史恢复）。在处理中时先确认。
    func stopBackgroundJob(_ row: SidebarRow) {
        guard case .background(let jobID) = row.session.host else { return }
        if row.session.status.isActive,
           !confirm(L("confirm.stopJob.title", row.displayName), L("confirm.stopJob.message", row.session.status.label)) { return }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var failure: String?
            if let exe = AssistantClient.shared.resolvedClaude() {
                var env = LaunchSpec.sanitizedEnvironment(base: ProcessInfo.processInfo.environment)
                if let path = exe.searchPath { env["PATH"] = path }
                switch ProcessRunner.run(exe.path, ["stop", jobID], environment: env, cwd: nil, timeout: 20) {
                case .finished: break
                case .failed(let message): failure = message
                case .timedOut: failure = L("mcp.check.timeout")
                }
            } else {
                failure = L("mcp.check.noClaude")
            }
            AssistantDiag.log("stop background job \(jobID) ok=\(failure == nil)")
            DispatchQueue.main.async {
                if let failure { self?.alert(L("alert.stopJob.failed"), failure) }
                self?.poll()
            }
        }
    }

    /// 把键盘焦点还给当前选中的内嵌终端（如关闭历史面板后）。
    func focusSelectedTerminal() {
        guard let id = selectedTerminalID, let terminal = pool.terminal(id) else { return }
        terminal.view.window?.makeFirstResponder(terminal.view)
    }

    /// 右侧「文件」页的「插入到终端」：把路径（在会话目录下时用相对路径，含空白等时加单引号）加一个空格写进
    /// 选中的内嵌终端的输入行，不回车，并把焦点交给终端。没有选中的内嵌终端时提示音。
    func insertPathIntoSelectedTerminal(_ path: String) {
        guard let id = selectedTerminalID, let terminal = pool.terminal(id) else { return NSSound.beep() }
        let cwd = selectedRow?.session.cwd
        let base = cwd.map { $0.hasSuffix("/") ? $0 : $0 + "/" }
        let text = base.flatMap { path.hasPrefix($0) ? String(path.dropFirst($0.count)) : nil } ?? path
        terminal.send(text: ShellQuote.quoteIfNeeded(text) + " ", submit: false)
        focusSelectedTerminal()
    }

    /// ⌘1–9：侧栏里从上到下醒着的会话（与按住 ⌘ 时侧栏上显示的编号一致）。
    func selectNumbered(index: Int) {
        let rows = numberedRows
        guard rows.indices.contains(index) else { return NSSound.beep() }
        activateRevealing(rows[index])
    }

    /// 轮询后记下 Claude 后台任务：存活的任务、新出现的停放关系（持久化，最多保留 200 条）。
    func noteClaudeJobs(liveJobs: [String: ClaudeBackgroundJobs.Job], parked: [String: String]) {
        claudeLiveJobs = liveJobs
        var aliases = parkedAliases
        for (original, target) in parked where aliases[original] != target { aliases[original] = target }
        guard aliases != parkedAliases else { return }
        if aliases.count > 200 { aliases = Dictionary(uniqueKeysWithValues: aliases.suffix(200).map { ($0.key, $0.value) }) }
        parkedAliases = aliases
        UserDefaults.standard.set(aliases, forKey: "claudeParkedAliases")
        AssistantDiag.log("claude parked aliases: \(aliases.count)")
    }

    /// 把备份里的 Claude 对话放回 `~/.claude/projects/<同样的相对路径>`（已存在时不动）。
    func restoreArchivedTranscript(_ archivedPath: String) -> Bool {
        let source = TranscriptArchive.Source(name: "claude", root: TranscriptIndex.defaultRoot)
        let archiveClaude = archiver.archiveRoot.appendingPathComponent(source.name).standardizedFileURL.path + "/"
        let path = URL(fileURLWithPath: archivedPath).standardizedFileURL.path
        guard path.hasPrefix(archiveClaude) else { return false }
        let original = source.root.appendingPathComponent(String(path.dropFirst(archiveClaude.count)))
        if FileManager.default.fileExists(atPath: original.path) { return true }
        let ok = TranscriptArchiver.cloneReplacing(URL(fileURLWithPath: archivedPath), to: original)
        AssistantDiag.log("archive: restored \(original.lastPathComponent) ok=\(ok)")
        return ok
    }

    /// 有对话记录的 Claude 会话（只缓存「有」：没有的可能稍后才写出来）。
    func claudeSessionHasTranscript(_ sid: String) -> Bool {
        if claudeTranscriptSeen.contains(sid) { return true }
        guard ClaudeTranscriptCheck.exists(sessionID: sid) else { return false }
        claudeTranscriptSeen.insert(sid)
        return true
    }

    /// 恢复某个会话的命令与实际恢复的会话 id。Claude 走 `ClaudeResume`（被停放过的接回后台任务）；其他 agent 照旧。
    func resumeCommand(kind: AgentKind, sessionID: String) -> (command: String, sessionID: String)? {
        if kind == .claude {
            return ClaudeResume.command(sessionID: sessionID, aliases: parkedAliases, liveJobs: claudeLiveJobs)
        }
        return AgentAdapters.adapter(for: kind).map { ($0.resumeCommand(sessionID: sessionID), sessionID) }
    }

    /// ⌘T / 工具栏终端按钮：直接开一个普通终端（不弹窗）。目录取当前会话的目录，没有选中会话时取家目录。
    @discardableResult
    func newTerminalHere() -> UUID? {
        newSession(cwd: launchDirectory(for: selectedRow), kind: .other, select: true)
    }

    /// 在某个会话「旁边」新建时用的目录：它的工作目录（还在时），否则家目录。
    func launchDirectory(for row: SidebarRow?) -> String {
        row.map(\.session.cwd).flatMap { dir -> String? in
            var isDir: ObjCBool = false
            return FileManager.default.fileExists(atPath: dir, isDirectory: &isDir) && isDir.boolValue ? dir : nil
        } ?? NSHomeDirectory()
    }

    /// 切到某一行；在收起的组里时先展开，让选中的那一行看得见。
    func activateRevealing(_ row: SidebarRow) {
        if let group = groups.first(where: { $0.rows.contains { $0.id == row.id } }), collapsed.contains(group.id) {
            collapsed.remove(group.id)
        }
        activate(row)
    }

    /// ⌘] / ⌘[：在醒着的会话里切到下一个 / 上一个（首尾相接）；当前会话是休眠的时从第一个 / 最后一个开始。
    func selectAdjacent(step: Int) {
        let rows = sidebarLayout.awakeRows
        guard let id = SessionSwitcher.adjacent(rows.map(\.id), current: selectedID, step: step),
              let row = rows.first(where: { $0.id == id }) else { return NSSound.beep() }
        activateRevealing(row)
    }

    /// 快速切换面板的条目：侧栏顺序的全部会话。
    var switcherEntries: [(row: SidebarRow, item: SessionSwitcher.Item)] {
        orderedRows.map { row in
            (row, SessionSwitcher.Item(id: row.id, name: row.displayName, project: row.groupTitle,
                                       agent: row.session.kind.displayName, model: row.modelName))
        }
    }

    /// 按住 ⌘ 时在侧栏显示编号：监听修饰键变化，App 失去焦点时复位。
    func startCommandHintMonitor() {
        guard commandMonitor == nil else { return }
        // 按住 ⌘ 约 0.4 秒才显示，免得 ⌘C / ⌘V 这类快捷键一按就闪一下编号；中途按了别的键（⌘ 组合键）也不显示。
        commandMonitor = NSEvent.addLocalMonitorForEvents(matching: [.flagsChanged, .keyDown]) { [weak self] event in
            guard let self else { return event }
            if event.type == .keyDown {
                self.commandHintToken += 1
                if self.commandHeld { self.commandHeld = false }
                return event
            }
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            self.commandHintToken += 1
            if flags == .command {
                let token = self.commandHintToken
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                    guard let self, self.commandHintToken == token else { return }
                    self.commandHeld = true
                }
            } else if self.commandHeld {
                self.commandHeld = false
            }
            return event
        }
        NotificationCenter.default.addObserver(forName: NSApplication.didResignActiveNotification, object: nil,
                                               queue: .main) { [weak self] _ in
            if self?.commandHeld == true { self?.commandHeld = false }
        }
    }

    func availability(of kind: AgentKind) -> AgentAvailability {
        AgentAvailability.of(kind, installed: installedAgents)
    }

    /// 在后台检测 codex / pi 是否安装（新建面板打开、目录行操作出现时调用）；30 秒内不重复检测。
    func probeAgents() {
        guard !probingAgents else { return }
        if let at = agentsProbedAt, Date().timeIntervalSince(at) < 30 { return }
        probingAgents = true
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let found = SystemProbe.installedAgents()
            DispatchQueue.main.async {
                guard let self else { return }
                self.probingAgents = false
                self.agentsProbedAt = Date()
                self.installedAgents = found
            }
        }
    }

    /// 用 `kind`（默认上次使用的 agent）在目录中新建内嵌会话；prompt 作为第一句话（助手工具用）。
    /// command：自定义启动命令（派活带专业 agent 配置时，设计 §14）；select = false 时不切换选中（后台派活）。
    /// 返回新终端的 id；没能新建时 nil。
    @discardableResult
    func newSession(cwd rawCwd: String, kind: AgentKind? = nil, prompt: String? = nil, command: String? = nil,
                    select: Bool = true) -> UUID? {
        let kind = kind ?? lastAgent
        // 普通终端（.other）：不启动 agent，只开登录 shell。
        let launcher = AgentAdapters.adapter(for: kind)
        guard launcher != nil || kind == .other else {
            alert(L("alert.cannotCreate.title"), L("alert.cannotCreate.message"))
            return nil
        }
        let cwd = ProjectResolver.canonical(rawCwd)
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: cwd, isDirectory: &isDir), isDir.boolValue else {
            alert(L("alert.directoryMissing.title"), cwd)
            return nil
        }
        if let launcher, availability(of: kind) == .notInstalled {
            alert(L("alert.agentNotFound.title", kind.displayName), L("alert.agentNotFound.message", launcher.launchCommand()))
            return nil
        }
        if select, lastAgent != kind {
            lastAgent = kind
            UserDefaults.standard.set(kind.rawValue, forKey: "lastAgent")
        }
        let terminal = makeTerminal(id: UUID(), cwd: cwd, command: command ?? launcher?.launchCommand(prompt: prompt))
        knownKinds[terminal.id] = kind
        if select {
            placeNewTerminal(terminal.id)
            selectedID = "term:\(terminal.id.uuidString)"
        }
        rememberRecent(cwd)
        saveWorkspace()
        poll()
        return terminal.id
    }

    /// 已结束的内嵌会话：在同一个终端里执行对应 agent 的恢复命令（如 `codex resume <id>`）并选中。
    func resumeEnded(_ row: SidebarRow) {
        guard case .embedded(let tid) = row.session.host, row.session.status == .ended,
              let sid = row.session.sessionID, let terminal = pool.terminal(tid),
              let resume = resumeCommand(kind: row.session.kind, sessionID: sid) else { return }
        selectedID = row.id
        guard !isResumingEnded(row) else { return }
        // 要恢复的 Claude 会话既没有对话记录、也不是活着的后台任务：发出去只会得到「No conversation found」。
        if row.session.kind == .claude, claudeLiveJobs[resume.sessionID] == nil, !claudeSessionHasTranscript(resume.sessionID) {
            AssistantDiag.log("resume skipped: no transcript for \(resume.sessionID)")
            return alert(L("alert.noConversation.title"), L("alert.noConversation.message", resume.sessionID))
        }
        resumingEnded[tid] = Date()
        terminal.send(text: resume.command, submit: true)
        terminal.view.window?.makeFirstResponder(terminal.view)
    }

    /// 刚发出恢复命令（10 秒内）且 agent 还没出现。
    func isResumingEnded(_ row: SidebarRow) -> Bool {
        guard let tid = row.session.host.terminalID, let at = resumingEnded[tid] else { return false }
        return Date().timeIntervalSince(at) < 10
    }

    func close(_ row: SidebarRow) {
        guard case .embedded(let tid) = row.session.host, let terminal = pool.terminal(tid) else { return }
        if row.session.status.isActive,
           !confirm(L("confirm.close.title", row.displayName), L("confirm.close.message", row.session.status.label)) { return }
        terminal.terminate()
        removeTerminal(tid)
    }

    /// 不再确认、直接关闭内嵌会话（语音已确认过）。关闭的是选中的会话时先选中另一个内嵌会话，对话模式得以继续
    /// （分屏时由接替的窗格成为选中，见 `layoutTerminalRemoved`）。
    func closeWithoutConfirmation(_ row: SidebarRow) {
        guard case .embedded(let tid) = row.session.host, let terminal = pool.terminal(tid) else { return }
        if selectedID == row.id, !(panes.layout.isSplit && panes.layout.contains(tid)), let next = embeddedRowsInOrder.first(where: { $0.id != row.id }) {
            selectedID = next.id
        }
        terminal.terminate()
        removeTerminal(tid)
    }

    func closeSelected() {
        if let row = selectedRow { close(row) }
    }

    func killExternal(_ row: SidebarRow) {
        guard let pid = row.session.pid, !row.session.host.isEmbedded else { return }
        // 确认框可能开着很久：先记下进程身份，发信号前复核，pid 被复用时不误杀别的进程。
        guard let identity = ProcessIdentity.current(pid: pid) else { return processGone() }
        guard confirm(L("confirm.kill.title", row.displayName), L("confirm.kill.message", Int(pid))) else { return }
        guard identity.matches(ProcessIdentity.current(pid: pid)) else { return processGone() }
        kill(pid, SIGTERM)
        poll()
    }

    /// 要结束 / 接管的进程已经不在（或 pid 已换成别的进程）。
    private func processGone() {
        alert(L("alert.processGone.title"), L("alert.processGone.message"))
        poll()
    }

    func isTakingOver(_ row: SidebarRow) -> Bool {
        guard let pid = row.session.pid else { return false }
        return takingOver.contains(pid)
    }

    func canTakeOver(_ row: SidebarRow) -> Bool {
        row.session.pid != nil && row.session.sessionID != nil && !row.session.host.isEmbedded
            && AgentAdapters.adapter(for: row.session.kind) != nil
    }

    /// confirmed：调用方已确认过（如语音助手），忙碌时不再弹确认框。
    func takeOver(_ row: SidebarRow, confirmed: Bool = false) {
        guard let pid = row.session.pid, let sid = row.session.sessionID, !row.session.host.isEmbedded,
              let adapter = AgentAdapters.adapter(for: row.session.kind) else { return }
        let kind = row.session.kind
        guard !takingOver.contains(pid) else { return }
        guard let identity = ProcessIdentity.current(pid: pid) else { return processGone() }
        if !confirmed, row.session.status.isActive,
           !confirm(L("confirm.takeOver.title", row.displayName), L("confirm.takeOver.message", row.session.status.label)) { return }
        let cwd = ProjectResolver.canonical(row.session.cwd)
        guard FileManager.default.fileExists(atPath: cwd) else {
            alert(L("alert.directoryMissing.title"), cwd)
            return
        }
        // 确认之后再核对一次：仍是当初那个进程才发信号。
        guard identity.matches(ProcessIdentity.current(pid: pid)) else { return processGone() }
        takingOver.insert(pid)
        kill(pid, SIGTERM)
        DispatchQueue.global().async { [weak self] in
            var alive = true
            for _ in 0..<50 {
                // 按身份判断：退出后 pid 被复用也算已退出。
                if !identity.matches(ProcessIdentity.current(pid: pid)) { alive = false; break }
                usleep(100_000)
            }
            DispatchQueue.main.async {
                guard let self else { return }
                self.takingOver.remove(pid)
                if alive {
                    self.alert(L("alert.processStillRunning.title"), L("alert.processStillRunning.message", Int(pid)))
                    return
                }
                let resume = self.resumeCommand(kind: kind, sessionID: sid) ?? (adapter.resumeCommand(sessionID: sid), sid)
                let terminal = self.makeTerminal(id: UUID(), cwd: cwd, command: resume.command)
                self.remember(terminal.id, sessionID: resume.sessionID, kind: kind)
                self.selectedID = "term:\(terminal.id.uuidString)"
                self.saveWorkspace()
                self.poll()
            }
        }
    }

    func copyResumeCommand(_ row: SidebarRow) {
        guard let sid = row.session.sessionID, let resume = resumeCommand(kind: row.session.kind, sessionID: sid) else { return }
        let command = "cd \(ShellQuote.quote(row.session.cwd)) && \(resume.command)"
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(command, forType: .string)
    }

    func revealInFinder(_ row: SidebarRow) {
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: row.session.cwd)])
    }

    func relocateMissing(_ row: SidebarRow) {
        guard case .missing(let tid) = row.session.host,
              let entry = missing.first(where: { $0.terminalID == tid }) else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        // 允许在面板里新建文件夹（左下角「新建文件夹」按钮），给新项目开目录不用先去访达。
        panel.canCreateDirectories = true
        panel.message = L("panel.relocate.message", entry.name)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let cwd = ProjectResolver.canonical(url.path)
        missing.removeAll { $0.terminalID == tid }
        // agent 按目录保存 / 查找会话，换目录后无法 resume 原会话，改为新开。
        let kind = entry.kind.flatMap { $0.isAgent ? $0 : nil } ?? .claude
        let terminal = makeTerminal(id: tid, cwd: cwd, command: AgentAdapters.adapter(for: kind)?.launchCommand())
        selectedID = "term:\(terminal.id.uuidString)"
        saveWorkspace()
        poll()
    }

    func removeMissing(_ row: SidebarRow) {
        guard case .missing(let tid) = row.session.host else { return }
        missing.removeAll { $0.terminalID == tid }
        saveWorkspace()
        poll()
    }

    /// 在历史会话的原目录新建内嵌终端执行对应 agent 的恢复命令并选中；已在运行则直接跳过去。
    func resumeHistory(_ item: HistoryItem) {
        guard let resume = resumeCommand(kind: item.kind, sessionID: item.sessionID) else { return }
        if let row = groups.lazy.flatMap(\.rows).first(where: { $0.session.sessionID == resume.sessionID || $0.session.sessionID == item.sessionID }) {
            if row.session.status == .ended { resumeEnded(row) } else { activate(row) }
            return
        }
        let cwd = ProjectResolver.canonical(item.cwd)
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: cwd, isDirectory: &isDir), isDir.boolValue else {
            alert(L("alert.directoryMissing.title"), cwd)
            return
        }
        // 只剩备份的对话：先把记录克隆回 Claude 的目录，`claude --resume` 才找得到。
        if let archived = item.archivedPath, !restoreArchivedTranscript(archived) {
            alert(L("alert.restoreArchive.title"), L("alert.restoreArchive.message"))
            return
        }
        let terminal = makeTerminal(id: UUID(), cwd: cwd, command: resume.command)
        remember(terminal.id, sessionID: resume.sessionID, kind: item.kind)
        liveSessionIDs.insert(resume.sessionID)
        selectedID = "term:\(terminal.id.uuidString)"
        rememberRecent(cwd)
        saveWorkspace()
        poll()
    }

    /// 专家团队的单聊（TeamModel.openChat）：在内嵌终端里接着那位成员的会话；已经开着就切过去。
    func openTeamChat(cwd: String, command: String, sessionID: String) {
        revealMainWindow?()
        if let row = groups.lazy.flatMap(\.rows).first(where: { $0.session.sessionID == sessionID }), row.session.status != .ended {
            activate(row)
            return
        }
        let terminal = makeTerminal(id: UUID(), cwd: cwd, command: command)
        remember(terminal.id, sessionID: sessionID, kind: .claude)
        liveSessionIDs.insert(sessionID)
        selectedID = "term:\(terminal.id.uuidString)"
        saveWorkspace()
        poll()
    }

    func chooseDirectoryAndCreate(kind: AgentKind? = nil) {
        let kind = kind ?? lastAgent
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        // 允许在面板里新建文件夹（左下角「新建文件夹」按钮），给新项目开目录不用先去访达。
        panel.canCreateDirectories = true
        panel.message = L("panel.chooseDirectory.message", kind.displayName)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        showNewSession = false
        newSession(cwd: url.path, kind: kind)
    }
}
