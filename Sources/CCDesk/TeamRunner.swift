import Foundation
import CCDeskCore

/// 在后台叫醒项目群的成员（设计 §4.1）：`claude -p --agent <成员>`，接着他在这个群里的会话（第一次新开，之后 `--resume`），
/// 工作目录是群目录（命令见 TeamRun）。同一位成员在同一个群里同时只跑一个：还在跑、或者你正在和他单聊时又被点名，
/// 记下最新那条，等他空下来再交给 TeamModel 按群的状态和预算决定叫不叫。会话不在了（只认 claude 的「No conversation found」）才换新会话、从头读群消息
/// 再跑一次。跑完一句话没在群里说的，把最后的回答代他发到群里（顾问的就此交回负责人）；失败的在群里说一声并提醒你。
/// 进程号记在运行记录里，App 退出时结束这些进程。只在主线程使用。
final class TeamRunner {
    static let timeout: TimeInterval = 30 * 60
    static let missingSession = "No conversation found"

    weak var team: TeamModel?
    /// 等着叫醒的：「群 id/成员」→（成员，最新那条点名）。他还在跑、或者你正在和他单聊时记在这里。
    private var pending: [String: (expert: TeamExpert, trigger: TeamMessage)] = [:]
    private var pids: [String: Int32] = [:]

    struct Outcome {
        var session: String
        var status: Int32?
        var output: String
        var errors: String
        var failure: String?
    }

    func wake(_ expert: TeamExpert, in group: TeamGroup, trigger: TeamMessage) {
        guard let team, let db = team.db else { return }
        let key = TeamModel.key(group.id, expert.name)
        guard let member = db.members(of: group.id).first(where: { $0.name == expert.name }) else { return }
        if team.running[key] != nil || team.isChatting(member.sessionID) {
            pending[key] = (expert, trigger)
            return
        }
        let session: ScheduledTasks.BackgroundSession = member.sessionID.map { .resume($0) } ?? .new(UUID().uuidString)
        func prompt(since lastRead: Int64) -> String {
            TeamRun.prompt(group: group, expert: expert, ownerTitle: team.title(of: group.owner), trigger: trigger,
                           authorTitle: TeamService.title(of: trigger.author, roster: team.roster), lastRead: lastRead)
        }
        let prompts = (resume: prompt(since: member.lastRead), fresh: prompt(since: 0))
        let runID = (try? db.startRun(group: group.id, member: expert.name)) ?? 0
        let firstMessage = db.latestMessageID
        team.setRunning(key, Date())
        let base = ProcessInfo.processInfo.environment
        let bin = CLICommand.binDirectory.path
        let directory = URL(fileURLWithPath: group.directory, isDirectory: true)
        AssistantDiag.log("team: waking \(expert.name) in \(group.id) session=\(session.id)")
        let launched: (Int32) -> Void = { [weak self] pid in
            DispatchQueue.main.async {
                self?.pids[key] = pid
                try? self?.team?.db?.setRunPID(runID, pid: pid)
            }
        }
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let outcome = Self.execute(expert, group: group, prompts: prompts, session: session, directory: directory,
                                       base: base, bin: bin, launched: launched)
            DispatchQueue.main.async {
                self?.finished(expert, group: group, runID: runID, key: key, after: firstMessage, outcome: outcome)
            }
        }
    }

    /// 等着的叫醒里，那位成员已经空下来（没在跑、你也没在和他单聊）的，交给 TeamModel 按状态和预算决定叫不叫。
    func flushPending() {
        guard let team, let db = team.db else { return }
        for (key, item) in pending where team.running[key] == nil {
            let session = db.members(of: item.trigger.groupID).first { $0.name == item.expert.name }?.sessionID
            guard !team.isChatting(session) else { continue }
            pending[key] = nil
            team.wakeQueued(item.expert, group: item.trigger.groupID, trigger: item.trigger)
        }
    }

    /// App 退出：结束还在跑的成员（下次启动时这些运行标成没跑完）。
    func stopAll() {
        for pid in pids.values { kill(pid, SIGTERM) }
    }

    /// 上次 App 没正常退出留下的成员进程：还活着、确实是 claude 就结束它，免得和下次叫醒同时接着一个会话做。
    static func stopLeftover(_ pid: Int32) {
        guard pid > 0, kill(pid, 0) == 0, NativeProcessReader.executablePath(pid: pid)?.contains("claude") == true else { return }
        kill(pid, SIGTERM)
    }

    private static func execute(_ expert: TeamExpert, group: TeamGroup, prompts: (resume: String, fresh: String),
                                session: ScheduledTasks.BackgroundSession, directory: URL, base: [String: String],
                                bin: String, launched: @escaping (Int32) -> Void) -> Outcome {
        guard let claude = AssistantClient.shared.claudeExecutable() else {
            return Outcome(session: session.id, status: nil, output: "", errors: "", failure: "claude not found")
        }
        func attempt(_ s: ScheduledTasks.BackgroundSession, prompt: String) -> Outcome {
            let env = TeamRun.environment(group: group.id, member: expert.name, sessionID: s.id, base: base,
                                          binDirectory: bin, searchPath: claude.searchPath)
            let args = TeamRun.arguments(expert: expert, group: group, prompt: prompt, session: s)
            switch ProcessRunner.capture(claude.path, args, environment: env, cwd: directory, timeout: timeout,
                                         maxOutputBytes: 4_000_000, launched: launched) {
            case .exited(let out):
                return Outcome(session: s.id, status: out.status, output: out.stdout, errors: out.stderr, failure: nil)
            case .failed(let message):
                return Outcome(session: s.id, status: nil, output: "", errors: "", failure: message)
            case .timedOut:
                return Outcome(session: s.id, status: nil, output: "", errors: "",
                               failure: L("team.run.timeout", Int(timeout / 60)))
            }
        }
        let first = attempt(session, prompt: prompts.resume)
        if case .resume = session, first.status != 0, (first.errors + first.output).contains(missingSession) {
            return attempt(.new(UUID().uuidString), prompt: prompts.fresh)
        }
        return first
    }

    private func finished(_ expert: TeamExpert, group: TeamGroup, runID: Int64, key: String, after firstMessage: Int64,
                          outcome: Outcome) {
        pids[key] = nil
        guard let team, let db = team.db else { return }
        team.setRunning(key, nil)
        let result = ScheduledTasks.BackgroundResult.parse(outcome.output)
        let failed = outcome.failure != nil || outcome.status != 0 || result?.isError == true
        if outcome.status == 0 { try? db.setSession(outcome.session, member: expert.name, group: group.id) }
        let detail = (outcome.failure ?? (result?.text).flatMap { $0.isEmpty ? nil : $0 }
            ?? String(outcome.errors.suffix(800))).trimmingCharacters(in: .whitespacesAndNewlines)
        try? db.finishRun(runID, status: failed ? .failed : .done,
                          detail: failed ? detail : result?.text.map { String($0.prefix(500)) })
        if failed {
            try? db.post(TeamMessage(groupID: group.id, author: TeamAuthor.system,
                                     text: L("team.run.failed", expert.title, detail)))
            team.remindFailure(of: expert, in: group, detail: detail)
        } else if let text = result?.text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty,
                  db.group(group.id)?.status != .done,
                  !db.messages(in: group.id, after: firstMessage).contains(where: { $0.author == expert.name }) {
            // 跑完一句话没在群里说：把最后的回答代他发出来，免得群里干等。
            _ = try? TeamService.post(db: db, group: group.id, author: expert.name, text: text, roster: team.roster)
        }
        AssistantDiag.log("team: \(expert.name) in \(group.id) finished error=\(failed)")
        team.poll()
    }
}
