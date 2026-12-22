import AppKit
import SwiftUI
import CCDeskCore

/// `CCDesk --bots-selftest <输出目录>`：不启动界面，用临时的机器人目录和数据库（必须设 `CC_DESK_BOTS_ROOT` 和
/// `CC_DESK_BOTS_DB`，否则拒绝运行，免得碰到真实数据）造一份示例数据，把机器人窗口（浅色 / 深色）和侧栏的机器人条
/// 渲染成 PNG，看排版。不启动任何进程（除了建示例机器人时的 git），不碰 tmux。
enum BotsSelfTest {
    static func runIfRequested() {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: "--bots-selftest") else { return }
        let out = URL(fileURLWithPath: i + 1 < args.count ? args[i + 1] : NSTemporaryDirectory(), isDirectory: true)
        exit(run(out) ? 0 : 1)
    }

    static func run(_ out: URL) -> Bool {
        setvbuf(stdout, nil, _IOLBF, 0)
        let env = ProcessInfo.processInfo.environment
        guard let root = env["CC_DESK_BOTS_ROOT"], !root.isEmpty, let db = env["CC_DESK_BOTS_DB"], !db.isEmpty else {
            print("FAIL 要设 CC_DESK_BOTS_ROOT 和 CC_DESK_BOTS_DB（临时目录），不能用真实数据跑")
            return false
        }
        _ = NSApplication.shared
        try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        seed()

        let model = BotsModel()
        model.alwaysShowDetail = true
        model.selection = "值班助手"
        model.refresh()
        spin(1.0)
        model.selectedItem = model.items.first(where: { $0.status == .needsYou })?.id
        spin(0.6)
        print("bots: \(model.bots.map(\.id)) needsYou: \(model.needsYou.count) items: \(model.items.count) history: \(model.history.count)")
        var ok = model.bots.count == 2 && model.needsYou.count == 2 && !model.items.isEmpty

        for (name, appearance) in [("light", NSAppearance.Name.aqua), ("dark", NSAppearance.Name.darkAqua)] {
            ok = render(BotsView(bots: model).uiScaleRoot(), size: NSSize(width: 1120, height: 700), appearance: appearance,
                        to: out.appendingPathComponent("bots-window-\(name).png")) && ok
        }
        model.selectedItem = nil
        spin(0.4)
        ok = render(BotsView(bots: model).uiScaleRoot(), size: NSSize(width: 1120, height: 700), appearance: .aqua,
                    to: out.appendingPathComponent("bots-window-info.png")) && ok
        ok = render(StripPreview(bots: model).uiScaleRoot(), size: NSSize(width: 280, height: 120), appearance: .aqua,
                    to: out.appendingPathComponent("bots-strip.png")) && ok
        // 单子总表：按状态（浅色 / 深色）和按事情。
        model.selection = BotsModel.boardID
        model.refresh()
        spin(1.0)
        model.selectedItem = model.items.first(where: { $0.status == .needsYou })?.id
        spin(0.6)
        ok = !model.boardItems.isEmpty && ok
        for (name, appearance) in [("light", NSAppearance.Name.aqua), ("dark", NSAppearance.Name.darkAqua)] {
            ok = render(BotsView(bots: model).uiScaleRoot(), size: NSSize(width: 1180, height: 720), appearance: appearance,
                        to: out.appendingPathComponent("bots-board-\(name).png")) && ok
        }
        model.boardByThread = true
        spin(0.3)
        ok = render(BotsView(bots: model).uiScaleRoot(), size: NSSize(width: 1180, height: 720), appearance: .aqua,
                    to: out.appendingPathComponent("bots-board-thread.png")) && ok
        print(ok ? "bots selftest: all passed" : "bots selftest: failed")
        return ok
    }

    private struct StripPreview: View {
        @ObservedObject var bots: BotsModel
        @Environment(\.colorScheme) private var colorScheme
        var body: some View {
            let theme = ThemeStore.shared.theme(for: colorScheme)
            VStack(spacing: 0) {
                Spacer()
                BotsSidebarStrip(bots: bots, theme: theme)
            }
            .background(theme.side)
        }
    }

    private static func seed() {
        let cli = BotCLI()
        _ = cli.bot(["init", "值班助手", "--title", "值班 AI 助手"])
        _ = cli.bot(["init", "Slack 值守"])
        let home = BotPaths.root().appendingPathComponent("值班助手")
        try? """
            # 值班 AI 助手

            ## 负责什么
            - 判断待确认的工单该不该处理
            - 处理完检查各处有没有更新，给出建议
            """.write(to: home.appendingPathComponent("SOUL.md"), atomically: true, encoding: .utf8)
        try? "# 记忆\n\n- 2026-12-16 失联告警：明确了再报，只报一次（网络抖动不报）\n- 2026-12-16 值守不设数量上限\n"
            .write(to: home.appendingPathComponent("MEMORY.md"), atomically: true, encoding: .utf8)
        let toml = home.appendingPathComponent("bot.toml")
        if let t = try? String(contentsOf: toml, encoding: .utf8) {
            try? t.replacingOccurrences(of: "audience = \"local\"", with: "audience = \"external\"").write(to: toml, atomically: true, encoding: .utf8)
        }
        _ = cli.bot(["commit", "值班助手", "--message", "slack:C0X:1797.1 记下两条规则"])

        // 在进程环境（带着临时的 CC_DESK_BOTS_ROOT / CC_DESK_BOTS_DB）上叠加机器人身份，不能换成一份新的环境。
        var hot = BotCLI(env: ProcessInfo.processInfo.environment.merging([
            "CC_DESK_BOT": "值班助手", "CC_DESK_CONVERSATION": "slack:C0X:1797.2",
            "CC_DESK_SOURCE_URL": "https://example.slack.com/archives/C0X/p17972"]) { $1 })
        _ = hot.item(["add", "--title", "月报 结果报告出来后把首页横幅第 1 位换成新数据", "--done-means", "首页横幅换成结果报告",
                      "--status", "waiting", "--reason", "21:30 公布，等结果报告挂上记录"])
        _ = hot.item(["add", "--title", "季度报告更新复查", "--dedupe", "oncall:q3:coverage"])
        _ = hot.item(["add", "--title", "示例项目上线：要不要录两条排期", "--status", "needs_you",
                      "--question", "12-18 上线、12-21 生效，录进日程表吗？"])
        let done = hot.item(["add", "--title", "周会 第二次更新复查", "--json"])
        if let data = done.stdout.data(using: .utf8), let item = try? JSONDecoder().decode(BotItem.self, from: data) {
            _ = hot.item(["comment", String(item.id), "--text", "6 处都更新了，之前的备选不用点了"])
            _ = hot.item(["done", String(item.id)])
        }
        _ = cli.bot(["check-commitment", "值班助手", "--text", "判完了。等今晚 21:30 数据公布后再补上。",
                     "--since", String(Date().timeIntervalSince1970 + 1),
                     "--key", "slack:C0X:1797.3"])
        hot.env["CC_DESK_BOT"] = "Slack 值守"
        _ = hot.item(["add", "--title", "回复小王：搜索接口超时的原因", "--status", "needs_you", "--question", "草稿已写好，可以发吗？"])
        if let id = Int64(cli.bot(["run-start", "值班助手", "--key", "slack:C0X:1797.2"]).stdout.trimmingCharacters(in: .whitespacesAndNewlines)) {
            _ = cli.bot(["run-end", String(id), "--summary", "判 ticket:1024 skip"])
        }
    }

    private static func spin(_ seconds: TimeInterval) {
        let until = Date().addingTimeInterval(seconds)
        while Date() < until { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
    }

    private static func render<V: View>(_ view: V, size: NSSize, appearance: NSAppearance.Name, to url: URL) -> Bool {
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: appearance)
        let host = NSHostingView(rootView: view)
        host.frame = NSRect(origin: .zero, size: size)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        spin(0.3)
        guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { print("FAIL 渲染 \(url.lastPathComponent)"); return false }
        host.cacheDisplay(in: host.bounds, to: rep)
        guard let png = rep.representation(using: .png, properties: [:]), (try? png.write(to: url)) != nil else {
            print("FAIL 写 \(url.lastPathComponent)")
            return false
        }
        print("PASS \(url.path)")
        return true
    }
}
