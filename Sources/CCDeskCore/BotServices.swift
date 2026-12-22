import Foundation

/// 机器人的常驻 / 定时任务（bot.toml 的 `[[service]]`）。底下仍是 launchd：关了 App、重启电脑都照常跑；
/// CC Desk 负责按配置生成、更新、清理，以及看状态、重启。
///
///     id = "oncall"                 # 英文短名，后台任务名 dev.ccdesk.bot.<id>.<name>
///     [[service]]
///     name = "listen"                # 常驻（没写 every / at）：退出了自动拉起
///     run = ["/path/slackeye", "listen", "--exec", "…"]
///     [[service]]
///     name = "sync"
///     run = ["python3", "…/auto.py", "sync"]
///     every = 60                     # 每隔多少秒跑一次
///     # at = ["18:30"]  weekdays = true   # 每天（或工作日）几点
public struct BotService: Equatable, Sendable {
    public var name: String
    public var run: [String]
    public var every: Int?
    public var at: [ClockTime] = []
    public var weekdays = false
    public var env: [String: String] = [:]
    /// 工作目录；不写是家目录。
    public var cwd: String?
    /// 标准输出丢掉，只记错误输出（输出很多的常驻任务用，比如每条消息打一行的监听）。
    public var quiet = false

    public var isResident: Bool { every == nil && at.isEmpty }

    /// 几点几分（本机时区，就是北京时间）。
    public struct ClockTime: Equatable, Sendable {
        public var hour: Int
        public var minute: Int
        public var text: String { String(format: "%02d:%02d", hour, minute) }

        public init?(parse s: String) {
            let hm = s.split(separator: ":").compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
            guard hm.count == 2, (0..<24).contains(hm[0]), (0..<60).contains(hm[1]) else { return nil }
            hour = hm[0]
            minute = hm[1]
        }
    }

    public var schedule: String {
        if let every { return every % 60 == 0 ? "每 \(every / 60) 分钟" : "每 \(every) 秒" }
        if !at.isEmpty { return (weekdays ? "工作日 " : "每天 ") + at.map(\.text).joined(separator: "、") }
        return "常驻"
    }

    static let namePattern = try! NSRegularExpression(pattern: "^[a-z0-9][a-z0-9-]{0,30}$")
    static func validName(_ s: String) -> Bool {
        namePattern.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) != nil
    }
}

public enum BotServices {
    public static let labelPrefix = "dev.ccdesk.bot."

    public static func label(botID: String, service: String) -> String { "\(labelPrefix)\(botID).\(service)" }

    public static let defaultPath = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin:" + NSHomeDirectory() + "/.local/bin:" + NSHomeDirectory() + "/.cc-desk/bin"

    /// launchd 配置。日志写家目录 logs/<name>.log；环境只带家目录（不带 CC_DESK_BOT：那是「在机器人运行里」的意思）。
    public static func plist(_ s: BotService, home: BotHome) -> [String: Any] {
        guard let id = home.config.id else { return [:] }
        var env = ["PATH": defaultPath, "CC_DESK_BOT_HOME": home.directory.path, "LANG": "zh_CN.UTF-8"]
        for (k, v) in s.env { env[k] = v }
        let log = home.directory.appendingPathComponent("logs/\(s.name).log").path
        var p: [String: Any] = [
            "Label": label(botID: id, service: s.name),
            "ProgramArguments": s.run.map { ($0 as NSString).expandingTildeInPath },
            "WorkingDirectory": ((s.cwd ?? home.directory.path) as NSString).expandingTildeInPath,
            "EnvironmentVariables": env,
            "StandardOutPath": s.quiet ? "/dev/null" : log,
            "StandardErrorPath": log,
            "RunAtLoad": s.isResident || s.every != nil,
        ]
        if s.isResident {
            p["KeepAlive"] = true
            p["ThrottleInterval"] = 10
        }
        // 定时任务跑完就退出，它在后台叫醒的机器人不能跟着被 launchd 收掉。
        if !s.isResident { p["AbandonProcessGroup"] = true }
        if let every = s.every { p["StartInterval"] = every }
        if !s.at.isEmpty {
            p["StartCalendarInterval"] = s.at.flatMap { t -> [[String: Int]] in
                s.weekdays ? (1...5).map { ["Weekday": $0, "Hour": t.hour, "Minute": t.minute] } : [["Hour": t.hour, "Minute": t.minute]]
            }
        }
        return p
    }

    public struct Status: Equatable, Sendable {
        public var service: String
        public var label: String
        public var schedule: String
        public var installed: Bool
        public var loaded: Bool
        public var pid: Int32?
        public var lastExit: Int32?

        public var text: String {
            if !installed { return "没装" }
            if !loaded { return "停了" }
            if let pid { return "在跑（pid \(pid)）" }
            if let lastExit, lastExit != 0 { return "上次退出码 \(lastExit)" }
            return "等下次（上次正常）"
        }
    }
}

/// 装、卸、看状态。launchctl 和文件系统都可替换，测试不碰真的 launchd。
public struct BotServiceManager {
    public var agentsDir: URL
    /// 跑 launchctl，返回（退出码，输出）。
    public var launchctl: ([String]) -> (Int32, String)

    public init(agentsDir: URL = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/LaunchAgents", isDirectory: true),
                launchctl: @escaping ([String]) -> (Int32, String) = BotServiceManager.runLaunchctl) {
        self.agentsDir = agentsDir
        self.launchctl = launchctl
    }

    /// 输出写临时文件、等进程结束再读，不用管道读到 EOF：App 里别的线程同时起的常驻进程（tmux、slackeye）
    /// 可能继承管道的写端，EOF 就永远不来，这里会一直卡住（12-17 机器人区整块不显示就是这样）。
    public static func runLaunchctl(_ args: [String]) -> (Int32, String) {
        BotProcess.run("/bin/launchctl", args, cwd: nil)
    }

    var domain: String { "gui/\(getuid())" }

    func file(_ label: String) -> URL { agentsDir.appendingPathComponent(label + ".plist") }

    /// 按 bot.toml 装好：内容变了才重装（不变的不打断）；配置里没有了的卸掉。返回做了什么。
    public func sync(_ home: BotHome) throws -> [String] {
        guard let id = home.config.id else {
            return home.config.services.isEmpty ? [] : ["没写 id（英文短名），装不了后台任务"]
        }
        var done: [String] = []
        try FileManager.default.createDirectory(at: agentsDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: home.directory.appendingPathComponent("logs", isDirectory: true),
                                                withIntermediateDirectories: true)
        var wanted: Set<String> = []
        for s in home.config.services {
            let label = BotServices.label(botID: id, service: s.name)
            wanted.insert(label)
            let data = try PropertyListSerialization.data(fromPropertyList: BotServices.plist(s, home: home), format: .xml, options: 0)
            let url = file(label)
            if (try? Data(contentsOf: url)) == data, loaded(label) { continue }
            _ = launchctl(["bootout", "\(domain)/\(label)"])
            try data.write(to: url, options: .atomic)
            let (code, out) = launchctl(["bootstrap", domain, url.path])
            done.append(code == 0 ? "装好 \(s.name)（\(s.schedule)）" : "装 \(s.name) 失败：\(out.trimmingCharacters(in: .whitespacesAndNewlines))")
        }
        let prefix = BotServices.labelPrefix + id + "."
        for url in (try? FileManager.default.contentsOfDirectory(at: agentsDir, includingPropertiesForKeys: nil)) ?? [] {
            let label = url.deletingPathExtension().lastPathComponent
            guard url.pathExtension == "plist", label.hasPrefix(prefix), !wanted.contains(label) else { continue }
            _ = launchctl(["bootout", "\(domain)/\(label)"])
            try? FileManager.default.removeItem(at: url)
            done.append("卸掉 \(label.dropFirst(prefix.count))（配置里没有了）")
        }
        return done
    }

    /// 卸掉这个机器人的全部后台任务（删机器人、或者暂停它时用）。
    public func removeAll(_ home: BotHome) -> [String] {
        guard let id = home.config.id else { return [] }
        let prefix = BotServices.labelPrefix + id + "."
        var done: [String] = []
        for url in (try? FileManager.default.contentsOfDirectory(at: agentsDir, includingPropertiesForKeys: nil)) ?? [] {
            let label = url.deletingPathExtension().lastPathComponent
            guard url.pathExtension == "plist", label.hasPrefix(prefix) else { continue }
            _ = launchctl(["bootout", "\(domain)/\(label)"])
            try? FileManager.default.removeItem(at: url)
            done.append("卸掉 \(label.dropFirst(prefix.count))")
        }
        return done
    }

    public func loaded(_ label: String) -> Bool { launchctl(["list", label]).0 == 0 }

    public func status(_ home: BotHome) -> [BotServices.Status] {
        guard let id = home.config.id else { return [] }
        return home.config.services.map { s in
            let label = BotServices.label(botID: id, service: s.name)
            var st = BotServices.Status(service: s.name, label: label, schedule: s.schedule,
                                        installed: FileManager.default.fileExists(atPath: file(label).path), loaded: false)
            let (code, out) = launchctl(["list", label])
            if code == 0 {
                st.loaded = true
                st.pid = Self.field(out, "PID").flatMap { Int32($0) }
                st.lastExit = Self.field(out, "LastExitStatus").flatMap { Int32($0) }
            }
            return st
        }
    }

    /// 重启（常驻的杀掉重起；定时的马上跑一次）。
    public func restart(_ home: BotHome, service: String) -> (Bool, String) {
        guard let id = home.config.id else { return (false, "没写 id") }
        guard home.config.services.contains(where: { $0.name == service }) else { return (false, "没有这个任务：\(service)") }
        let (code, out) = launchctl(["kickstart", "-k", "\(domain)/\(BotServices.label(botID: id, service: service))"])
        return (code == 0, code == 0 ? "已重启 \(service)" : out.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// `launchctl list <label>` 输出里的 `"PID" = 123;`。
    static func field(_ out: String, _ key: String) -> String? {
        for line in out.split(separator: "\n") {
            let t = line.trimmingCharacters(in: .whitespaces)
            guard t.hasPrefix("\"\(key)\" = ") else { continue }
            return String(t.dropFirst(key.count + 5).dropLast(t.hasSuffix(";") ? 1 : 0)).trimmingCharacters(in: .whitespaces)
        }
        return nil
    }
}

/// 跑一个短命令拿输出（launchctl、git）。输出写临时文件、等进程结束再读，不用管道读到 EOF：
/// App 里别的线程同时起的常驻进程（tmux、slackeye）可能继承管道的写端，EOF 就永远不来，会一直卡住。
public enum BotProcess {
    /// timeout：超时就结束整个进程，退出码记 124（同 coreutils 的 timeout）。
    public static func run(_ executable: String, _ args: [String], cwd: URL?, timeout: TimeInterval? = nil) -> (Int32, String) {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("ccdesk-run-\(UUID().uuidString).out")
        guard FileManager.default.createFile(atPath: url.path, contents: nil),
              let handle = try? FileHandle(forWritingTo: url) else { return (127, "建不了临时文件") }
        defer { try? FileManager.default.removeItem(at: url) }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: executable)
        p.arguments = args
        if let cwd { p.currentDirectoryURL = cwd }
        p.standardOutput = handle
        p.standardError = handle
        p.standardInput = FileHandle.nullDevice
        do { try p.run() } catch { try? handle.close(); return (127, "\(error)") }
        var timedOut = false
        if let timeout {
            let done = DispatchSemaphore(value: 0)
            p.terminationHandler = { _ in done.signal() }
            if p.isRunning, done.wait(timeout: .now() + timeout) == .timedOut {
                timedOut = true
                p.terminate()
            }
        }
        p.waitUntilExit()
        try? handle.close()
        let data = (try? Data(contentsOf: url)) ?? Data()
        return (timedOut ? 124 : p.terminationStatus, String(decoding: data, as: UTF8.self))
    }
}
