import Foundation

/// 运行器（设计 §4，第 3 步）：`ccdesk bot wake` 叫醒一个机器人跑一次。不依赖 App：launchd、脚本、App 都调它。
/// 1. 准备：接着哪个会话（指纹变了也接着，开头附新版规则）、系统提示、消息开头、按模式给的权限；
/// 2. 管住资源：同一个对话同时只跑一个（文件锁排队），机器人 / 全局同时运行的上限，每小时叫醒上限，单次超时；
/// 3. 起 claude：工作目录是家目录，环境变量带身份、对话、模式；过程写进家目录 logs/runs/<运行>.jsonl，需要时同时输出；
/// 4. 收尾：记下会话、对外的查承诺和本机信息、提交家目录、写运行记录。
/// 要接的会话不在家目录对应的 Claude 项目目录里（比如工作目录换过）时，先找到那个会话文件复制过来再接。
public struct BotRunner {
    public struct Request: Sendable {
        public var bot: String
        public var key: String
        public var text: String
        public var source = "cli"
        public var sourceURL: String?
        public var from: String?
        public var fromName: String?
        public var place: String?
        public var model: String?
        /// 这个对话在 CC Desk 里还没记录时，接这个会话（迁移前的老线程）。
        public var legacySession: String?
        /// 边跑边把 claude 的 stream-json 原样输出（调用方显示进度用）。
        public var stream = false
        /// 对外的话由机器人用工具发（比如机器人自己的发消息脚本），最后的回复只是内部总结：不查承诺和本机信息（在发消息的工具里查）。
        public var repliesViaTool = false

        public init(bot: String, key: String, text: String) {
            self.bot = bot
            self.key = key
            self.text = text
        }
    }

    public struct Result: Codable, Equatable, Sendable {
        public var type = "ccdesk_result"
        public var ok: Bool
        public var exitCode: Int32
        public var session: String?
        public var final: String
        public var run: Int64?
        public var mode: String
        public var error: String?
        public var notes: [String]
    }

    public static let globalConcurrency = 15

    public var cli: BotCLI
    /// 写一行到标准输出（stream 用）。
    public var emit: (String) -> Void
    public var claudePath: () -> String?
    public var projectsRoot: URL
    /// 同时运行满了时排队：每次等多久（测试里换掉）、最多等多久。
    public var sleep: (TimeInterval) -> Void = { Thread.sleep(forTimeInterval: $0) }
    public var maxQueueWait: TimeInterval = 4 * 3600
    static let overloadNotice: TimeInterval = 600

    public init(cli: BotCLI, emit: @escaping (String) -> Void = { print($0); fflush(stdout) },
                claudePath: @escaping () -> String? = BotRunner.findClaude,
                projectsRoot: URL = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".claude/projects", isDirectory: true)) {
        self.cli = cli
        self.emit = emit
        self.claudePath = claudePath
        self.projectsRoot = projectsRoot
    }

    public static func findClaude() -> String? {
        let candidates = ["/opt/homebrew/bin/claude", "/usr/local/bin/claude", NSHomeDirectory() + "/.local/bin/claude",
                          NSHomeDirectory() + "/.claude/local/claude"]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// Claude Code 存会话的项目目录名：路径里每个不是字母数字的字符换成「-」。
    public static func projectDirName(_ path: String) -> String {
        String(path.unicodeScalars.map { CharacterSet.alphanumerics.contains($0) && $0.isASCII ? Character($0) : "-" })
    }

    /// 让 cwd 能 --resume 这个会话：家目录对应的项目目录里没有就从别的项目目录复制一份。找不到返回 false。
    public func ensureSession(_ session: String, cwd: String) -> Bool {
        let fm = FileManager.default
        let target = projectsRoot.appendingPathComponent(Self.projectDirName(cwd), isDirectory: true)
        let file = target.appendingPathComponent(session + ".jsonl")
        if fm.fileExists(atPath: file.path) { return true }
        let dirs = (try? fm.contentsOfDirectory(at: projectsRoot, includingPropertiesForKeys: nil)) ?? []
        for dir in dirs {
            let candidate = dir.appendingPathComponent(session + ".jsonl")
            if fm.fileExists(atPath: candidate.path) {
                try? fm.createDirectory(at: target, withIntermediateDirectories: true)
                return (try? fm.copyItem(at: candidate, to: file)) != nil
            }
        }
        return false
    }

    // MARK: 资源

    /// 每小时叫醒上限：到了返回原因（直接拒绝）。
    func overBudget(_ home: BotHome, db: BotDatabase, now: Date) -> String? {
        let recent = db.runs(bot: home.name, limit: 500)
        if recent.filter({ now.timeIntervalSince($0.startedAt) < 3600 }).count >= home.config.wakesPerHour {
            return "这一小时已经叫醒 \(home.config.wakesPerHour) 次，到上限了（bot.toml 的 budget.wakes_per_hour）"
        }
        return nil
    }

    /// 干不过来了（到了每小时叫醒上限，或者排队等太久）：给主人开一张「等你」的单，同一时段的并到一张上，记下没叫醒的是哪件事。
    /// 没叫醒的单子不会丢：tick 定期看进度时会再叫它。
    /// 这一轮是不是主人的指令（权限按主人那一档）。见 wake 里的说明。
    static func ownerLevel(_ req: Request, db: BotDatabase) -> Bool {
        if req.from == BotCLI.ownerFrom { return true }
        guard req.from == nil, req.source == "item" else { return false }
        if req.key.hasPrefix("item:"), let id = Int64(req.key.dropFirst(5)) {
            return db.item(id)?.source.from == BotCLI.ownerFrom
        }
        // 负责人交回 / 看进度：回到派单的原来的对话，那里有主人交代的单才算
        return db.items(.init(conversation: req.key, limit: 50)).contains { $0.source.from == BotCLI.ownerFrom }
    }

    static func reportOverload(_ home: BotHome, db: BotDatabase, key: String, why: String) {
        var new = BotDatabase.NewItem(title: "\((home.config.title.isEmpty ? home.name : home.config.title)) 干不过来了", source: .init(kind: "system", conversation: key))
        new.status = .needsYou
        new.question = "\((home.config.title.isEmpty ? home.name : home.config.title)) 有活没接上：\(why)。要不要调大它的 bot.toml [budget]（concurrent 同时几个、wakes_per_hour 每小时几次），或者先停掉一些？没接上的单定期看进度时会再叫它。"
        new.dedupeKey = "overload"
        guard let (item, created) = try? db.add(new, bot: home.name, actor: "system") else { return }
        try? db.comment(item.id, author: "system", text: (created ? "" : "又一次：") + "没叫醒 \(key)（\(why)）")
    }

    /// 机器人 / 全局同时运行上限（只算进程还活着的）：满了返回原因（排队等）。
    func busy(_ home: BotHome, db: BotDatabase) -> String? {
        let recent = db.runs(bot: home.name, limit: 100)
        func alive(_ r: BotRun) -> Bool { r.endedAt == nil && (r.pid.map { kill($0, 0) == 0 } ?? false) }
        if recent.filter(alive).count >= home.config.concurrent {
            return "同时在跑的已经有 \(home.config.concurrent) 个（budget.concurrent）"
        }
        if db.runningCount(alive: { kill($0, 0) == 0 }) >= Self.globalConcurrency {
            return "所有机器人同时在跑的已经有 \(Self.globalConcurrency) 个"
        }
        return nil
    }

    /// 同一个对话同时只跑一个：拿到文件锁才往下走（后来的排队等）。返回锁的文件描述符。
    static func lockConversation(bot: String, key: String) -> Int32 {
        let dir = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".cc-desk/bot-locks", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let path = dir.appendingPathComponent(BotPreamble.hash(bot + "\u{1f}" + key) + ".lock").path
        let fd = open(path, O_CREAT | O_RDWR, 0o600)
        if fd >= 0 { flock(fd, LOCK_EX) }
        return fd
    }

    // MARK: 跑

    public func wake(_ req: Request) -> Result {
        func failed(_ message: String, code: Int32 = 1, mode: String = "") -> Result {
            Result(ok: false, exitCode: code, session: nil, final: "", run: nil, mode: mode, error: message, notes: [])
        }
        let home: BotHome
        do {
            guard let h = try BotHome.named(req.bot, root: cli.root) else { return failed("没有这个机器人：\(req.bot)") }
            home = h
        } catch {
            return failed("\(error)")
        }
        let db: BotDatabase
        do { db = try cli.openDatabase() } catch { return failed("打不开机器人数据库：\(error)") }
        guard let claude = claudePath() else { return failed("找不到 claude") }

        let lock = Self.lockConversation(bot: home.name, key: req.key)
        defer { if lock >= 0 { flock(lock, LOCK_UN); close(lock) } }
        // 忙不过来（同时在跑的满了，或者这一小时叫醒次数用完了）就排队等空出来，不丢活。
        // 等超过 10 分钟提醒主人一次（「干不过来了」），接着等；等满 maxQueueWait 还没轮到才放弃（定期看进度时会再叫）。
        var waited: TimeInterval = 0
        var reported = false
        while let why = overBudget(home, db: db, now: cli.now()) ?? busy(home, db: db) {
            if waited >= Self.overloadNotice, !reported {
                Self.reportOverload(home, db: db, key: req.key, why: "\(why)，已排队 \(Int(waited / 60)) 分钟")
                reported = true
            }
            if waited >= maxQueueWait { return failed("没有叫醒：排队 \(Int(waited / 60)) 分钟还没轮到（\(why)）", code: 3) }
            sleep(5)
            waited += 5
        }

        // 准备（和 bot prepare 同一套）
        let system = BotPreamble.systemPrompt(bot: home)
        let fingerprint = BotPreamble.fingerprint(system)
        let conversation = db.conversation(bot: home.name, key: req.key)
        var resume = conversation?.sessionID
        var managed = true
        if resume == nil, let legacy = req.legacySession {
            resume = legacy
            managed = false  // 老会话没有系统提示：不记指纹，下次照旧当老会话接
        }
        let changed = conversation?.sessionID != nil && conversation?.promptFingerprint != fingerprint
        let mode = BotMode.resolve(home.config, overrides: db.modeOverrides(bot: home.name),
                                   keys: [req.key, req.from].compactMap { $0 }, now: cli.now())
        let items = db.items(.init(bot: home.name, statuses: BotDatabase.Filter.openStatuses, conversation: req.key, limit: 50))
        let header = BotPreamble.messageHeader(
            bot: home, source: .init(kind: req.source, conversation: req.key, from: req.from, fromName: req.fromName, place: req.place),
            items: items, trigger: nil, lastMemoryHash: resume == nil || !managed ? nil : conversation?.memoryHash,
            updatedSystemPrompt: changed ? system : nil, mode: mode)
        let prompt = header.text + "\n---\n\n" + req.text

        let started = cli.now()
        let runID = try? db.startRun(bot: home.name, conversation: req.key, pid: getpid())
        let logDir = home.directory.appendingPathComponent("logs/runs", isDirectory: true)
        try? FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)
        let logURL = logDir.appendingPathComponent("\(runID ?? 0).jsonl")

        var env = ProcessInfo.processInfo.environment
        env["CC_DESK_BOT"] = home.name
        env["CC_DESK_BOT_HOME"] = home.directory.path
        env["CC_DESK_CONVERSATION"] = req.key
        env["CC_DESK_SOURCE"] = req.source
        env["CC_DESK_MODE"] = mode.mode.rawValue
        if let url = req.sourceURL { env["CC_DESK_SOURCE_URL"] = url }
        if let from = req.from { env["CC_DESK_FROM"] = from }
        // 这一轮算不算主人的指令：主人本人叫醒的；或者是单子流转叫醒的（派单、交回、看进度），而那张单的源头是主人。
        // 别人在主人的对话里说话（from 是别人）不算。
        let ownerLevel = Self.ownerLevel(req, db: db)
        if ownerLevel { env[BotCLI.ownerLevelEnv] = "1" }
        if let runID { env["CC_DESK_RUN"] = String(runID) }
        if let tokenFile = home.config.tokenFile,
           let token = cli.readFile((tokenFile as NSString).expandingTildeInPath)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !token.isEmpty {
            env["CLAUDE_CODE_OAUTH_TOKEN"] = token
        }

        func args(resume: String?) -> [String] {
            var a = ["-p", prompt, "--output-format", "stream-json", "--verbose"]
            if let resume { a += ["--resume", resume] } else { a += ["--append-system-prompt", system] }
            if let settings = home.config.permissionSettingsJSON(mode: mode.mode, fromOwner: ownerLevel) {
                a += ["--settings", settings, "--setting-sources", "user"]
            }
            if let model = req.model ?? home.config.model { a += ["--model", model] }
            for dir in home.config.dirs { a += ["--add-dir", (dir as NSString).expandingTildeInPath] }
            return a
        }

        var session: String?
        var final = ""
        var exit: Int32 = 0
        var sawMissing = false
        var denied = 0
        func runOnce(resume: String?) {
            session = nil; final = ""; sawMissing = false; denied = 0
            let run = Self.spawn(claude, args(resume: resume), cwd: home.directory, env: env,
                                 timeout: TimeInterval(home.config.maxMinutes * 60), log: logURL) { line in
                if req.stream { emit(line) }
                if let data = line.data(using: .utf8), let ev = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                    if session == nil, let sid = ev["session_id"] as? String { session = sid }
                    if ev["type"] as? String == "result" { final = ev["result"] as? String ?? "" }
                    denied += Self.deniedCount(ev)
                }
            }
            exit = run.status
            sawMissing = run.stderr.contains("No conversation found")
        }
        if let r = resume {
            _ = ensureSession(r, cwd: home.directory.path)
            runOnce(resume: r)
            if exit != 0 && sawMissing {  // 会话真的不在了：新开一个
                managed = true
                runOnce(resume: nil)
            }
        } else {
            runOnce(resume: nil)
        }

        // 收尾
        var notes: [String] = []
        if exit == 0, let sid = session, managed {
            try? db.saveConversation(.init(bot: home.name, key: req.key, sessionID: sid, promptFingerprint: fingerprint,
                                           memoryHash: header.memoryHash, lastRunAt: cli.now()))
        }
        if exit == 0, !final.isEmpty, home.config.audience == .external, !req.repliesViaTool {
            let source = BotItem.Source(kind: req.source, url: req.sourceURL, conversation: req.key)
            if let note = cli.flagLocalInfo(home, reply: final, source: source) { notes.append(note) }
        }
        _ = cli.botCommit(home, message: req.key)
        _ = cli.commitKnowledge(message: "\(home.name)：\(req.key)")
        if let runID {
            try? db.endRun(runID, status: exit == 0 ? "ok" : "failed(\(exit))",
                           summary: (denied > 0 ? "（被拦 \(denied) 次）" : "") + (final.split(separator: "\n").first.map { String($0.prefix(120)) } ?? ""))
        }
        return Result(ok: exit == 0, exitCode: exit, session: session, final: final, run: runID, mode: mode.mode.rawValue,
                      error: exit == 0 ? nil : "claude 退出码 \(exit)", notes: notes)
    }

    /// 一行 stream-json 里有几个工具调用被权限拦下（结果里是「要批准」「没授权」）。机器人被拦得多，说明权限要放宽。
    static func deniedCount(_ ev: [String: Any]) -> Int {
        guard ev["type"] as? String == "user", let message = ev["message"] as? [String: Any],
              let content = message["content"] as? [[String: Any]] else { return 0 }
        return content.filter { c in
            guard c["type"] as? String == "tool_result" else { return false }
            let text = (c["content"] as? String) ?? ((c["content"] as? [[String: Any]])?.compactMap { $0["text"] as? String }.joined() ?? "")
            return text.contains("requires approval") || text.contains("haven't granted") || text.contains("Permission to use")
        }.count
    }

    /// 起一个进程，逐行读 stdout（交给 onLine，同时写进 log），stderr 收集起来；超时结束它。
    static func spawn(_ path: String, _ args: [String], cwd: URL, env: [String: String], timeout: TimeInterval, log: URL,
                      onLine: @escaping (String) -> Void) -> (status: Int32, stderr: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        p.currentDirectoryURL = cwd
        p.environment = env
        let out = Pipe(), err = Pipe()
        p.standardOutput = out
        p.standardError = err
        p.standardInput = FileHandle.nullDevice
        FileManager.default.createFile(atPath: log.path, contents: nil)
        let logHandle = try? FileHandle(forWritingTo: log)
        logHandle?.seekToEndOfFile()
        var errData = Data()
        let errLock = NSLock()
        err.fileHandleForReading.readabilityHandler = { h in
            let d = h.availableData
            errLock.lock(); errData.append(d); errLock.unlock()
        }
        do { try p.run() } catch { return (127, "\(error)") }
        let deadline = DispatchTime.now() + timeout
        DispatchQueue.global().asyncAfter(deadline: deadline) { if p.isRunning { p.terminate() } }
        var buffer = Data()
        let reader = out.fileHandleForReading
        while true {
            let chunk = reader.availableData
            if chunk.isEmpty { break }
            logHandle?.write(chunk)
            buffer.append(chunk)
            while let nl = buffer.firstIndex(of: 0x0A) {
                let line = String(decoding: buffer[buffer.startIndex..<nl], as: UTF8.self)
                buffer.removeSubrange(buffer.startIndex...nl)
                if !line.isEmpty { onLine(line) }
            }
        }
        if !buffer.isEmpty { onLine(String(decoding: buffer, as: UTF8.self)) }
        p.waitUntilExit()
        err.fileHandleForReading.readabilityHandler = nil
        try? logHandle?.close()
        errLock.lock(); let errText = String(decoding: errData, as: UTF8.self); errLock.unlock()
        return (p.terminationStatus, errText)
    }
}
