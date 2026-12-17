import Foundation

/// 名册里的一位成员（设计 §6.1）：来自 Claude Code 的 agent 定义（`~/.claude/agents/<名字>.md`）头部写了 `team: true` 的。
/// 头部除了 Claude Code 自己的字段（name、description、model、tools），CC Desk 还认 `title`（显示的名字）和
/// `allow`（免确认的规则）。
public struct TeamExpert: Equatable, Sendable {
    /// agent 名：`claude --agent` 用，群里 @ 也认它。
    public var name: String
    /// 显示的名字（群里 @ 也认它）。
    public var title: String
    public var description: String
    public var model: String?
    public var allow: [String]

    public init(name: String, title: String, description: String = "", model: String? = nil, allow: [String] = []) {
        self.name = name
        self.title = title
        self.description = description
        self.model = model
        self.allow = allow
    }
}

public enum TeamRoster {
    public static let agentsDirectory = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".claude/agents",
                                                                                                    isDirectory: true)
    /// 组长（通用负责人）的 agent 名（CC Desk 自带定义，见 TeamTemplates.leadAgent）。
    public static let leadName = "team-lead"
    /// 评审员（通用反问者）的 agent 名（CC Desk 自带定义，见 TeamTemplates.reviewerAgent）。
    public static let reviewerName = "team-reviewer"

    /// 名册：组长在前，其余按显示名字。
    public static func load(from directory: URL = agentsDirectory) -> [TeamExpert] {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension == "md" }
            .compactMap { url in
                (try? String(contentsOf: url, encoding: .utf8))
                    .flatMap { parse($0, fallbackName: url.deletingPathExtension().lastPathComponent) }
            }
            .sorted { ($0.name == leadName ? 0 : 1, $0.title) < ($1.name == leadName ? 0 : 1, $1.title) }
    }

    /// 一个定义文件 → 名册里的成员；没写 `team: true` 的、名字是 you / system 的不算。
    public static func parse(_ text: String, fallbackName: String) -> TeamExpert? {
        let fields = frontmatter(text)
        guard case .text(let team)? = fields["team"], team.lowercased() == "true" else { return nil }
        let name = fields["name"]?.text ?? fallbackName
        // 群主和系统在群里用的名字，专家不能用。
        guard name != TeamAuthor.you, name != TeamAuthor.system else { return nil }
        return TeamExpert(name: name, title: fields["title"]?.text ?? name, description: fields["description"]?.text ?? "",
                          model: fields["model"]?.text, allow: fields["allow"]?.list ?? [])
    }

    enum Field: Equatable {
        case text(String)
        case list([String])

        var text: String? {
            if case .text(let value) = self { return value }
            return nil
        }

        var list: [String]? {
            if case .list(let value) = self { return value }
            return nil
        }
    }

    /// 读文件开头 `---` 之间的头部：`键: 值`，以及 `键:` 下面一行行的 `- 项`。
    static func frontmatter(_ text: String) -> [String: Field] {
        let lines = text.components(separatedBy: .newlines)
        guard lines.first?.trimmingCharacters(in: .whitespaces) == "---" else { return [:] }
        var fields: [String: Field] = [:]
        var listKey: String?
        for line in lines.dropFirst() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed == "---" { break }
            if trimmed.hasPrefix("- "), let key = listKey {
                fields[key] = .list((fields[key]?.list ?? []) + [unquote(String(trimmed.dropFirst(2)))])
                continue
            }
            guard let colon = trimmed.firstIndex(of: ":") else { continue }
            let key = String(trimmed[..<colon]).trimmingCharacters(in: .whitespaces)
            let value = String(trimmed[trimmed.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            if value.isEmpty {
                listKey = key
                fields[key] = .list([])
            } else {
                listKey = nil
                fields[key] = .text(unquote(value))
            }
        }
        return fields
    }

    private static func unquote(_ value: String) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespaces)
        for quote in ["\"", "'"] where trimmed.count >= 2 && trimmed.hasPrefix(quote) && trimmed.hasSuffix(quote) {
            return String(trimmed.dropFirst().dropLast())
        }
        return trimmed
    }
}
