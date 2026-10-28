import Foundation
import CCDeskCore

/// `ccdesk activity`（设计 §38）：某一天（或一段日子）在各 agent 会话里做了什么，打印到标准输出后退出；不启动界面。
/// App 启动时在 `~/.cc-desk/bin/ccdesk` 写一个小脚本转到 `CCDesk --activity`，定时任务的会话会把这个目录加进 PATH。
///
///     ccdesk activity [--date 2026-10-28 | today | yesterday]      一天的完整记录（默认今天）
///     ccdesk activity --from 2026-10-26 --to 2026-10-30 [--brief]  一段日子（--brief 只列会话标题和提交）
///     … --json                                                     输出 JSON（逐个字段打码）
enum ActivityCommand {
    static let binDirectory = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".cc-desk/bin", isDirectory: true)
    static let usage = "usage: ccdesk activity [--date YYYY-MM-DD|today|yesterday] [--from YYYY-MM-DD --to YYYY-MM-DD] [--brief] [--json]"

    static func runIfRequested() {
        let args = Array(CommandLine.arguments.dropFirst())
        guard let i = args.firstIndex(of: "--activity") else { return }
        exit(run(Array(args[(i + 1)...])))
    }

    static func run(_ args: [String]) -> Int32 {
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
                guard let d = parse(arg) else {
                    FileHandle.standardError.write(Data((usage + "\n").utf8))
                    return 2
                }
                date = d
            }
            i += 1
        }
        let days: [Date]
        if from != nil || to != nil {
            guard let from, let to else {
                FileHandle.standardError.write(Data((usage + "\n").utf8))
                return 2
            }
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
        # 由 CC Desk 生成（设计 §38）：ccdesk activity … 查看某天在各 agent 会话里做了什么。
        if [ "$1" = "activity" ]; then
          shift
          exec \(ShellQuote.quote(exe)) --activity "$@"
        fi
        echo \(ShellQuote.quote(usage)) >&2
        exit 2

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
