import Foundation

/// 群消息的作者里两个特殊的：你、系统（CC Desk 自己发的说明）。其余是成员的 agent 名。
public enum TeamAuthor {
    public static let you = "you"
    public static let system = "system"
}

/// 项目群（设计 §2）：一位负责人从头做到尾，其他专家当顾问、反问者。
public struct TeamGroup: Codable, Equatable, Identifiable, Sendable {
    public enum Status: String, Codable, Sendable {
        case active, paused, done
    }

    public var id: String
    public var name: String
    /// 建群时用的模板名。
    public var template: String
    /// 群目录（绝对路径）。
    public var directory: String
    /// 负责人（agent 名）：你没 @ 任何人的话交给他。
    public var owner: String
    public var status: Status
    public var createdAt: Date
    public var updatedAt: Date
    /// 结束时负责人写的一句话结论。
    public var summary: String?

    public init(id: String, name: String, template: String, directory: String, owner: String, status: Status = .active,
                createdAt: Date = Date(), updatedAt: Date? = nil, summary: String? = nil) {
        self.id = id
        self.name = name
        self.template = template
        self.directory = directory
        self.owner = owner
        self.status = status
        self.createdAt = createdAt
        self.updatedAt = updatedAt ?? createdAt
        self.summary = summary
    }
}

/// 群成员：你和各位成员（agent 名）。
public struct TeamMember: Codable, Equatable, Sendable {
    public var groupID: String
    public var name: String
    /// 这位成员在这个群里的 Claude 会话（还没跑过是 nil）。
    public var sessionID: String?
    /// 他读到的最后一条群消息 id（`ccdesk group read` 时更新）。
    public var lastRead: Int64
    public var joinedAt: Date
}

public struct TeamMessage: Codable, Equatable, Identifiable, Sendable {
    public var id: Int64
    public var groupID: String
    public var author: String
    public var text: String
    /// @ 到的成员（agent 名，或 "you"）。
    public var mentions: [String]
    /// 附带的文件（相对群目录的路径）。
    public var files: [String]
    public var at: Date

    public init(id: Int64 = 0, groupID: String, author: String, text: String, mentions: [String] = [],
                files: [String] = [], at: Date = Date()) {
        self.id = id
        self.groupID = groupID
        self.author = author
        self.text = text
        self.mentions = mentions
        self.files = files
        self.at = at
    }
}

/// 一次叫醒（运行）的记录。
public struct TeamRunRecord: Codable, Equatable, Sendable {
    public enum Status: String, Codable, Sendable {
        case running, done, failed
    }

    public var id: Int64
    public var groupID: String
    public var member: String
    public var startedAt: Date
    public var endedAt: Date?
    public var status: Status
    public var detail: String?
    /// 跑这一次的 claude 进程（App 退出或崩溃后用来结束它）。
    public var pid: Int32? = nil
}
