import XCTest
@testable import CCDeskCore

final class BotNamingTests: XCTestCase {
    let bots = [
        BotNaming.Candidate(name: "开发", title: "鲁班 · 开发", audience: .local),
        BotNaming.Candidate(name: "查问题", title: "狄仁杰 · 查问题", audience: .local),
        BotNaming.Candidate(name: "助理", title: "萧何 · 助理", audience: .external),
        BotNaming.Candidate(name: "无名", title: "无名", audience: .local),
    ]

    func testPicksNamedLocalBot() {
        XCTAssertEqual(BotNaming.named(in: "鲁班做一下这个页面", among: bots), "开发")
        XCTAssertEqual(BotNaming.named(in: "让狄仁杰查查，查完鲁班改", among: bots), "查问题")
    }

    func testIgnoresRoleWordsAndExternalBots() {
        XCTAssertNil(BotNaming.named(in: "帮我在后台开发一个页面", among: bots))
        XCTAssertNil(BotNaming.named(in: "查问题的时候注意", among: bots))
        XCTAssertNil(BotNaming.named(in: "萧何帮我回一下", among: bots))
        XCTAssertNil(BotNaming.named(in: "无名", among: bots))
    }
}
