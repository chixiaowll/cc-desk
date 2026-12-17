import Foundation

/// 群里的几个动作：建群、发言、拉人（数据库和群目录一起改）。App 的窗口和 `ccdesk group` 命令都用它。
public enum TeamService {
    /// 没指定负责人时由组长负责。
    public static let defaultOwner = TeamExpert(name: TeamRoster.leadName, title: "组长")

    /// 专家们看到的「你」。
    public static let youTitle = "群主"

    public static func newID() -> String { String(UUID().uuidString.prefix(8)).lowercased() }

    /// 建群：按模板建群目录、记进数据库、拉负责人和你进群，再由作者（默认是你）发第一条：@负责人 + 需求。
    @discardableResult
    public static func createGroup(db: TeamDatabase, name: String, template: TeamTemplate, requirement: String,
                                   owner: TeamExpert = defaultOwner, author: String = TeamAuthor.you,
                                   root: URL = TeamPaths.groupsRoot, now: Date = Date(), id: String = newID()) throws -> TeamGroup {
        let dir = try TeamTemplates.createGroupDirectory(name: name, template: template, requirement: requirement,
                                                         date: now, root: root)
        let group = TeamGroup(id: id, name: name, template: template.name, directory: dir.path, owner: owner.name,
                              createdAt: now)
        try db.createGroup(group)
        try db.addMember(owner.name, to: id, at: now)
        try db.addMember(TeamAuthor.you, to: id, at: now)
        try db.post(TeamMessage(groupID: id, author: author, text: "@\(owner.title) \(requirement)", mentions: [owner.name],
                                at: now))
        return group
    }

    public enum Failure: Error, Equatable, CustomStringConvertible {
        /// `--mention` 写的人不在这个群里。
        case notAMember(String)

        public var description: String {
            switch self {
            case .notAMember(let label): return "\(label) is not in this group (see `ccdesk group members`)"
            }
        }
    }

    /// 发一条群消息。`mentions` 是明确点名要叫醒的人（`--mention`，认 agent 名或显示名，不在群里的报错）。
    /// 正文里写的 @ 只有群主发的才算：专家正文里随口提到谁不会叫醒人，免得互相 @ 停不下来；
    /// 群主 @ 了名册里还不在群里的专家，顺手把他拉进群。
    @discardableResult
    public static func post(db: TeamDatabase, group: String, author: String, text: String, mentions requested: [String] = [],
                            files: [String] = [], roster: [TeamExpert], now: Date = Date()) throws -> TeamMessage {
        let members = db.members(of: group).map(\.name)
        var reachable = members.map { (name: $0, title: title(of: $0, roster: roster)) }
        if author == TeamAuthor.you {
            reachable += roster.filter { !members.contains($0.name) }.map { (name: $0.name, title: $0.title) }
        }
        var mentions: [String] = []
        for label in requested {
            guard let match = reachable.first(where: { $0.name == label || $0.title == label }) else {
                throw Failure.notAMember(label)
            }
            if !mentions.contains(match.name) { mentions.append(match.name) }
        }
        if author == TeamAuthor.you {
            let candidates = reachable.filter { $0.name != TeamAuthor.you }
            for name in TeamRules.mentions(in: text, candidates: candidates) where !mentions.contains(name) {
                mentions.append(name)
            }
            for name in mentions where !members.contains(name) { try db.addMember(name, to: group, at: now) }
        }
        return try db.post(TeamMessage(groupID: group, author: author, text: text, mentions: mentions, files: files, at: now))
    }

    /// 发完一条后，把发的人「读到哪」挪到这一条；在它之前还有别人的消息没读的就不挪，免得下次 `read` 漏掉。
    public static func markReadAfterPosting(db: TeamDatabase, message: TeamMessage) throws {
        let lastRead = db.members(of: message.groupID).first { $0.name == message.author }?.lastRead ?? 0
        let unread = db.messages(in: message.groupID, after: lastRead).contains { $0.id < message.id && $0.author != message.author }
        if !unread { try db.markRead(message.id, member: message.author, group: message.groupID) }
    }

    @discardableResult
    public static func invite(db: TeamDatabase, group: String, expert: TeamExpert, by author: String, task: String,
                              now: Date = Date()) throws -> TeamMessage {
        try db.addMember(expert.name, to: group, at: now)
        return try db.post(TeamMessage(groupID: group, author: author, text: "@\(expert.title) \(task)",
                                       mentions: [expert.name], at: now))
    }

    /// 成员显示的名字：你、系统、名册里的标题；都不是就用 agent 名。
    public static func title(of author: String, roster: [TeamExpert]) -> String {
        switch author {
        case TeamAuthor.you: return youTitle
        case TeamAuthor.system: return "系统"
        default: return roster.first { $0.name == author }?.title ?? author
        }
    }
}
