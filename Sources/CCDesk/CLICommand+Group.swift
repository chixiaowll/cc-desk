import Foundation
import CCDeskCore

/// `ccdesk group …`（专家团队，设计 docs/specs/2026-11-05-agent-team-design.md §4.6）。团队成员在后台运行时，环境变量里
/// 带着群 id（`CC_DESK_GROUP`）和自己的名字（`CC_DESK_MEMBER`）；你在终端里用时是「你」，用 `--group` 指定群。
extension CLICommand {
    static func group(_ args: [String]) -> Int32 {
        guard let command = args.first, let options = Options(Array(args.dropFirst())) else { return fail() }
        let caller = TeamAccess.caller(environment: ProcessInfo.processInfo.environment)
        let me = caller.member
        let db: TeamDatabase
        do {
            db = try TeamStore.open()
        } catch {
            return refuse("cannot open the team database: \(error)")
        }
        let roster = TeamRoster.load()
        switch command {
        case "create":
            do { try TeamAccess.checkCreate(caller) } catch { return refuse("\(error)") }
            return groupCreate(db, options, author: me, roster: roster)
        case "roster":
            for expert in roster { print("\(expert.name)\t\(expert.title)\t\(expert.description)") }
            return 0
        default: break
        }
        let group: TeamGroup
        do {
            let id = try TeamAccess.group(for: caller, requested: options.values["--group"])
            guard let found = db.group(id) else { return refuse("no such group \(id)") }
            group = found
            try TeamAccess.checkMember(caller, members: db.members(of: group.id).map(\.name))
            if command == "invite" || command == "done" { try TeamAccess.checkLead(caller, group: group) }
            if let path = options.values["--text-file"] {
                try TeamAccess.checkTextFile(path, caller: caller, groupDirectory: group.directory,
                                             currentDirectory: FileManager.default.currentDirectoryPath)
            }
        } catch {
            return refuse("\(error)")
        }
        switch command {
        case "read":
            let since = options.values["--since"].flatMap(Int64.init)
                ?? db.members(of: group.id).first { $0.name == me }?.lastRead ?? 0
            let messages = db.messages(in: group.id, after: since)
            for m in messages {
                var line = "#\(m.id) \(TeamService.title(of: m.author, roster: roster)) "
                    + m.at.formatted(date: .omitted, time: .shortened) + "：" + m.text
                if !m.files.isEmpty { line += "\n  文件：" + m.files.joined(separator: "、") }
                print(line)
            }
            if messages.isEmpty { print("（没有新消息）") }
            if let last = messages.last { try? db.markRead(last.id, member: me, group: group.id) }
            return 0
        case "post":
            guard let text = (options.text("text") ?? nil) ?? nonEmpty(options.positional.joined(separator: " ")) else {
                return fail("missing text")
            }
            do {
                let message = try TeamService.post(db: db, group: group.id, author: me, text: text,
                                                   mentions: list(options.values["--mention"]),
                                                   files: list(options.values["--file"]), roster: roster)
                try? TeamService.markReadAfterPosting(db: db, message: message)
                print("#\(message.id)")
            } catch {
                return refuse("cannot post: \(error)")
            }
            return 0
        case "members":
            for member in db.members(of: group.id) {
                let role = member.name == group.owner ? "\t负责人" : ""
                print("\(member.name)\t\(TeamService.title(of: member.name, roster: roster))\(role)")
            }
            return 0
        case "invite":
            guard let name = options.positional.first,
                  let expert = roster.first(where: { $0.name == name || $0.title == name }) else {
                return fail("no such expert (see `ccdesk group roster`)")
            }
            do {
                let message = try TeamService.invite(db: db, group: group.id, expert: expert, by: me,
                                                     task: options.values["--task"] ?? "")
                print("#\(message.id)")
            } catch {
                return refuse("cannot invite: \(error)")
            }
            return 0
        case "done":
            let summary = options.values["--summary"] ?? ""
            do {
                try db.setStatus(group.id, .done, summary: summary.isEmpty ? nil : summary)
                try? TeamTemplates.markDone(directory: URL(fileURLWithPath: group.directory, isDirectory: true))
                try db.post(TeamMessage(groupID: group.id, author: TeamAuthor.system, text: "结束：" + summary))
            } catch {
                return refuse("cannot close: \(error)")
            }
            return 0
        default:
            return fail("unknown group command \(command)")
        }
    }

    private static func groupCreate(_ db: TeamDatabase, _ options: Options, author: String, roster: [TeamExpert]) -> Int32 {
        let name = options.positional.joined(separator: " ")
        guard !name.isEmpty else { return fail("missing group name") }
        try? TeamTemplates.install()
        let templateName = options.values["--template"] ?? "临时问答"
        guard let template = TeamTemplates.load().first(where: { $0.name == templateName }) else {
            return fail("no such template \(templateName)")
        }
        var owner = roster.first { $0.name == TeamRoster.leadName } ?? TeamService.defaultOwner
        if let wanted = options.values["--owner"] {
            guard let expert = roster.first(where: { $0.name == wanted || $0.title == wanted }) else {
                return fail("no such expert \(wanted) (see `ccdesk group roster`)")
            }
            owner = expert
        }
        let requirement = (options.text("text") ?? nil) ?? ""
        do {
            let group = try TeamService.createGroup(db: db, name: name, template: template, requirement: requirement,
                                                    owner: owner, author: author)
            print("\(group.id)\t\(group.directory)")
        } catch {
            return refuse("cannot create the group: \(error)")
        }
        return 0
    }

    /// 用法没错、但不让做或做不成：只说原因，不附用法。
    private static func refuse(_ message: String) -> Int32 {
        FileHandle.standardError.write(Data("ccdesk: \(message)\n".utf8))
        return 1
    }

    private static func list(_ value: String?) -> [String] {
        (value ?? "").split(whereSeparator: { ",，、".contains($0) }).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    private static func nonEmpty(_ text: String) -> String? { text.isEmpty ? nil : text }
}
