import Foundation

/// 一条新的群消息该怎么处理（App 每轮按顺序对每条新消息调用，照结果改状态、发系统消息、叫醒人）。
public struct TeamRouting: Equatable, Sendable {
    public enum Pause: Equatable, Sendable {
        /// 两位成员来回叫醒对方（负责人也在其中）。
        case loop(String, String)
        /// 这一小时的叫醒次数用完了。
        case budget
    }

    /// 群主发的话让暂停或已结束的群重新进行（预算从这时重新算）。
    public var reopen = false
    /// 两位顾问来回叫醒对方，停下交给负责人：这两位。
    public var handedToOwner: (String, String)?
    public var wake: [String] = []
    public var pause: Pause?

    public init(reopen: Bool = false, handedToOwner: (String, String)? = nil, wake: [String] = [], pause: Pause? = nil) {
        self.reopen = reopen
        self.handedToOwner = handedToOwner
        self.wake = wake
        self.pause = pause
    }

    public static func == (a: TeamRouting, b: TeamRouting) -> Bool {
        a.reopen == b.reopen && a.handedToOwner?.0 == b.handedToOwner?.0 && a.handedToOwner?.1 == b.handedToOwner?.1
            && a.wake == b.wake && a.pause == b.pause
    }
}

public enum TeamRouter {
    /// - recent：这个群到这条为止最近的消息（至少 roundTripLimit × 2 条；群主没点名的回话要往前找谁在等他，多给一些）。
    /// 群主没点名的话，交给在他上一次发言之后点名找过他的成员（相当于回复他），没有才交给负责人。
    /// - runs：这个群最近一小时的运行；budgetFrom：上次重新进行的时间，之前的运行不算预算。
    public static func decide(_ message: TeamMessage, group: TeamGroup, members: [String], recent: [TeamMessage],
                              runs: [TeamRunRecord], budgetFrom: Date?, now: Date) -> TeamRouting {
        var routing = TeamRouting()
        if message.author == TeamAuthor.you, group.status != .active { routing.reopen = true }
        guard group.status == .active || routing.reopen else { return routing }
        var targets = TeamRules.wakes(for: message, members: members, owner: group.owner)
        if message.author == TeamAuthor.you, message.mentions.isEmpty,
           let asker = waitingForYou(before: message, in: recent, members: members) {
            targets = [asker]
        }
        guard !targets.isEmpty else { return routing }
        if let pair = TeamRules.loop(in: recent, members: members, owner: group.owner) {
            if pair.0 == group.owner || pair.1 == group.owner {
                routing.pause = .loop(pair.0, pair.1)
                return routing
            }
            routing.handedToOwner = pair
            targets = [group.owner]
        }
        let left = TeamRules.budgetLeft(runs: routing.reopen ? [] : counted(runs, from: budgetFrom), now: now)
        routing.wake = Array(targets.prefix(left))
        if targets.count > left { routing.pause = .budget }
        return routing
    }

    /// 群主没点名的回话交给谁：从这条往前找，在群主上一次发言之后点名过群主的成员（最近的那位）；没有是 nil（交给负责人）。
    static func waitingForYou(before message: TeamMessage, in recent: [TeamMessage], members: [String]) -> String? {
        let before = recent.last == message ? recent.dropLast() : recent[...]
        for earlier in before.reversed() {
            if earlier.author == TeamAuthor.you { return nil }
            if earlier.mentions.contains(TeamAuthor.you), earlier.author != TeamAuthor.system, members.contains(earlier.author) {
                return earlier.author
            }
        }
        return nil
    }

    public enum Queued: Equatable, Sendable {
        case wake
        /// 预算用完：暂停这个群。
        case pause
        /// 群已暂停或结束：不叫了。
        case drop
    }

    /// 排队等着的叫醒（那位成员上一轮还在跑时被点名的），轮到时还能不能叫：群得在进行中，预算要有剩。
    public static func queued(group: TeamGroup, runs: [TeamRunRecord], budgetFrom: Date?, now: Date) -> Queued {
        guard group.status == .active else { return .drop }
        return TeamRules.budgetLeft(runs: counted(runs, from: budgetFrom), now: now) > 0 ? .wake : .pause
    }

    private static func counted(_ runs: [TeamRunRecord], from: Date?) -> [TeamRunRecord] {
        guard let from else { return runs }
        return runs.filter { $0.startedAt >= from }
    }
}
