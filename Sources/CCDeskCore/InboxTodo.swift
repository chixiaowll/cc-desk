import Foundation

/// 待办：消息里要你去做的事。收到新消息时用最便宜的模型看一眼（只输出一行 JSON，不开会话、不用工具），
/// 是在让你做事就记在那条消息上；也可以手动记。没做完一直留在「待办」里，到期和每天早上提醒。
public enum InboxTodo {
    public static let autoKey = "inboxTodoAuto"
    public static let model = "haiku"

    static func dayFormatter() -> DateFormatter {
        let f = DateFormatter()
        f.calendar = Calendar(identifier: .gregorian)
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f
    }

    public static func day(_ date: Date) -> String { dayFormatter().string(from: date) }
    public static func date(ofDay day: String?) -> Date? { day.flatMap { $0.isEmpty ? nil : dayFormatter().date(from: $0) } }

    /// 给模型的系统提示：只判断这一条消息是不是在让用户做事。
    public static func systemPrompt(today: Date) -> String {
        let weekday = DateFormatter()
        weekday.locale = Locale(identifier: "zh_CN")
        weekday.dateFormat = "EEEE"
        return L("inbox.todo.prompt", day(today), weekday.string(from: today))
    }

    /// 模型回答里的待办；不是让用户做事（todo 为 null / 空）或看不懂时返回 nil。
    public static func parse(_ answer: String) -> (todo: String, due: String?)? {
        guard let start = answer.firstIndex(of: "{"), let end = answer.lastIndex(of: "}"), start < end,
              let json = try? JSONSerialization.jsonObject(with: Data(answer[start...end].utf8)) as? [String: Any],
              let todo = (json["todo"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !todo.isEmpty, todo.lowercased() != "null" else { return nil }
        let due = (json["due"] as? String).flatMap { date(ofDay: $0) != nil ? $0 : nil }
        return (String(todo.prefix(120)), due)
    }

    /// 把识别出的待办记到条目上：已经有没做完的待办时接在后面（同一会话里又提了一件事），截止日取较早的。
    public static func adding(_ todo: String, due: String?, to item: InboxItem) -> InboxItem {
        var updated = item
        if item.hasOpenTodo, let old = item.todo, !old.contains(todo) {
            updated.todo = old + "；" + todo
            updated.todoDue = [item.todoDue, due].compactMap { $0 }.filter { !$0.isEmpty }.min() ?? ""
        } else {
            updated.todo = todo
            updated.todoDue = due ?? ""
        }
        updated.todoDoneAt = ""
        return updated
    }

    /// 截止日相对今天：已过期（负数）、今天（0）、还有几天；没有期限为 nil。
    public static func daysLeft(_ item: InboxItem, now: Date, calendar: Calendar = .current) -> Int? {
        guard let due = date(ofDay: item.todoDue) else { return nil }
        return calendar.dateComponents([.day], from: calendar.startOfDay(for: now), to: calendar.startOfDay(for: due)).day
    }

    public static func dueLabel(_ item: InboxItem, now: Date) -> String? {
        guard let days = daysLeft(item, now: now) else { return nil }
        if days < 0 { return L("inbox.todo.overdue", -days) }
        if days == 0 { return L("inbox.todo.dueToday") }
        if days == 1 { return L("inbox.todo.dueTomorrow") }
        return L("inbox.todo.dueIn", days)
    }

    /// 没做完的待办：有期限的按期限从近到远在前，没期限的按记下的时间在后。
    public static func open(_ items: [InboxItem]) -> [InboxItem] {
        items.filter(\.hasOpenTodo).sorted { a, b in
            switch (date(ofDay: a.todoDue), date(ofDay: b.todoDue)) {
            case let (x?, y?): return x != y ? x < y : a.updatedAt > b.updatedAt
            case (_?, nil): return true
            case (nil, _?): return false
            case (nil, nil): return a.updatedAt > b.updatedAt
            }
        }
    }

    /// 每天早上的提醒：今天还没提醒过、过了 9:30、有没做完的待办时给出标题和正文。
    public static func digest(_ items: [InboxItem], now: Date, lastDay: String?, calendar: Calendar = .current) -> (title: String, body: String)? {
        // 先做便宜的判断：每 2 秒轮询一次，一天里绝大多数时候到这里就返回，不用把全部待办排一遍序。
        guard lastDay != day(now) else { return nil }
        let minutes = calendar.component(.hour, from: now) * 60 + calendar.component(.minute, from: now)
        guard minutes >= 9 * 60 + 30 else { return nil }
        let todos = open(items)
        guard !todos.isEmpty else { return nil }
        let urgent = todos.filter { (daysLeft($0, now: now, calendar: calendar) ?? 1) <= 0 }.count
        let title = urgent > 0 ? L("inbox.todo.digest.urgent", todos.count, urgent) : L("inbox.todo.digest", todos.count)
        return (title, todos.prefix(3).compactMap(\.todo).joined(separator: "\n"))
    }
}
