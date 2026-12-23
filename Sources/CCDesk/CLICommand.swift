import Foundation
import CCDeskCore

/// `ccdesk` 命令（设计 §38 / §39），不启动界面，打印结果后退出。App 启动时在 `~/.cc-desk/bin/ccdesk` 写一个小脚本
/// 转到 `CCDesk --cli`；定时任务的会话会把这个目录加进 PATH。
///
///     ccdesk activity [--date 2026-10-28|today|yesterday] [--from … --to … [--brief]] [--json]   某天在各会话里做了什么
///     ccdesk inbox add --id ID --title T [--status draft|needs-you|replied|skipped|done] [--source S]
///                      [--platform slack|wechat|lark|email|… --conversation 频道/群 --sender 谁]  原消息从哪来
///                      [--body TEXT|--body-file F] [--reply TEXT|--reply-file F] [--link URL]  写一条（同 id 是更新）
///                      [--note TEXT|--note-file F]  给你看的说明（记进右边 AI 助手栏，不改原消息）
///     ccdesk inbox update ID [--status …] [--title …] [--body…] [--reply…] [--link …]           只改给出的字段
///     ccdesk inbox get ID [--json] / ccdesk inbox list [--status S] [--source S] [--platform P] [--since DATE] [--limit N]
///     ccdesk inbox search 关键词… [同样的筛选] [--json]                                                     查历史
///     ccdesk group create|read|post|members|roster|invite|done …                               专家团队的项目群
///     ccdesk notify TITLE [BODY] [--link URL]                                                  提醒一下（通知 + 手机推送）
/// `--body-file -` 从标准输入读。写入时自动带上所在的会话（`CC_DESK_TERMINAL_ID`；后台跑的定时任务是 `CC_DESK_TASK_ID` 和
/// `CC_DESK_SESSION_ID`）；来源默认是定时任务名（`CC_DESK_TASK`）。
enum CLICommand {
    static let binDirectory = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".cc-desk/bin", isDirectory: true)
    static let usage = """
    usage: ccdesk activity [--date YYYY-MM-DD|today|yesterday] [--from YYYY-MM-DD --to YYYY-MM-DD] [--brief] [--json]
           ccdesk inbox add --id ID --title TITLE [--status draft|needs-you|replied|skipped|done] [--source NAME]
                            [--platform slack|wechat|wecom|lark|dingtalk|email|github|…] [--conversation WHERE]
                            [--sender WHO] [--body TEXT | --body-file FILE] [--reply TEXT | --reply-file FILE]
                            [--note TEXT | --note-file FILE] [--link URL] [--json]
           ccdesk inbox update ID [--status S] [--title T] [--body…] [--reply…] [--note…] [--link URL] [--json]
           ccdesk inbox get ID [--json]
           ccdesk inbox list [--status S] [--source NAME] [--platform P] [--since YYYY-MM-DD] [--limit N] [--json]
           ccdesk inbox search WORDS… [--status S] [--source NAME] [--platform P] [--since YYYY-MM-DD] [--limit N] [--json]
           ccdesk notify TITLE [BODY] [--link URL]
           ccdesk item add|list|show|comment|wait|ask|done|cancel|link …   机器人的承诺账本（ccdesk item --help）
           ccdesk bot list|init|prepare|record|check-commitment|commit|tick …   机器人（ccdesk bot --help）
           ccdesk group create NAME [--template 临时问答|查问题|项目|…] [--owner EXPERT] [--text TEXT | --text-file FILE]
           ccdesk group read|members [--group ID] [--since MESSAGE_ID]
           ccdesk group post TEXT [--mention NAME,…] [--file PATH,…] [--group ID]
           ccdesk group roster | invite EXPERT --task TEXT | done --summary TEXT   (invite / done: the owner or you)
    """

    static func runIfRequested() {
        let args = Array(CommandLine.arguments.dropFirst())
        if let i = args.firstIndex(of: "--cli") {
            let rest = Array(args[(i + 1)...])
            exit(dispatch(rest))
        }
        // 旧的小脚本还会用 `--activity`。
        if let i = args.firstIndex(of: "--activity") { exit(activity(Array(args[(i + 1)...]))) }
    }

    static func dispatch(_ args: [String]) -> Int32 {
        switch args.first {
        case "activity": return activity(Array(args.dropFirst()))
        case "inbox": return inbox(Array(args.dropFirst()))
        case "notify": return notify(Array(args.dropFirst()))
        case "group": return group(Array(args.dropFirst()))
        case "item":
            var cli = BotCLI()
            if args.contains("--wait") || args.dropFirst().first == "watch" { cli.sessionAlive = BotCLI.ancestorsAliveCheck() }
            return emit(cli.item(Array(args.dropFirst())))
        case "bot": return emit(BotCLI().bot(Array(args.dropFirst())))
        case "-h", "--help", "help":
            print(usage)
            return 0
        default:
            return fail()
        }
    }

    /// 机器人命令的输出（逻辑在 Core 的 BotCLI）。
    static func emit(_ out: BotCLI.Output) -> Int32 {
        if !out.stdout.isEmpty { FileHandle.standardOutput.write(Data(out.stdout.utf8)) }
        if !out.stderr.isEmpty { FileHandle.standardError.write(Data(("ccdesk: " + out.stderr).utf8)) }
        return out.code
    }

    static func fail(_ message: String? = nil) -> Int32 {
        FileHandle.standardError.write(Data(((message.map { "ccdesk: \($0)\n" } ?? "") + usage + "\n").utf8))
        return 2
    }

    // MARK: activity

    static func activity(_ args: [String]) -> Int32 {
        var date: Date?
        var from: Date?
        var to: Date?
        var brief = false
        var json = false
        var i = 0
        while i < args.count {
            let arg = args[i]
            let next = i + 1 < args.count ? args[i + 1] : nil
            switch arg {
            case "--date": date = next.flatMap(parse); i += 1
            case "--from": from = next.flatMap(parse); i += 1
            case "--to": to = next.flatMap(parse); i += 1
            case "--brief": brief = true
            case "--json": json = true
            case "-h", "--help":
                print(usage)
                return 0
            default:
                guard let d = parse(arg) else { return fail("unknown argument \(arg)") }
                date = d
            }
            i += 1
        }
        let days: [Date]
        if from != nil || to != nil {
            guard let from, let to else { return fail("--from and --to go together") }
            days = Activity.days(from: from, to: to, limit: 31)
        } else {
            days = [Calendar.current.startOfDay(for: date ?? Date())]
        }
        let collector = ActivityCollector(excluded: ActivityCollector.excludedSetting)
        let records = days.map { (day: $0, projects: collector.projects(on: $0, withLines: !brief)) }
        if json {
            let payload = records.map { DayRecord(date: Activity.dateLabel($0.day), projects: Activity.redacted($0.projects)) }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .withoutEscapingSlashes]
            guard let data = try? encoder.encode(payload) else { return 1 }
            print(String(decoding: data, as: UTF8.self))
        } else if brief {
            print(Activity.renderBrief(days: records))
        } else {
            print(records.map { Activity.render(day: $0.day, projects: $0.projects) }.joined(separator: "\n\n"))
        }
        return 0
    }

    private struct DayRecord: Encodable {
        let date: String
        let projects: [Activity.Project]
    }

    /// `2026-10-28` / `20261028` / `today` / `yesterday` → 那天 0 点。
    static func parse(_ text: String) -> Date? {
        let calendar = Calendar.current
        switch text.lowercased() {
        case "today": return calendar.startOfDay(for: Date())
        case "yesterday": return calendar.date(byAdding: .day, value: -1, to: calendar.startOfDay(for: Date()))
        default: break
        }
        let digits = text.replacingOccurrences(of: "-", with: "")
        guard digits.count == 8, let n = Int(digits) else { return nil }
        return calendar.date(from: DateComponents(year: n / 10000, month: n / 100 % 100, day: n % 100))
    }

    /// 在 `~/.cc-desk/bin/ccdesk` 写（或更新）转到本程序的小脚本。只在 App 启动时调用。
    static func installShim() {
        guard let exe = Bundle.main.executablePath else { return }
        let script = """
        #!/bin/sh
        # 由 CC Desk 生成（设计 §38 / §39）：ccdesk activity | inbox | notify …，用法见 ccdesk --help。
        exec \(ShellQuote.quote(exe)) --cli "$@"

        """
        let url = binDirectory.appendingPathComponent("ccdesk")
        if (try? String(contentsOf: url, encoding: .utf8)) == script { return }
        do {
            try FileManager.default.createDirectory(at: binDirectory, withIntermediateDirectories: true)
            try script.write(to: url, atomically: true, encoding: .utf8)
            chmod(url.path, 0o755)
        } catch {
            AssistantDiag.log("activity: cannot write ccdesk shim: \(error.localizedDescription)")
        }
    }
}
