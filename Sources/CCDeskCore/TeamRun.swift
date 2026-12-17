import Foundation

/// 叫醒一位成员（设计 §4.1）：`claude -p <提示词> --agent <成员> --session-id/--resume <他在这个群里的会话>`，
/// JSON 输出，需要批准的操作自动拒绝（第三期改成交给 CC Desk），免确认的规则用 `--settings` 传。工作目录是群目录。
/// 提示词按角色分三种：负责人从头做到尾；顾问只做被要求的，不接手；评审员只看、只提问题。
public enum TeamRun {
    public enum Role: Equatable, Sendable {
        /// 负责人：从头做到尾，能拉人、结束。
        case owner
        /// 评审员：只看、只提问题，不改群目录。
        case reviewer
        /// 顾问：回答问题，也可能被分一块活。
        case adviser
    }

    public static func role(of expert: TeamExpert, in group: TeamGroup) -> Role {
        if expert.name == group.owner { return .owner }
        return expert.name == TeamRoster.reviewerName ? .reviewer : .adviser
    }

    /// 免确认的规则：群里说话的几个 `ccdesk group` 子命令、读群目录、读写自己的经验笔记；负责人和顾问还能改群目录，
    /// 负责人还能拉人、结束；再加上定义里自己写的 `allow`。不在里面的操作自动拒绝。
    /// 群目录里的 `.claude/`、`CLAUDE.md`、`CLAUDE.local.md`、`.mcp.json` 不让改：那是下次运行时 Claude 自己会读的配置
    /// （运行时也只加载你自己的设置，见 arguments）。
    public static func permissions(expert: TeamExpert, role: Role) -> (allow: [String], deny: [String]) {
        let notes = "~/Documents/CC Desk/团队/\(expert.name)/**"
        var allow = ["read", "post", "members", "roster"].map { "Bash(ccdesk group \($0):*)" }
            + ["Read(./**)", "Read(\(notes))", "Edit(\(notes))"]
        if role != .reviewer { allow.append("Edit(./**)") }
        if role == .owner { allow += ["Bash(ccdesk group invite:*)", "Bash(ccdesk group done:*)"] }
        for rule in expert.allow {
            var rule = rule.trimmingCharacters(in: .whitespaces)
            if rule.hasPrefix("Write(") { rule = "Edit(" + rule.dropFirst("Write(".count) }
            if !rule.isEmpty, !allow.contains(rule) { allow.append(rule) }
        }
        return (allow, denied)
    }

    /// 群目录里 Claude 自己会读的配置和说明，谁都不能改（含子目录里的）。
    public static let denied = [
        "Edit(./.claude/**)", "Edit(./**/.claude/**)", "Edit(./CLAUDE.md)", "Edit(./**/CLAUDE.md)",
        "Edit(./CLAUDE.local.md)", "Edit(./**/CLAUDE.local.md)", "Edit(./.mcp.json)",
    ]

    /// 权限写成 Claude 的设置 JSON（`permissions.allow` / `deny`）。
    public static func settings(expert: TeamExpert, role: Role) -> String {
        let rules = permissions(expert: expert, role: role)
        let object = ["permissions": ["allow": rules.allow, "deny": rules.deny]]
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
        else { return "{}" }
        return String(decoding: data, as: UTF8.self)
    }

    public static func arguments(expert: TeamExpert, group: TeamGroup, prompt: String,
                                 session: ScheduledTasks.BackgroundSession) -> [String] {
        var args = ["-p", prompt]
        switch session {
        case .new(let id): args += ["--session-id", id]
        case .resume(let id): args += ["--resume", id]
        }
        // 只加载你自己的设置：群目录里就算被写进了 .claude/settings.json（hook、权限），也不生效。
        args += ["--agent", expert.name, "--output-format", "json", "--permission-prompts", "none",
                 "--setting-sources", "user"]
        if let model = expert.model?.trimmingCharacters(in: .whitespaces), !model.isEmpty { args += ["--model", model] }
        args += ["--settings", settings(expert: expert, role: role(of: expert, in: group))]
        return args
    }

    /// 单聊：在终端里接着这位成员在这个群里的会话（没有就新开），带着他的专家身份，工作目录是群目录。
    /// 只加载你自己的设置；权限照你平时的走（交互式，需要批准时问你）。光打开不调用模型，只显示他之前做过的。
    public static func chatCommand(expert: TeamExpert, group: TeamGroup, session: ScheduledTasks.BackgroundSession,
                                   ownerTitle: String, binDirectory: String) -> String {
        let env = ["CC_DESK_GROUP": group.id, "CC_DESK_MEMBER": expert.name, "CC_DESK_SESSION_ID": session.id]
            .sorted { $0.key < $1.key }.map { "\($0.key)=\(ShellQuote.quote($0.value))" }
        var args = ["claude"]
        switch session {
        case .new(let id): args += ["--session-id", id]
        case .resume(let id): args += ["--resume", id]
        }
        let prompt = L("team.chat.prompt", expert.title, group.name, ownerTitle, group.owner,
                       TeamPaths.notes(for: expert.name).path)
        args += ["--agent", ShellQuote.quote(expert.name), "--setting-sources", "user",
                 "--append-system-prompt", ShellQuote.quote(prompt), "-n", ShellQuote.quote(expert.title + " · " + group.name),
                 "--settings", ShellQuote.quote(#"{"tui":"fullscreen"}"#)]
        if let model = expert.model?.trimmingCharacters(in: .whitespaces), !model.isEmpty {
            args += ["--model", ShellQuote.quote(model)]
        }
        return (env + ["PATH=" + ShellQuote.quote(binDirectory) + ":\"$PATH\""] + args).joined(separator: " ")
    }

    /// 环境：PATH 用登录 shell 的（前面加 `ccdesk` 所在目录），带上群 id、自己的名字、会话 id（`ccdesk group` 命令自动用）；
    /// 去掉终端和定时任务的标记。
    public static func environment(group: String, member: String, sessionID: String, base: [String: String],
                                   binDirectory: String, searchPath: String?) -> [String: String] {
        var env = base
        for key in ["CC_DESK_TERMINAL_ID", "CC_DESK_TASK", "CC_DESK_TASK_ID"] { env[key] = nil }
        env["PATH"] = binDirectory + ":" + (searchPath ?? base["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin")
        env["CC_DESK_GROUP"] = group
        env["CC_DESK_MEMBER"] = member
        env["CC_DESK_SESSION_ID"] = sessionID
        return env
    }

    /// 被叫醒时的提示词：谁 @了他、说了什么、从哪条开始读、经验笔记在哪，以及按角色（负责人 / 顾问、反问者）该怎么做。
    public static func prompt(group: TeamGroup, expert: TeamExpert, ownerTitle: String, trigger: TeamMessage,
                              authorTitle: String, lastRead: Int64) -> String {
        let notes = TeamPaths.notes(for: expert.name).path
        let quoted = trigger.text.components(separatedBy: "\n").map { "> " + $0 }.joined(separator: "\n")
        switch role(of: expert, in: group) {
        case .owner:
            return L("team.prompt.owner", expert.title, group.name, authorTitle, quoted, lastRead, notes)
        case .reviewer:
            return L("team.prompt.reviewer", expert.title, group.name, ownerTitle, group.owner, authorTitle, quoted,
                     lastRead, notes)
        case .adviser:
            return L("team.prompt.member", expert.title, group.name, ownerTitle, group.owner, authorTitle, quoted,
                     lastRead, notes)
        }
    }
}
