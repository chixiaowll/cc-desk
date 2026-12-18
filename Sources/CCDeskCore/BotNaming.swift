import Foundation

/// 你 @自己交代事情时点了哪个机器人的名字（「鲁班做一下…」「让狄仁杰查查」）。
/// 只认人名（title「鲁班 · 开发」里「·」前面那段），不认「开发」「查问题」这类常见词，免得误判；
/// 只认本地机器人（对外的机器人不接主人点名的活）。点了几个取最先出现的。
public enum BotNaming {
    public struct Candidate: Equatable, Sendable {
        public var name: String
        public var title: String
        public var audience: BotConfig.Audience
        public init(name: String, title: String, audience: BotConfig.Audience) {
            self.name = name
            self.title = title
            self.audience = audience
        }
        /// 「鲁班 · 开发」→「鲁班」；没有「·」的不算有人名。
        public var personName: String? {
            guard let dot = title.firstIndex(where: { $0 == "·" || $0 == "・" }) else { return nil }
            let p = title[..<dot].trimmingCharacters(in: .whitespaces)
            return p.count >= 2 ? p : nil
        }
    }

    public static func named(in text: String, among bots: [Candidate]) -> String? {
        var best: (pos: String.Index, name: String)?
        for bot in bots where bot.audience == .local {
            guard let person = bot.personName, let r = text.range(of: person) else { continue }
            if best == nil || r.lowerBound < best!.pos { best = (r.lowerBound, bot.name) }
        }
        return best?.name
    }

    public static func named(in text: String, root: URL = BotPaths.root()) -> String? {
        named(in: text, among: BotHome.all(root: root).bots.map {
            Candidate(name: $0.name, title: $0.config.title, audience: $0.config.audience)
        })
    }
}
