import Foundation

/// 机器人的目录（设计 docs/specs/2026-12-17-bots-design.md §3）：每个机器人一个家目录，里面有 bot.toml、SOUL.md、MEMORY.md、
/// memory/、skills/ 和一个本地 git 仓库。数据库（Items、会话、运行记录）在 `~/.cc-desk/bots.sqlite`。
/// `CC_DESK_BOTS_ROOT` / `CC_DESK_BOTS_DB` 可以换位置（测试、试界面用）。
public enum BotPaths {
    public static let defaultRoot = URL(fileURLWithPath: NSHomeDirectory())
        .appendingPathComponent("Documents/CC Desk/机器人", isDirectory: true)
    public static let defaultDatabase = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".cc-desk/bots.sqlite")

    public static func root(_ env: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        if let path = env["CC_DESK_BOTS_ROOT"], !path.isEmpty {
            return URL(fileURLWithPath: (path as NSString).expandingTildeInPath, isDirectory: true)
        }
        return defaultRoot
    }

    public static func database(_ env: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        if let path = env["CC_DESK_BOTS_DB"], !path.isEmpty {
            return URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
        }
        return defaultDatabase
    }

    /// 进程启动时的根目录（侧栏、历史索引频繁判断，不每次读环境变量）。
    public static let currentRoot = root()

    /// cwd 在机器人根目录下：这样的 Claude 进程是机器人的运行，不进侧栏的会话列表、不进历史搜索。
    public static func isBotDirectory(_ cwd: String, root: URL = BotPaths.currentRoot) -> Bool {
        let path = root.standardizedFileURL.path
        return cwd == path || cwd.hasPrefix(path + "/")
    }

    /// 机器人名字：不能空、不能有路径分隔符、不能以点开头（会变成隐藏目录或跑出根目录）。
    public static func isValidName(_ name: String) -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmed.isEmpty && trimmed == name && !name.contains("/") && !name.hasPrefix(".") && name.count <= 64
    }
}

/// bot.toml（设计 §3.1）。缺的项用默认值；写错（类型不对、取值不认识）抛错，带上是哪一项。
public struct BotConfig: Equatable, Sendable {
    public enum PermissionMode: String, Sendable { case ask, deny }

    public var name: String
    public var title: String
    public var agent: String = "claude"
    public var model: String?
    public var mcp: [String]?
    public var maxMinutes: Int = 30
    /// Slack 用户 id；空 = 只有主人；含 "*" = 所在频道的所有人。
    public var whoCanAsk: [String] = []
    public var owner: String?
    public var allow: [String] = []
    /// 只有自动模式才放行的（写操作）。辅助模式下不传，机器人想做也执行不了。
    public var autoAllow: [String] = []
    /// 主人本人交代的事不受白名单限制（只拦 deny）。`[permissions] owner = "all"`（默认）/ `"allow"`（主人的也只认白名单）。
    public var ownerUnrestricted = true
    /// 默认模式；手动切换、每天的自动时段、按人 / 线程的设置会覆盖它（见 BotMode.resolve）。
    public var defaultMode: BotMode = .assist
    /// 对外（在群里、私信里替主人和别人说话）还是本地（只给主人干活）。对外的才有「不做承诺」「本机信息不外泄」这些规矩和检查。
    /// 没写按对外处理（宁可多管）。
    public var audience: Audience = .external

    public enum Audience: String, Sendable, Codable {
        case external, local
        public var label: String { self == .external ? "对外" : "本地" }
    }
    /// 每天（北京时间）自动模式的时段，如 "00:00-09:00"；跨零点可以。
    public var autoWindows: [BotMode.Window] = []
    /// 运行时用的 Claude 长期令牌文件（`claude setup-token` 生成）；没有就用本机登录。
    public var tokenFile: String?
    /// 英文短名（小写字母、数字、短横线），后台任务名用：dev.ccdesk.bot.<id>.<任务名>。
    public var id: String?
    /// 常驻 / 定时任务（`[[service]]`）。
    public var services: [BotService] = []
    /// 头像上的字：名字（「 · 」前面那段）去掉开头的「小 / 老 / 阿」后的第一个字，比如「小安 · 助理」→「安」。
    public var avatarText: String {
        let name = title.components(separatedBy: "·").first?.trimmingCharacters(in: .whitespaces) ?? title
        var chars = Array(name)
        if chars.count >= 2, ["小", "老", "阿"].contains(String(chars[0])) { chars.removeFirst() }
        return chars.first.map(String.init) ?? "?"
    }

    /// 头像底色的序号：bot.toml 写了 color（0–5）用它，没写按名字算（同一个机器人永远同一种颜色）。
    public var color: Int?
    public var avatarHue: Int {
        color ?? Int(name.unicodeScalars.reduce(UInt32(7)) { ($0 &* 31) &+ $1.value } % 6)
    }

    /// 公共放行清单（机器人根目录下 .presets/<名字>.txt，一行一条规则，# 开头是注释），加载时并进 allow。
    public var presets: [String] = []

    /// 家目录以外还能访问的目录（比如代码仓库 ~/Documents/work/code），运行时 --add-dir。
    public var dirs: [String] = []
    /// 明确禁止的规则（优先于 allow）。
    public var deny: [String] = []
    /// 用哪些技能（`~/.claude/skills/<名字>`）。只是声明和展示；能做什么由 allow / deny 决定。
    public var skills: [String] = []
    public var permissionMode: PermissionMode = .ask
    public var wakesPerHour: Int = 30
    public var concurrent: Int = 2
    public var memoryLoadLines: Int = 200
    public var nightlyTidy: Bool = false
    /// 阶段 3 的运行器（`ccdesk bot wake`）做好之前，`bot tick` 复查一件事时用这条命令叫醒机器人。
    /// `{item}` 换成 Item 编号，`{bot}` 换成机器人名字。没配就不叫醒，直接转成「等你」。
    public var wakeCommand: String?

    public init(name: String, title: String? = nil) {
        self.name = name
        self.title = title ?? name
    }

    public var anyoneCanAsk: Bool { whoCanAsk.contains("*") }

    /// 运行时传给 `claude --settings` 的权限（配合 `--setting-sources user`，工作目录里的 .claude 设置不生效）。
    /// 没写任何规则时返回 nil（调用方照旧）。
    public var permissionSettingsJSON: String? { permissionSettingsJSON(mode: .assist) }

    /// 按模式给的权限：自动模式多放行 autoAllow。
    /// fromOwner：这一轮是主人本人交代的（或源头是主人的单）。主人和别人的权限不一样（12-22 主人定）：
    /// bot.toml 的 `[permissions] owner = "all"`（默认）时，主人交代的事不被白名单卡住，名单外的工具也放行，deny 照样拦；
    /// 写成 `owner = "allow"` 的机器人，主人交代的也只认白名单。别人触发的一律只认白名单。
    public func permissionSettingsJSON(mode: BotMode, fromOwner: Bool = false) -> String? {
        let allowed = allow + (mode == .auto ? autoAllow : [])
        let open = fromOwner && ownerUnrestricted
        guard !allowed.isEmpty || !deny.isEmpty || open else { return nil }
        var permissions: [String: Any] = ["allow": allowed, "deny": deny]
        if open { permissions["defaultMode"] = "bypassPermissions" }
        let body: [String: Any] = ["permissions": permissions]
        guard let data = try? JSONSerialization.data(withJSONObject: body, options: [.sortedKeys, .withoutEscapingSlashes]) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    /// 某个 Slack 用户能不能叫醒它：主人永远可以；名单里有「*」时谁都可以。
    public func canAsk(_ user: String) -> Bool {
        if anyoneCanAsk { return true }
        if let owner, owner == user { return true }
        return whoCanAsk.contains(user)
    }

    public struct Invalid: Error, Equatable, CustomStringConvertible {
        public let message: String
        public var description: String { "bot.toml：\(message)" }
    }

    /// 解析 bot.toml。folderName：家目录名，`name` 没写时用它；写了但和目录名不同也以目录名为准（目录名才是身份）。
    public static func parse(_ text: String, folderName: String) throws -> BotConfig {
        let doc: [String: TOMLValue]
        do {
            doc = try MiniTOML.parse(text)
        } catch {
            throw Invalid(message: "\(error)")
        }
        var config = BotConfig(name: folderName)
        if let title = try string(doc, "title") { config.title = title }
        if let agent = try string(doc, "agent") {
            guard agent == "claude" else { throw Invalid(message: "agent 目前只支持 claude（写的是 \(agent)）") }
            config.agent = agent
        }
        config.model = try string(doc, "model")
        config.mcp = try strings(doc, "mcp")
        if let v = try strings(doc, "skills") { config.skills = v }
        if let v = try strings(doc, "dirs") { config.dirs = v }
        if let v = try strings(doc, "presets") { config.presets = v }
        if let v = doc["color"] {
            guard let i = v.intValue, (0..<6).contains(i) else { throw Invalid(message: "color 写 0 到 5 的整数") }
            config.color = i
        }
        if let v = try positiveInt(doc, "max_minutes") { config.maxMinutes = v }
        config.wakeCommand = try string(doc, "wake_command")
        config.tokenFile = try string(doc, "token_file")
        if let id = try string(doc, "id") {
            guard BotService.validName(id) else { throw Invalid(message: "id 只能用小写字母、数字、短横线（写的是 \(id)）") }
            config.id = id
        }
        if let raw = doc["service"] {
            guard let list = raw.arrayValue else { throw Invalid(message: "service 要写成 [[service]]") }
            for (i, v) in list.enumerated() {
                guard let t = v.tableValue else { throw Invalid(message: "第 \(i + 1) 个 [[service]] 不是表") }
                let where_ = "第 \(i + 1) 个 [[service]]"
                guard let name = try string(t, "name", prefix: "service."), BotService.validName(name) else {
                    throw Invalid(message: "\(where_) 要有 name（小写字母、数字、短横线）")
                }
                guard let run = try strings(t, "run", prefix: "service."), !run.isEmpty else {
                    throw Invalid(message: "\(where_)（\(name)）要有 run = [\"命令\", \"参数\", …]")
                }
                var s = BotService(name: name, run: run)
                s.every = try positiveInt(t, "every", prefix: "service.")
                if let at = try strings(t, "at", prefix: "service.") {
                    s.at = try at.map {
                        guard let c = BotService.ClockTime(parse: $0) else { throw Invalid(message: "\(name) 的 at「\($0)」要写成 HH:MM") }
                        return c
                    }
                }
                if s.every != nil && !s.at.isEmpty { throw Invalid(message: "\(name)：every 和 at 只能写一个") }
                if let w = t["weekdays"] {
                    guard let b = w.boolValue else { throw Invalid(message: "\(name) 的 weekdays 要写 true 或 false") }
                    s.weekdays = b
                }
                s.cwd = try string(t, "cwd", prefix: "service.")
                if let q = t["quiet"] {
                    guard let b = q.boolValue else { throw Invalid(message: "\(name) 的 quiet 要写 true 或 false") }
                    s.quiet = b
                }
                if let e = t["env"] {
                    guard let et = e.tableValue else { throw Invalid(message: "\(name) 的 env 要写成 { KEY = \"值\" }") }
                    for (k, v) in et {
                        guard let sv = v.stringValue else { throw Invalid(message: "\(name) 的 env.\(k) 要是字符串") }
                        s.env[k] = sv
                    }
                }
                if config.services.contains(where: { $0.name == name }) { throw Invalid(message: "[[service]] 有两个都叫 \(name)") }
                config.services.append(s)
            }
        }
        if let raw = try string(doc, "audience") {
            guard let v = Audience(rawValue: raw) else { throw Invalid(message: "audience 只能是 external（对外）或 local（本地）（写的是 \(raw)）") }
            config.audience = v
        }

        let mode = try table(doc, "mode")
        if let raw = try string(mode, "default", prefix: "mode.") {
            guard let m = BotMode(rawValue: raw) else { throw Invalid(message: "mode.default 只能是 assist 或 auto（写的是 \(raw)）") }
            config.defaultMode = m
        }
        if let windows = try strings(mode, "auto_windows", prefix: "mode.") {
            config.autoWindows = try windows.map {
                guard let w = BotMode.Window(parse: $0) else { throw Invalid(message: "mode.auto_windows 的「\($0)」要写成 HH:MM-HH:MM") }
                return w
            }
        }

        let access = try table(doc, "access")
        if let v = try strings(access, "who_can_ask", prefix: "access.") { config.whoCanAsk = v }
        config.owner = try string(access, "owner", prefix: "access.")

        let permissions = try table(doc, "permissions")
        if let v = try strings(permissions, "allow", prefix: "permissions.") { config.allow = v }
        if let v = try strings(permissions, "deny", prefix: "permissions.") { config.deny = v }
        if let v = try strings(permissions, "auto_allow", prefix: "permissions.") { config.autoAllow = v }
        if let v = try string(permissions, "owner", prefix: "permissions.") {
            guard v == "all" || v == "allow" else { throw Invalid(message: "permissions.owner 只能是 \"all\" 或 \"allow\"（写的是 \(v)）") }
            config.ownerUnrestricted = v == "all"
        }
        if let raw = try string(permissions, "mode", prefix: "permissions.") {
            guard let mode = PermissionMode(rawValue: raw) else {
                throw Invalid(message: "permissions.mode 只能是 ask 或 deny（写的是 \(raw)）")
            }
            config.permissionMode = mode
        }

        let budget = try table(doc, "budget")
        if let v = try positiveInt(budget, "wakes_per_hour", prefix: "budget.") { config.wakesPerHour = v }
        if let v = try positiveInt(budget, "concurrent", prefix: "budget.") { config.concurrent = v }

        let memory = try table(doc, "memory")
        if let v = try positiveInt(memory, "load_lines", prefix: "memory.") { config.memoryLoadLines = v }
        if let v = memory["nightly_tidy"] {
            guard let b = v.boolValue else { throw Invalid(message: "memory.nightly_tidy 要写 true 或 false") }
            config.nightlyTidy = b
        }
        return config
    }

    private static func table(_ doc: [String: TOMLValue], _ key: String) throws -> [String: TOMLValue] {
        guard let v = doc[key] else { return [:] }
        guard let t = v.tableValue else { throw Invalid(message: "[\(key)] 应该是一个表") }
        return t
    }

    private static func string(_ t: [String: TOMLValue], _ key: String, prefix: String = "") throws -> String? {
        guard let v = t[key] else { return nil }
        guard let s = v.stringValue else { throw Invalid(message: "\(prefix)\(key) 应该是字符串") }
        let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func strings(_ t: [String: TOMLValue], _ key: String, prefix: String = "") throws -> [String]? {
        guard let v = t[key] else { return nil }
        guard let a = v.arrayValue else { throw Invalid(message: "\(prefix)\(key) 应该是字符串数组") }
        return try a.map {
            guard let s = $0.stringValue else { throw Invalid(message: "\(prefix)\(key) 里只能放字符串") }
            return s
        }
    }

    private static func positiveInt(_ t: [String: TOMLValue], _ key: String, prefix: String = "") throws -> Int? {
        guard let v = t[key] else { return nil }
        guard let i = v.intValue, i > 0 else { throw Invalid(message: "\(prefix)\(key) 应该是正整数") }
        return i
    }
}

/// 一个机器人：家目录加配置。
public struct BotHome: Equatable, Sendable {
    public var config: BotConfig
    public var directory: URL

    public var name: String { config.name }
    public var configURL: URL { directory.appendingPathComponent("bot.toml") }
    public var soulURL: URL { directory.appendingPathComponent("SOUL.md") }
    public var memoryURL: URL { directory.appendingPathComponent("MEMORY.md") }
    public var memoryDirectory: URL { directory.appendingPathComponent("memory", isDirectory: true) }

    public init(config: BotConfig, directory: URL) {
        self.config = config
        self.directory = directory
    }

    public func soul() -> String { (try? String(contentsOf: soulURL, encoding: .utf8)) ?? "" }
    public func memory() -> String { (try? String(contentsOf: memoryURL, encoding: .utf8)) ?? "" }

    /// 读一个家目录：没有 bot.toml 返回 nil（不是机器人）；bot.toml 写错抛错。
    public static func load(_ directory: URL) throws -> BotHome? {
        let url = directory.appendingPathComponent("bot.toml")
        guard let data = FileManager.default.contents(atPath: url.path) else { return nil }
        var config = try BotConfig.parse(String(decoding: data, as: UTF8.self), folderName: directory.lastPathComponent)
        for name in config.presets {
            let file = directory.deletingLastPathComponent().appendingPathComponent(".presets/\(name).txt")
            guard let text = try? String(contentsOf: file, encoding: .utf8) else {
                throw BotConfig.Invalid(message: "presets 里的「\(name)」找不到（应在 \(file.path)）")
            }
            let rules = text.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty && !$0.hasPrefix("#") }
            config.allow += rules.filter { !config.allow.contains($0) }
        }
        return BotHome(config: config, directory: directory)
    }

    /// 根目录下所有机器人（按名字排序）。bot.toml 写错的放进 broken，不影响其他机器人。
    public static func all(root: URL = BotPaths.root()) -> (bots: [BotHome], broken: [(name: String, error: String)]) {
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? [])
            .filter { !$0.hasPrefix(".") }.sorted()
        var bots: [BotHome] = []
        var broken: [(name: String, error: String)] = []
        for name in names {
            let dir = root.appendingPathComponent(name, isDirectory: true)
            do {
                if let bot = try load(dir) { bots.append(bot) }
            } catch {
                broken.append((name, "\(error)"))
            }
        }
        return (bots, broken)
    }

    public static func named(_ name: String, root: URL = BotPaths.root()) throws -> BotHome? {
        guard BotPaths.isValidName(name) else { return nil }
        return try load(root.appendingPathComponent(name, isDirectory: true))
    }
}

/// 机器人的模式（设计 §17 之后的补充）：辅助 = 给建议 / 草稿，写操作等人点；自动 = 在权限内直接做。
public enum BotMode: String, Codable, Sendable, CaseIterable {
    case assist, auto

    public var label: String { self == .auto ? "自动" : "辅助" }

    /// 每天的一个时段（北京时间，分钟数），end <= start 表示跨零点。
    public struct Window: Equatable, Sendable, Codable {
        public var start: Int
        public var end: Int

        public init(start: Int, end: Int) {
            self.start = start
            self.end = end
        }

        public init?(parse text: String) {
            let parts = text.split(separator: "-").map { $0.trimmingCharacters(in: .whitespaces) }
            func minutes(_ s: String) -> Int? {
                let hm = s.split(separator: ":").compactMap { Int($0) }
                guard hm.count == 2, (0...24).contains(hm[0]), (0..<60).contains(hm[1]) else { return nil }
                return hm[0] * 60 + hm[1]
            }
            guard parts.count == 2, let a = minutes(parts[0]), let b = minutes(parts[1]) else { return nil }
            start = a
            end = b
        }

        public func contains(_ date: Date) -> Bool {
            var cal = Calendar(identifier: .gregorian)
            cal.timeZone = TimeZone(identifier: "Asia/Shanghai")!
            let c = cal.dateComponents([.hour, .minute], from: date)
            let m = (c.hour ?? 0) * 60 + (c.minute ?? 0)
            return start < end ? (m >= start && m < end) : (m >= start || m < end)
        }

        public var text: String { String(format: "%02d:%02d-%02d:%02d", start / 60, start % 60, end / 60, end % 60) }
    }

    /// 手动切换 / 按人、按线程的设置（存在数据库里）。key 为空 = 整个机器人。
    public struct Override: Equatable, Sendable, Codable {
        public var bot: String
        public var key: String
        public var mode: BotMode
        public var until: Date?
        public var by: String
        public var reason: String?
        public var at: Date

        public init(bot: String, key: String = "", mode: BotMode, until: Date? = nil, by: String, reason: String? = nil, at: Date) {
            self.bot = bot
            self.key = key
            self.mode = mode
            self.until = until
            self.by = by
            self.reason = reason
            self.at = at
        }

        public func active(_ now: Date) -> Bool { until.map { now < $0 } ?? true }
    }

    /// 现在是什么模式、为什么：按人 / 线程的设置 > 手动切换（没过期）> 每天的自动时段 > 默认。
    /// keys：这次叫醒相关的键（对话键、发件人 id 等），任一命中就用它。
    public static func resolve(_ config: BotConfig, overrides: [Override], keys: [String] = [], now: Date)
        -> (mode: BotMode, why: String) {
        let live = overrides.filter { $0.bot == config.name && $0.active(now) }
        if let o = live.first(where: { !$0.key.isEmpty && keys.contains($0.key) }) {
            return (o.mode, "按「\(o.key)」单独设置")
        }
        if let o = live.first(where: { $0.key.isEmpty }) {
            return (o.mode, "\(o.by) 手动切换" + (o.until.map { "，到 \(Self.hm($0))" } ?? ""))
        }
        if let w = config.autoWindows.first(where: { $0.contains(now) }) {
            return (.auto, "每天 \(w.text) 自动")
        }
        return (config.defaultMode, "默认")
    }

    static func hm(_ d: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "Asia/Shanghai")
        f.dateFormat = "MM-dd HH:mm"
        return f.string(from: d)
    }
}
