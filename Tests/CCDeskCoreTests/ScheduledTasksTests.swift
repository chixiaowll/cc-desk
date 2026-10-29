import XCTest
@testable import CCDeskCore

final class ScheduledTasksTests: XCTestCase {
    private var calendar: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "Asia/Shanghai") ?? .current
        return c
    }()

    /// 2026-10-<day> hh:mm（上海时间）。2026-10-26 是周一。
    private func at(_ day: Int, _ hour: Int, _ minute: Int = 0, month: Int = 10) -> Date {
        calendar.date(from: DateComponents(year: 2026, month: month, day: day, hour: hour, minute: minute)) ?? Date()
    }

    private func task(_ schedule: ScheduledTask.Schedule, enabled: Bool = true, lastRun: String? = nil) -> ScheduledTask {
        ScheduledTask(name: "t", enabled: enabled, schedule: schedule, directory: "/w", prompt: "p", lastRun: lastRun)
    }

    private let weekdays630 = ScheduledTask.Schedule.daily(minutes: 18 * 60 + 30, weekdaysOnly: true)
    private let friday1845 = ScheduledTask.Schedule.weekly(weekday: 6, minutes: 18 * 60 + 45)

    func testDailyRunsOnceAfterTheSlot() {
        XCTAssertNil(ScheduledTasks.due(task(weekdays630, lastRun: "20261027"), now: at(28, 18, 29), calendar: calendar))
        XCTAssertEqual(ScheduledTasks.due(task(weekdays630, lastRun: "20261027"), now: at(28, 18, 31), calendar: calendar)?.day, at(28, 0))
        XCTAssertNil(ScheduledTasks.due(task(weekdays630, lastRun: "20261028"), now: at(28, 21), calendar: calendar), "当天已运行")
        XCTAssertNil(ScheduledTasks.due(task(weekdays630, enabled: false), now: at(28, 19), calendar: calendar), "没打开")
    }

    func testDailyCatchesUpAMissedDayButNotOnFirstUse() {
        XCTAssertEqual(ScheduledTasks.due(task(weekdays630, lastRun: "20261027"), now: at(29, 10), calendar: calendar)?.day, at(28, 0),
                       "昨天错过了，今天没到点时补昨天")
        XCTAssertNil(ScheduledTasks.due(task(weekdays630), now: at(29, 10), calendar: calendar), "刚建好不补")
        XCTAssertEqual(ScheduledTasks.due(task(weekdays630, lastRun: "20261029"), now: at(31, 19), calendar: calendar)?.day, at(30, 0),
                       "周六不跑，但补上周五")
        let everyDay = ScheduledTask.Schedule.daily(minutes: 18 * 60 + 30, weekdaysOnly: false)
        XCTAssertEqual(ScheduledTasks.due(task(everyDay, lastRun: "20261030"), now: at(31, 19), calendar: calendar)?.day, at(31, 0))
    }

    func testWeeklyRunsOnItsDayAndCatchesUpWithinAWeek() {
        XCTAssertNil(ScheduledTasks.due(task(friday1845), now: at(30, 18, 40), calendar: calendar))
        XCTAssertEqual(ScheduledTasks.due(task(friday1845), now: at(30, 18, 50), calendar: calendar)?.day, at(30, 0))
        XCTAssertNil(ScheduledTasks.due(task(friday1845, lastRun: "20261030"), now: at(30, 20), calendar: calendar))
        XCTAssertEqual(ScheduledTasks.due(task(friday1845, lastRun: "20261023"), now: at(2, 9, month: 11), calendar: calendar)?.day,
                       at(30, 0), "周五错过了，下周一补")
        XCTAssertNil(ScheduledTasks.due(task(friday1845), now: at(2, 9, month: 11), calendar: calendar)?.day, "刚建好不补")
        XCTAssertEqual(ScheduledTasks.due(task(friday1845, lastRun: "20261028"), now: at(30, 19), calendar: calendar)?.day, at(30, 0),
                       "周中手动跑过不影响周五按时跑")
    }

    func testIntervalRunsEachSlotOnceInsideTheWindow() {
        let every5 = ScheduledTask.Schedule.interval(every: 5, from: 10 * 60, to: 19 * 60, weekdaysOnly: true)
        XCTAssertNil(ScheduledTasks.due(task(every5), now: at(28, 9, 59), calendar: calendar), "时间段之前")
        XCTAssertEqual(ScheduledTasks.due(task(every5), now: at(28, 10, 3), calendar: calendar)?.key, "202610281000")
        XCTAssertNil(ScheduledTasks.due(task(every5, lastRun: "202610281000"), now: at(28, 10, 4), calendar: calendar), "同一个时段只跑一次")
        XCTAssertEqual(ScheduledTasks.due(task(every5, lastRun: "202610281000"), now: at(28, 10, 5), calendar: calendar)?.key,
                       "202610281005")
        XCTAssertEqual(ScheduledTasks.due(task(every5, lastRun: "202610281000"), now: at(28, 11, 2), calendar: calendar)?.key,
                       "202610281100", "错过的时段不补，直接跑当前这个")
        XCTAssertNil(ScheduledTasks.due(task(every5), now: at(28, 19, 1), calendar: calendar), "时间段之后")
        XCTAssertNil(ScheduledTasks.due(task(every5), now: at(31, 12), calendar: calendar), "周六")
        XCTAssertTrue(task(every5).reusesSession, "按间隔的默认复用同一个会话")
        XCTAssertFalse(task(weekdays630).reusesSession)
    }

    func testPlaceholdersAreFilledForTheRunDay() {
        let prompt = "{{date}} {{date_label}} {{day}} {{month}} {{week_start}} {{prev_workday}}"
        XCTAssertEqual(ScheduledTasks.render(prompt, day: at(28, 0), calendar: calendar),
                       "2026-10-28 2026-10-28（周三） 20261028 2026-10 2026-10-26 2026-10-27")
        XCTAssertTrue(ScheduledTasks.render("{{prev_workday}}", day: at(26, 0), calendar: calendar).hasSuffix("2026-10-23"),
                      "周一的上一个工作日是上周五")
    }

    func testBackfillDoesEachDayInOrderInOneSession() {
        let t = ScheduledTask(name: "t", schedule: weekdays630, directory: "/w", prompt: "整理 {{date}}")
        let text = ScheduledTasks.backfillPrompt(t, days: [at(23, 0), at(24, 0)], calendar: calendar)
        XCTAssertTrue(text.contains("1. 整理 2026-10-23"))
        XCTAssertTrue(text.contains("2. 整理 2026-10-24"))
        XCTAssertLessThan(text.range(of: "2026-10-23")?.lowerBound ?? text.endIndex, text.range(of: "2026-10-24")?.lowerBound ?? text.startIndex)
        XCTAssertEqual(ScheduledTasks.backfillPrompt(t, days: [at(23, 0)], calendar: calendar), "整理 2026-10-23", "一天就直接用那天的提示词")
    }

    func testCommandAddsTheBinFolderEnvironmentAndClaudeTools() {
        var t = ScheduledTask(name: "t", schedule: weekdays630, directory: "/w", agent: .claude, prompt: "p",
                              allowedTools: ["Bash(ccdesk:*)", "Edit(./**)"], environment: ["SOURCE": "cc desk", "bad name": "x"])
        let command = ScheduledTasks.command(for: t, prompt: "整理今天", binDirectory: "/b")
        XCTAssertEqual(command, #"PATH="/b:$PATH" CC_DESK_TASK='t' SOURCE='cc desk' claude '整理今天' --settings '{"permissions":{"allow":["Bash(ccdesk:*)","Edit(./**)"]}}'"#,
                       "提示词在 --settings 前面；不合法的环境变量名跳过")
        t.agent = .codex
        XCTAssertEqual(ScheduledTasks.command(for: t, prompt: "x", binDirectory: "/b"),
                       #"PATH="/b:$PATH" CC_DESK_TASK='t' SOURCE='cc desk' codex 'x'"#, "免确认的工具只对 Claude")
    }

    func testAllowedToolsKeepTheirSpacesAndWriteRulesBecomeEdit() throws {
        let json = try XCTUnwrap(ScheduledTasks.permissionSettings(["Bash(git log:*)", "Write(./**)", "Edit(./**)", " ", "it's"]))
        let parsed = try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: [String: [String]]]
        XCTAssertEqual(parsed?["permissions"]?["allow"], ["Bash(git log:*)", "Edit(./**)", "it's"], "带空格的规则整条保留；Write 换成 Edit 并去重")
        XCTAssertNil(ScheduledTasks.permissionSettings([]))
        let t = ScheduledTask(name: "t", schedule: weekdays630, directory: "/w", agent: .claude, prompt: "p", allowedTools: ["it's"])
        XCTAssertEqual(ScheduledTasks.command(for: t, prompt: "p", binDirectory: "/b"),
                       #"PATH="/b:$PATH" CC_DESK_TASK='t' claude 'p' --settings '{"permissions":{"allow":["it'\''s"]}}'"#)
    }

    func testTasksSurviveSavingAndLoading() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("tasks-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let tasks = [ScheduledTask(name: "a", enabled: true, schedule: weekdays630, directory: "~/x", prompt: "p", lastRun: "20261028"),
                     ScheduledTask(name: "b", schedule: friday1845, directory: "/y", agent: .pi, prompt: "q",
                                   environment: ["K": "V"])]
        try ScheduledTasks.save(tasks, to: url)
        XCTAssertEqual(ScheduledTasks.load(from: url), tasks)
        let legacy = #"[{"agent":"claude","allowedTools":[],"directory":"/w","enabled":false,"environment":{},"id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","name":"old","prompt":"p","schedule":{"daily":{"minutes":600,"weekdaysOnly":true}}}]"#
        try Data(legacy.utf8).write(to: url)
        XCTAssertEqual(ScheduledTasks.load(from: url).first?.name, "old", "旧版本存的任务（没有新字段）照样读得出")
        XCTAssertEqual(ScheduledTasks.load(from: url.appendingPathExtension("missing")), [])
    }

    func testTemplatesOnlyNeedCCDeskAndUseTheActivityCommand() {
        let templates = ScheduledTasks.templates
        XCTAssertEqual(templates.count, 3)
        for t in templates {
            XCTAssertFalse(t.enabled, "模板新建后默认不开")
            XCTAssertTrue(t.prompt.contains("ccdesk activity"), t.name)
            XCTAssertTrue(t.prompt.contains("{{"), "用占位，不写死日期")
            XCTAssertTrue(t.allowedTools.contains("Bash(ccdesk:*)"))
            XCTAssertTrue(t.directory.hasPrefix("~/Documents/CC Desk/"))
        }
    }
}
