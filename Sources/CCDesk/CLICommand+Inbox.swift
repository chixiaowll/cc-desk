import Foundation
import CCDeskCore

/// `ccdesk inbox …` / `ccdesk notify …`（设计 §39）。
extension CLICommand {
    /// 简单的参数解析：`--name value`、`--flag`、其余是位置参数。
    struct Options {
        var values: [String: String] = [:]
        var flags: Set<String> = []
        var positional: [String] = []

        static let flagNames: Set<String> = ["--json"]

        init?(_ args: [String]) {
            var i = 0
            while i < args.count {
                let arg = args[i]
                if Self.flagNames.contains(arg) {
                    flags.insert(arg)
                } else if arg.hasPrefix("--") {
                    guard i + 1 < args.count else { return nil }
                    values[arg] = args[i + 1]
                    i += 1
                } else {
                    positional.append(arg)
                }
                i += 1
            }
        }

        /// `--body` 的文字，或 `--body-file` 读到的（`-` 是标准输入）；都没有时 nil。
        func text(_ name: String) -> String?? {
            if let value = values["--\(name)"] { return .some(value) }
            guard let path = values["--\(name)-file"] else { return .none }
            if path == "-" { return .some(String(decoding: FileHandle.standardInput.readDataToEndOfFile(), as: UTF8.self)) }
            guard let data = FileManager.default.contents(atPath: (path as NSString).expandingTildeInPath) else {
                return .some(nil)
            }
            return .some(String(decoding: data, as: UTF8.self))
        }
    }

    static func inbox(_ args: [String]) -> Int32 {
        guard let command = args.first, let options = Options(Array(args.dropFirst())) else { return fail() }
        let db: InboxDatabase
        do {
            db = try InboxStore.open()
        } catch {
            return fail("cannot open the inbox: \(error)")
        }
        switch command {
        case "add": return inboxWrite(db, options, id: options.values["--id"], isAdd: true)
        case "update": return inboxWrite(db, options, id: options.positional.first ?? options.values["--id"], isAdd: false)
        case "get":
            guard let id = options.positional.first, let item = db.item(id) else { return fail("no such item") }
            print(options.flags.contains("--json") ? json(item) : describe(item))
            return 0
        case "list", "search":
            var status: InboxItem.Status?
            if let raw = options.values["--status"] {
                guard let s = InboxItem.Status(rawValue: raw) else { return fail("unknown status \(raw)") }
                status = s
            }
            var since: Date?
            if let raw = options.values["--since"] {
                guard let day = parse(raw) else { return fail("bad date \(raw)") }
                since = day
            }
            var items: [InboxItem]
            if command == "search" {
                guard !options.positional.isEmpty else { return fail("missing search words") }
                let source = options.values["--source"]
                let platform = Inbox.normalizedPlatform(options.values["--platform"])
                items = db.search(options.positional.joined(separator: " "), limit: 500).filter { item in
                    (status.map { item.status == $0 } ?? true) && (since.map { item.updatedAt >= $0 } ?? true)
                        && (source.map { item.source == $0 } ?? true) && (platform.map { item.platform == $0 } ?? true)
                }
            } else {
                items = db.list(status: status, source: options.values["--source"], platform: options.values["--platform"],
                                since: since)
            }
            if let limit = options.values["--limit"].flatMap(Int.init) { items = Array(items.prefix(limit)) }
            if options.flags.contains("--json") {
                print(json(items))
            } else {
                for item in items { print("\(item.status.rawValue)\t\(item.id)\t\(item.title)") }
            }
            return 0
        default:
            return fail("unknown inbox command \(command)")
        }
    }

    private static func inboxWrite(_ db: InboxDatabase, _ options: Options, id: String?, isAdd: Bool) -> Int32 {
        guard let id, !id.isEmpty else { return fail("missing id") }
        let existing = db.item(id)
        guard isAdd || existing != nil else { return fail("no such item \(id)") }
        var status = existing?.status ?? .needsYou
        if let raw = options.values["--status"] {
            guard let s = InboxItem.Status(rawValue: raw) else { return fail("unknown status \(raw)") }
            status = s
        }
        let title = options.values["--title"] ?? existing?.title ?? ""
        guard !title.isEmpty else { return fail("missing --title") }
        let body = options.text("body")
        let reply = options.text("reply")
        if case .some(nil) = body { return fail("cannot read --body-file") }
        if case .some(nil) = reply { return fail("cannot read --reply-file") }
        let note = options.text("note")
        if case .some(nil) = note { return fail("cannot read --note-file") }
        let env = ProcessInfo.processInfo.environment
        let now = Date()
        if let label = options.values["--label"], !["replied", "canreply", "noreply", "needsyou"].contains(label) {
            return fail("--label 只能是 replied / canreply / noreply / needsyou")
        }
        var new = InboxItem(id: id,
                            source: options.values["--source"] ?? (existing == nil ? env["CC_DESK_TASK"] ?? "agent" : ""),
                            status: status, title: title, body: (body ?? nil) ?? "", reply: reply ?? nil,
                            link: options.values["--link"], terminalID: env["CC_DESK_TERMINAL_ID"],
                            taskID: env["CC_DESK_TASK_ID"], sessionID: env["CC_DESK_SESSION_ID"],
                            platform: options.values["--platform"], conversation: options.values["--conversation"],
                            sender: options.values["--sender"], createdAt: now)
        new.aiLabel = options.values["--label"]
        do {
            // 给你看的说明（查到的依据、拿不准的地方）：记成 agent 的一句话，显示在右边 AI 助手栏，不改原消息。
            // 先记说明再存条目：App 看到条目变化时说明已经在了。
            if let text = (note ?? nil)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
                _ = try db.addMessage(InboxMessage(itemID: id, role: .agent, text: text, at: now))
            }
            let item = try db.save(new)
            print(options.flags.contains("--json") ? json(item) : item.id)
        } catch {
            return fail("cannot write the inbox: \(error)")
        }
        return 0
    }

    static func notify(_ args: [String]) -> Int32 {
        guard let options = Options(args), let title = options.positional.first else { return fail("missing title") }
        let notice = Inbox.Notice(title: title, body: options.positional.dropFirst().joined(separator: " "),
                                  link: options.values["--link"],
                                  terminalID: ProcessInfo.processInfo.environment["CC_DESK_TERMINAL_ID"])
        do {
            try InboxStore.open().addNotice(notice)
        } catch {
            return fail("cannot write the inbox: \(error)")
        }
        return 0
    }

    private static func describe(_ item: InboxItem) -> String {
        var lines = ["\(item.status.rawValue)  \(item.title)", "id: \(item.id)", "source: \(item.source)"]
        if let platform = item.platform { lines.append("platform: \(platform)") }
        if let conversation = item.conversation { lines.append("conversation: \(conversation)") }
        if let sender = item.sender { lines.append("sender: \(sender)") }
        if let link = item.link { lines.append("link: \(link)") }
        if !item.body.isEmpty { lines.append("\n" + item.body) }
        if let reply = item.reply { lines.append("\nreply:\n" + reply) }
        return lines.joined(separator: "\n")
    }

    private static func json<T: Encodable>(_ value: T) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return (try? encoder.encode(value)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
    }
}
