import Foundation

/// 谁在用 `ccdesk group`、能做什么（设计 §4.5）。被叫醒的专家环境里带着 `CC_DESK_MEMBER` 和 `CC_DESK_GROUP`：
/// 它只能以自己的名义、在自己这个群里说话，不能建群，`--text-file` 只能读标准输入或群目录里的文件；
/// 没有 `CC_DESK_MEMBER` 的就是群主，不受限。
public enum TeamAccess {
    public struct Caller: Equatable, Sendable {
        public var member: String
        /// 是不是群里被叫醒的专家。
        public var isExpert: Bool
        /// 专家所在的群（群主可以没有）。
        public var group: String?
    }

    public enum Denial: Error, Equatable, CustomStringConvertible {
        case otherGroup
        case noGroup
        case cannotCreate
        case notAMember
        case notTheOwner
        case fileOutsideGroup

        public var description: String {
            switch self {
            case .otherGroup: return "experts can only use their own group"
            case .noGroup: return "no such group (pass --group, or run it inside a group)"
            case .cannotCreate: return "experts cannot create groups"
            case .notAMember: return "you are not a member of this group"
            case .notTheOwner: return "only the owner can do this"
            case .fileOutsideGroup: return "experts can only post files from the group folder (or use --text-file -)"
            }
        }
    }

    public static func caller(environment: [String: String]) -> Caller {
        let group = environment["CC_DESK_GROUP"].flatMap { $0.isEmpty ? nil : $0 }
        if let member = environment["CC_DESK_MEMBER"], !member.isEmpty {
            return Caller(member: member, isExpert: true, group: group)
        }
        return Caller(member: TeamAuthor.you, isExpert: false, group: group)
    }

    /// `--text-file <路径>`：专家只能用 `-`（标准输入）或群目录里的文件（相对路径按当前目录算，跟着符号链接）。
    public static func checkTextFile(_ path: String, caller: Caller, groupDirectory: String, currentDirectory: String) throws {
        guard caller.isExpert, path != "-" else { return }
        let expanded = (path as NSString).expandingTildeInPath
        let base = URL(fileURLWithPath: currentDirectory, isDirectory: true)
        let file = resolved(URL(fileURLWithPath: expanded, relativeTo: base))
        let root = resolved(URL(fileURLWithPath: groupDirectory, isDirectory: true))
        guard file.hasPrefix(root + "/") else { throw Denial.fileOutsideGroup }
    }

    /// 解析符号链接：文件还不存在时，解析到最深的已存在目录，再接上后面的部分。
    private static func resolved(_ url: URL) -> String {
        var existing = url.standardizedFileURL
        var rest: [String] = []
        while !FileManager.default.fileExists(atPath: existing.path), existing.path != "/" {
            rest.insert(existing.lastPathComponent, at: 0)
            existing = existing.deletingLastPathComponent()
        }
        var result = existing.resolvingSymlinksInPath()
        for component in rest { result.appendPathComponent(component) }
        return result.standardizedFileURL.path
    }

    /// 这条命令用哪个群：专家只能用自己的群。
    public static func group(for caller: Caller, requested: String?) throws -> String {
        if caller.isExpert {
            guard let own = caller.group else { throw Denial.noGroup }
            if let requested, requested != own { throw Denial.otherGroup }
            return own
        }
        guard let id = requested ?? caller.group else { throw Denial.noGroup }
        return id
    }

    public static func checkCreate(_ caller: Caller) throws {
        if caller.isExpert { throw Denial.cannotCreate }
    }

    /// 在群里读、发：专家得是这个群的成员。
    public static func checkMember(_ caller: Caller, members: [String]) throws {
        if caller.isExpert, !members.contains(caller.member) { throw Denial.notAMember }
    }

    /// 拉人、结束：负责人或群主。
    public static func checkLead(_ caller: Caller, group: TeamGroup) throws {
        guard caller.member == group.owner || (!caller.isExpert && caller.member == TeamAuthor.you) else {
            throw Denial.notTheOwner
        }
    }
}
