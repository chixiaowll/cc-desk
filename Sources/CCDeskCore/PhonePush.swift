import Foundation

// 推送到手机（设置 › 通知 › 推送到手机）的纯逻辑：设置、是否推送、限流去重、各服务的请求格式。
// App 层（PhonePushCenter）负责读 Keychain、判断是否离开、发 HTTP 请求。

/// 推送服务。
public enum PushProvider: String, CaseIterable, Identifiable, Sendable {
    case none, bark, ntfy, webhook
    public var id: String { rawValue }
}

/// 什么时候推送。
public enum PushCondition: String, CaseIterable, Identifiable, Sendable {
    /// 每次都推送（仍受事件开关与限流约束）。
    case always
    /// 只在离开 Mac 时：空闲 ≥ 3 分钟或屏幕已锁定。
    case whenAway
    public var id: String { rawValue }
}

/// 推送设置（UserDefaults）。密钥类的值（Bark 设备 key、ntfy 主题与令牌、Webhook 地址）不在这里，见 `PushSecretKey`。
public struct PushSettings: Equatable, Sendable {
    public static let providerKey = "pushProvider"
    public static let barkServerKey = "pushBarkServer"
    public static let ntfyServerKey = "pushNtfyServer"
    public static let onWaitingKey = "pushOnWaiting"
    public static let onFinishedKey = "pushOnFinished"
    public static let conditionKey = "pushCondition"
    public static let includeReasonKey = "pushIncludeReason"
    public static let alsoBarkKey = "pushAlsoBark"

    public static let defaultBarkServer = "https://api.day.app"
    public static let defaultNtfyServer = "https://ntfy.sh"

    public var provider: PushProvider
    public var barkServer: String
    public var ntfyServer: String
    public var onWaiting: Bool
    public var onFinished: Bool
    public var condition: PushCondition
    /// 推送正文里带上等待原因（要批准的命令）；关闭时只说「等批准」（命令可能含路径、主机名等敏感内容）。
    public var includeReason: Bool
    /// 选了 ntfy 时同时也发一份到 Bark（从 Bark 换到 ntfy 的过渡期两边都收）。
    public var alsoBark: Bool

    public init(provider: PushProvider = .none, barkServer: String = PushSettings.defaultBarkServer,
                ntfyServer: String = PushSettings.defaultNtfyServer, onWaiting: Bool = true, onFinished: Bool = false,
                condition: PushCondition = .whenAway, includeReason: Bool = true, alsoBark: Bool = false) {
        self.provider = provider
        self.barkServer = barkServer
        self.ntfyServer = ntfyServer
        self.onWaiting = onWaiting
        self.onFinished = onFinished
        self.condition = condition
        self.includeReason = includeReason
        self.alsoBark = alsoBark
    }

    /// 这次要发给哪些服务：所选的那个；选了 ntfy、开着「同时也发到 Bark」且填过设备 Key 时再加上 Bark。
    public func providers(_ secrets: PushSecrets) -> [PushProvider] {
        guard provider != .none else { return [] }
        return provider == .ntfy && alsoBark && !secrets.barkDeviceKey.isEmpty ? [.ntfy, .bark] : [provider]
    }

    public static func load(_ defaults: UserDefaults = .standard) -> PushSettings {
        func text(_ key: String, _ fallback: String) -> String {
            let value = defaults.string(forKey: key)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return value.isEmpty ? fallback : value
        }
        return PushSettings(
            provider: PushProvider(rawValue: defaults.string(forKey: providerKey) ?? "") ?? .none,
            barkServer: text(barkServerKey, defaultBarkServer),
            ntfyServer: text(ntfyServerKey, defaultNtfyServer),
            onWaiting: defaults.object(forKey: onWaitingKey) as? Bool ?? true,
            onFinished: defaults.object(forKey: onFinishedKey) as? Bool ?? false,
            condition: PushCondition(rawValue: defaults.string(forKey: conditionKey) ?? "") ?? .whenAway,
            includeReason: defaults.object(forKey: includeReasonKey) as? Bool ?? true,
            alsoBark: defaults.bool(forKey: alsoBarkKey))
    }

    /// 设置里的提醒：密钥（ntfy 令牌 / Bark 设备 key）会以明文 http 发到不是本机的服务器。
    public func sendsSecretInPlaintext(_ secrets: PushSecrets) -> Bool {
        providers(secrets).contains { provider in
            switch provider {
            case .none, .webhook: return false
            case .bark: return !secrets.barkDeviceKey.isEmpty && Self.isPlainRemoteHTTP(barkServer)
            case .ntfy: return !secrets.ntfyToken.isEmpty && Self.isPlainRemoteHTTP(ntfyServer)
            }
        }
    }

    /// http://（不是 https）且主机不是本机（localhost / 127.x / ::1）。
    public static func isPlainRemoteHTTP(_ text: String) -> Bool {
        guard let url = PushRequestBuilder.httpURL(text), url.scheme?.lowercased() == "http",
              let host = url.host?.lowercased() else { return false }
        let local = host == "localhost" || host.hasSuffix(".localhost") || host.hasPrefix("127.") || host == "::1"
            || host == "[::1]"
        return !local
    }

    public func allows(_ kind: StatusEvent.Kind) -> Bool {
        switch kind {
        case .needsInput: return onWaiting
        case .finished: return onFinished
        }
    }
}

/// Keychain 里的推送密钥（generic password，service 见 `PushSecrets.service`，account 为 rawValue）。
public enum PushSecretKey: String, CaseIterable, Sendable {
    case barkDeviceKey = "bark.deviceKey"
    /// ntfy.sh 上的主题名就是事实上的密码（知道主题就能订阅），所以也放 Keychain。
    case ntfyTopic = "ntfy.topic"
    case ntfyToken = "ntfy.token"
    case webhookURL = "webhook.url"
}

/// 存取密钥的抽象：App 用 Keychain，测试用内存实现（测试不碰真实 Keychain）。
public protocol SecretStore: AnyObject {
    func read(_ account: String) -> String?
    /// value 为 nil 或空白时删除。
    func write(_ value: String?, account: String) throws
}

public final class InMemorySecretStore: SecretStore {
    private var values: [String: String]
    private let lock = NSLock()

    public init(_ values: [String: String] = [:]) {
        self.values = values
    }

    public func read(_ account: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return values[account]
    }

    public func write(_ value: String?, account: String) throws {
        lock.lock()
        defer { lock.unlock() }
        let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        values[account] = trimmed.isEmpty ? nil : trimmed
    }
}

public struct PushSecrets: Equatable, Sendable {
    public static let service = "dev.local.ccdesk.push"

    public var barkDeviceKey: String
    public var ntfyTopic: String
    public var ntfyToken: String
    public var webhookURL: String

    public init(barkDeviceKey: String = "", ntfyTopic: String = "", ntfyToken: String = "", webhookURL: String = "") {
        self.barkDeviceKey = barkDeviceKey
        self.ntfyTopic = ntfyTopic
        self.ntfyToken = ntfyToken
        self.webhookURL = webhookURL
    }

    public static func load(_ store: SecretStore) -> PushSecrets {
        func value(_ key: PushSecretKey) -> String {
            store.read(key.rawValue)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        }
        return PushSecrets(barkDeviceKey: value(.barkDeviceKey), ntfyTopic: value(.ntfyTopic),
                           ntfyToken: value(.ntfyToken), webhookURL: value(.webhookURL))
    }
}

/// 推送的事件状态（webhook 的 `status` 字段）。
public enum PushStatus: String, Sendable {
    case waiting, finished, test
    /// 收件箱里新的「需要你」、`ccdesk notify`（设计 §39）：和等批准一样要你出手。
    case notice

    /// 要你马上出手的（Bark 时效性通知、ntfy 高优先级）。
    var isUrgent: Bool { self == .waiting || self == .notice }
}

/// 推送上的操作按钮（只有 ntfy 支持）：在手机上点了以后，`command` 经 ntfy 的回传主题送回这台 Mac（见 `PushReply`）。
public struct PushAction: Equatable, Sendable {
    public let label: String
    public let command: String

    public init(label: String, command: String) {
        self.label = label
        self.command = command
    }
}

/// 一条推送的内容：只有项目名、会话标题、状态和简短原因，不带对话内容。
public struct PushMessage: Equatable, Sendable {
    /// 原因（如等待批准的命令）最多保留的字数。
    public static let reasonLimit = 100
    /// 会话标题最多保留的字数。
    public static let titleLimit = 60

    public let title: String
    public let body: String
    public let session: String
    public let project: String
    public let status: PushStatus
    public var url: String?
    public var actions: [PushAction] = []

    public init(title: String, body: String, session: String, project: String, status: PushStatus, url: String? = nil) {
        self.title = title
        self.body = body
        self.session = session
        self.project = project
        self.status = status
        self.url = url
    }

    /// 标题「<项目> · <会话标题>」（两者相同或项目为空时只写会话标题）；正文「等批准：<原因>」「等回答」/「已完成」。
    public static func make(kind: StatusEvent.Kind, project: String, sessionTitle: String, reason: String?,
                            waiting: WaitingKind = .approval) -> PushMessage {
        let session = SidebarBuilder.singleLine(sessionTitle, maxLength: titleLimit)
        let projectName = SidebarBuilder.singleLine(project, maxLength: titleLimit)
        let title = projectName.isEmpty || projectName == session ? session : "\(projectName) · \(session)"
        let status: PushStatus = kind == .needsInput ? .waiting : .finished
        let statusText = kind == .needsInput ? waiting.label : L("status.done")
        let short = reason.map { ApprovalNotification.body($0, limit: reasonLimit) } ?? ""
        let body = short.isEmpty ? statusText : L("push.body", statusText, short)
        return PushMessage(title: title, body: body, session: session, project: projectName, status: status)
    }

    /// includeReason = false：正文不带等待原因（设置「推送里包含原因」关闭时）。
    public static func make(event: StatusEvent, row: SidebarRow, includeReason: Bool = true) -> PushMessage {
        make(kind: event.kind, project: row.groupTitle, sessionTitle: row.notificationName,
             reason: includeReason ? WaitingKind.detail(reason: event.reason, agent: row.session.kind) : nil,
             waiting: .of(reason: event.reason, agent: row.session.kind))
    }

    /// 设置里「发送测试推送」的内容。
    public static func test() -> PushMessage {
        PushMessage(title: L("push.test.title"), body: L("push.test.body"), session: "CC Desk", project: "CC Desk",
                    status: .test)
    }

    /// 收件箱 / `ccdesk notify` 的提醒（设计 §39）：标题和正文由写入方给，正文截短。
    public static func notice(title: String, body: String, source: String, url: String? = nil,
                              actions: [PushAction] = []) -> PushMessage {
        var message = PushMessage(title: SidebarBuilder.singleLine(title, maxLength: titleLimit),
                                  body: ApprovalNotification.body(body.isEmpty ? source : body, limit: reasonLimit),
                                  session: SidebarBuilder.singleLine(title, maxLength: titleLimit), project: source,
                                  status: .notice, url: url)
        message.actions = actions
        return message
    }
}

/// 当前是否离开 Mac 的观测值（App 层用 CGEventSource / CGSession 采集）。
public struct PushPresence: Equatable, Sendable {
    public let idleSeconds: TimeInterval
    public let screenLocked: Bool

    public init(idleSeconds: TimeInterval, screenLocked: Bool) {
        self.idleSeconds = idleSeconds
        self.screenLocked = screenLocked
    }
}

public enum PushPolicy {
    /// 「离开时」：空闲达到这个秒数或屏幕锁定。
    public static let awayIdleSeconds: TimeInterval = 180

    public static func isAway(_ presence: PushPresence) -> Bool {
        presence.screenLocked || presence.idleSeconds >= awayIdleSeconds
    }

    /// 是否要为这个事件推送（不含限流）：已选服务、事件已勾选、满足推送时机。
    public static func shouldPush(_ kind: StatusEvent.Kind, settings: PushSettings, presence: PushPresence) -> Bool {
        guard settings.provider != .none, settings.allows(kind) else { return false }
        switch settings.condition {
        case .always: return true
        case .whenAway: return isAway(presence)
        }
    }

    /// 限流去重的键：同一会话的同一种状态。等批准带上等待编号（episode）：每一次新的批准请求都推送，
    /// 只去掉同一次请求的重复。
    public static func dedupeKey(sessionKey: String, kind: StatusEvent.Kind, episode: Int? = nil) -> String {
        let base = "\(sessionKey)|\(kind == .needsInput ? PushStatus.waiting.rawValue : PushStatus.finished.rawValue)"
        guard kind == .needsInput, let episode else { return base }
        return "\(base)|\(episode)"
    }

    /// 同一键两次推送的最小间隔：完成 30 秒（一问一答的连续几轮不至于全被吞掉），等批准 2 分钟（按次去重）。
    public static func interval(for kind: StatusEvent.Kind) -> TimeInterval {
        kind == .finished ? 30 : 120
    }
}

/// 限流：同一键（会话 + 状态）至少间隔 `perKeyInterval`；所有推送在 `globalWindow` 内最多 `globalLimit` 条。
/// 只在一个线程上使用（App 在主线程）。
public struct PushRateLimiter: Sendable {
    public let perKeyInterval: TimeInterval
    public let globalLimit: Int
    public let globalWindow: TimeInterval
    private var lastByKey: [String: (at: Date, interval: TimeInterval)] = [:]
    private var recent: [Date] = []

    public init(perKeyInterval: TimeInterval = 120, globalLimit: Int = 20, globalWindow: TimeInterval = 3600) {
        self.perKeyInterval = perKeyInterval
        self.globalLimit = globalLimit
        self.globalWindow = globalWindow
    }

    /// 允许时记下这次并返回 true。interval 为该键的最小间隔（默认 `perKeyInterval`）。
    public mutating func admit(key: String, now: Date, interval: TimeInterval? = nil) -> Bool {
        recent.removeAll { now.timeIntervalSince($0) >= globalWindow }
        lastByKey = lastByKey.filter { now.timeIntervalSince($0.value.at) < $0.value.interval }
        guard lastByKey[key] == nil, recent.count < globalLimit else { return false }
        lastByKey[key] = (now, interval ?? perKeyInterval)
        recent.append(now)
        return true
    }
}

/// 发给推送服务的 HTTP 请求。
public struct PushRequest: Equatable, Sendable {
    public let url: URL
    public let method: String
    public let headers: [String: String]
    public let body: Data
}

public enum PushConfigError: Error, Equatable, Sendable {
    case notConfigured
    case missingDeviceKey
    case missingTopic
    case missingWebhookURL
    case invalidURL

    public var message: String {
        switch self {
        case .notConfigured: return L("push.error.notConfigured")
        case .missingDeviceKey: return L("push.error.missingDeviceKey")
        case .missingTopic: return L("push.error.missingTopic")
        case .missingWebhookURL: return L("push.error.missingWebhookURL")
        case .invalidURL: return L("push.error.invalidURL")
        }
    }
}

public enum PushRequestBuilder {
    public static let group = "CC Desk"

    /// 这次要发的全部请求（见 `PushSettings.providers`）；没选服务时是一条 notConfigured。
    public static func requests(_ message: PushMessage, settings: PushSettings,
                                secrets: PushSecrets) -> [Result<PushRequest, PushConfigError>] {
        let providers = settings.providers(secrets)
        guard !providers.isEmpty else { return [.failure(.notConfigured)] }
        return providers.map { request(message, provider: $0, settings: settings, secrets: secrets) }
    }

    public static func request(_ message: PushMessage, settings: PushSettings,
                               secrets: PushSecrets) -> Result<PushRequest, PushConfigError> {
        request(message, provider: settings.provider, settings: settings, secrets: secrets)
    }

    static func request(_ message: PushMessage, provider: PushProvider, settings: PushSettings,
                        secrets: PushSecrets) -> Result<PushRequest, PushConfigError> {
        switch provider {
        case .none:
            return .failure(.notConfigured)
        case .bark:
            guard !secrets.barkDeviceKey.isEmpty else { return .failure(.missingDeviceKey) }
            guard let base = httpURL(settings.barkServer) else { return .failure(.invalidURL) }
            var json: [String: Any] = ["device_key": secrets.barkDeviceKey, "title": message.title, "body": message.body,
                                       "group": group]
            if message.status.isUrgent { json["level"] = "timeSensitive" }
            if let url = message.url { json["url"] = url }
            return jsonRequest(base.appendingPathComponent("push"), json, headers: [:])
        case .ntfy:
            guard !secrets.ntfyTopic.isEmpty else { return .failure(.missingTopic) }
            guard let base = httpURL(settings.ntfyServer) else { return .failure(.invalidURL) }
            // JSON 发布（POST 到服务根地址）：标题放 JSON 里，避免 HTTP 头不能放中文。
            var json: [String: Any] = ["topic": secrets.ntfyTopic, "title": message.title, "message": message.body,
                                       "priority": message.status.isUrgent ? 4 : 3,
                                       "tags": [message.status.isUrgent ? "warning" : "white_check_mark"]]
            if let url = message.url { json["click"] = url }
            var headers: [String: String] = [:]
            if !secrets.ntfyToken.isEmpty { headers["Authorization"] = "Bearer \(secrets.ntfyToken)" }
            // 操作按钮：点了以后手机把指令 POST 到回传主题，这台 Mac 订阅着它（ntfy 一条通知最多 3 个按钮）。
            if !message.actions.isEmpty {
                let reply = base.appendingPathComponent(PushReply.topic(secrets.ntfyTopic)).absoluteString
                json["actions"] = message.actions.prefix(3).map { action -> [String: Any] in
                    var button: [String: Any] = ["action": "http", "label": action.label, "url": reply, "method": "POST",
                                                 "body": action.command, "clear": true]
                    if !headers.isEmpty { button["headers"] = headers }
                    return button
                }
            }
            return jsonRequest(base, json, headers: headers)
        case .webhook:
            guard !secrets.webhookURL.isEmpty else { return .failure(.missingWebhookURL) }
            guard let url = httpURL(secrets.webhookURL) else { return .failure(.invalidURL) }
            var json: [String: Any] = ["title": message.title, "body": message.body, "session": message.session,
                                       "project": message.project, "status": message.status.rawValue]
            if let link = message.url { json["url"] = link }
            return jsonRequest(url, json, headers: [:])
        }
    }

    /// 只接受 http / https 且有主机名的地址；去掉末尾的斜杠。
    static func httpURL(_ text: String) -> URL? {
        var trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        while trimmed.hasSuffix("/") { trimmed.removeLast() }
        guard let url = URL(string: trimmed), let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http", let host = url.host, !host.isEmpty else { return nil }
        return url
    }

    private static func jsonRequest(_ url: URL, _ json: [String: Any],
                                    headers: [String: String]) -> Result<PushRequest, PushConfigError> {
        guard let body = try? JSONSerialization.data(withJSONObject: json, options: [.sortedKeys]) else {
            return .failure(.invalidURL)
        }
        var all = headers
        all["Content-Type"] = "application/json; charset=utf-8"
        return .success(PushRequest(url: url, method: "POST", headers: all, body: body))
    }
}

/// 手机上点推送按钮后的回传（只有 ntfy）：按钮把指令 POST 到「<主题>-reply」，这台 Mac 一直订阅着它。
/// Mac 是主动连出去的，所以手机用什么网络都能点。知道主题名才能推出回传主题，所以它和主题本身一样保密。
public enum PushReply {
    /// 手机上点的是哪个按钮、针对收件箱的哪一条。
    public struct Command: Equatable, Sendable {
        public let auto: Bool
        public let itemID: String

        public init(auto: Bool, itemID: String) {
            self.auto = auto
            self.itemID = itemID
        }

        /// 按钮里带的文字：「auto <id>」/「draft <id>」。
        public var text: String { (auto ? "auto " : "draft ") + itemID }

        public init?(_ text: String) {
            let parts = text.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: " ", maxSplits: 1)
            guard parts.count == 2, parts[0] == "auto" || parts[0] == "draft", !parts[1].isEmpty else { return nil }
            self.init(auto: parts[0] == "auto", itemID: String(parts[1]))
        }
    }

    /// 回传流里的一行。
    public struct Event: Equatable, Sendable {
        public let id: String
        public let command: Command?
    }

    /// 要订阅的地址和请求头。
    public struct Endpoint: Equatable, Sendable {
        public let stream: URL
        public let headers: [String: String]

        /// since：上次收到的消息编号或开始订阅的时间（Unix 秒），断线重连后补上中间漏掉的。
        public func url(since: String?) -> URL {
            guard let since, var parts = URLComponents(url: stream, resolvingAgainstBaseURL: false) else { return stream }
            parts.queryItems = [URLQueryItem(name: "since", value: since)]
            return parts.url ?? stream
        }
    }

    public static func topic(_ main: String) -> String { main + "-reply" }

    /// 选了 ntfy 且填了主题时才订阅。
    public static func endpoint(settings: PushSettings, secrets: PushSecrets) -> Endpoint? {
        guard settings.provider == .ntfy, !secrets.ntfyTopic.isEmpty,
              let base = PushRequestBuilder.httpURL(settings.ntfyServer) else { return nil }
        let stream = base.appendingPathComponent(topic(secrets.ntfyTopic)).appendingPathComponent("json")
        return Endpoint(stream: stream,
                        headers: secrets.ntfyToken.isEmpty ? [:] : ["Authorization": "Bearer \(secrets.ntfyToken)"])
    }

    /// 流里的一行 JSON；不是消息（open / keepalive）或没有编号时返回 nil。
    public static func parse(line: String) -> Event? {
        guard let object = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any],
              object["event"] as? String == "message", let id = object["id"] as? String, !id.isEmpty else { return nil }
        return Event(id: id, command: (object["message"] as? String).flatMap(Command.init))
    }
}
