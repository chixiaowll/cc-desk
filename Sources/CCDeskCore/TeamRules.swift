import Foundation

/// 群里的规则（设计 §4.1、§4.4）：@ 了谁、叫醒谁、预算、来回扯皮。一条消息最后怎么处理见 TeamRouter。
public enum TeamRules {
    /// 每个群一小时内最多叫醒几次，超了群暂停。
    public static let wakesPerHour = 20
    /// 两位成员互相 @ 来回这么多次（不算群主插话）就停下。
    public static let roundTripLimit = 4

    /// 文字里 @ 了谁：`@` 或 `＠` 后面接成员的显示名或 agent 名（同时匹配多个时取最长的），按出现顺序，不重复。
    /// 以英文字母、数字、`_`、`-` 结尾的名字后面不能紧跟这些字符（`@database` 不算 @ 了 `data`）。
    public static func mentions(in text: String, candidates: [(name: String, title: String)]) -> [String] {
        var found: [String] = []
        var index = text.startIndex
        while let at = text[index...].firstIndex(where: { $0 == "@" || $0 == "＠" }) {
            let rest = text[text.index(after: at)...]
            let match = candidates
                .flatMap { [(name: $0.name, label: $0.title), (name: $0.name, label: $0.name)] }
                .filter { !$0.label.isEmpty && rest.hasPrefix($0.label) && endsAtBoundary(rest, label: $0.label) }
                .max { $0.label.count < $1.label.count }
            if let match, !found.contains(match.name) { found.append(match.name) }
            index = text.index(after: at)
        }
        return found
    }

    private static func isWordCharacter(_ c: Character) -> Bool {
        c.isASCII && (c.isLetter || c.isNumber || c == "_" || c == "-")
    }

    private static func endsAtBoundary(_ rest: Substring, label: String) -> Bool {
        guard let last = label.last, isWordCharacter(last) else { return true }
        let after = rest.dropFirst(label.count)
        guard let next = after.first else { return true }
        return !isWordCharacter(next)
    }

    /// 一条新消息要叫醒的成员：被 @ 的群成员（不含作者自己、不含群主）；群主发的没 @ 任何成员时交给负责人；
    /// 其他成员发的没 @ 任何人时交回负责人（顾问答完忘了 @ 也不会断）；系统消息不叫人。
    public static func wakes(for message: TeamMessage, members: [String], owner: String) -> [String] {
        guard message.author != TeamAuthor.system else { return [] }
        var targets: [String] = []
        for name in message.mentions where members.contains(name) && name != message.author && name != TeamAuthor.you {
            if !targets.contains(name) { targets.append(name) }
        }
        let mentionedAnyone = !message.mentions.isEmpty
        if targets.isEmpty, !mentionedAnyone, message.author != owner, members.contains(owner) { return [owner] }
        return targets
    }

    /// 最近的消息里，是不是两位成员在来回叫醒对方：从最后一条往前数，作者在这两人之间交替，每条实际叫醒的（见 wakes，
    /// 含没点名时交回负责人）都只是另一位。来回到了 limit 次就返回这两位。群主或第三个人插话就重新算。
    public static func loop(in recent: [TeamMessage], members: [String], owner: String,
                            limit: Int = roundTripLimit) -> (String, String)? {
        guard let last = recent.last else { return nil }
        let first = wakes(for: last, members: members, owner: owner)
        guard last.author != TeamAuthor.you, first.count == 1, let other = first.first else { return nil }
        let pair = [last.author, other]
        var count = 0
        var expected = last.author
        for message in recent.reversed() {
            let targets = wakes(for: message, members: members, owner: owner)
            guard message.author == expected, targets.count == 1, let to = targets.first, pair.contains(to) else { break }
            count += 1
            expected = to
        }
        return count >= limit * 2 ? (last.author, other) : nil
    }

    /// 这一小时还能叫醒几次。
    public static func budgetLeft(runs: [TeamRunRecord], now: Date, limit: Int = wakesPerHour) -> Int {
        max(0, limit - runs.filter { now.timeIntervalSince($0.startedAt) < 3600 && $0.startedAt <= now }.count)
    }

    /// 最近一小时的运行次数到了上限。
    public static func overBudget(runs: [TeamRunRecord], now: Date, limit: Int = wakesPerHour) -> Bool {
        budgetLeft(runs: runs, now: now, limit: limit) == 0
    }
}
