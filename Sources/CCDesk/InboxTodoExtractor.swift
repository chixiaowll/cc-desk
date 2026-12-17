import Foundation
import CCDeskCore

/// 用最便宜的模型看一条消息里有没有要你做的事（见 InboxTodo）：`claude -p --model haiku`，不带工具、不读配置、不存会话，
/// 换掉默认的系统提示——一条消息几百个 token。在后台跑，结果回到主线程。没装 claude 或看不懂回答时当作没有待办。
enum InboxTodoExtractor {
    static let timeout: TimeInterval = 40
    private static let queue = DispatchQueue(label: "cc-desk.inbox.todo", qos: .utility)

    static var enabled: Bool { UserDefaults.standard.bool(forKey: InboxTodo.autoKey) }

    static func extract(from text: String, sender: String?, now: Date = Date(),
                        completion: @escaping ((todo: String, due: String?)?) -> Void) {
        let message = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !message.isEmpty else { return completion(nil) }
        queue.async {
            let found = run(message: String(message.prefix(2000)), sender: sender, now: now)
            DispatchQueue.main.async { completion(found) }
        }
    }

    private static func run(message: String, sender: String?, now: Date) -> (todo: String, due: String?)? {
        guard let claude = AssistantClient.shared.resolvedClaude() else { return nil }
        let prompt = (sender.map { "\($0)：" } ?? "") + message
        let args = ["-p", prompt, "--model", InboxTodo.model, "--output-format", "json", "--tools", "",
                    "--strict-mcp-config", "--setting-sources", "", "--no-session-persistence",
                    "--system-prompt", InboxTodo.systemPrompt(today: now)]
        var environment = ProcessInfo.processInfo.environment
        if let path = claude.searchPath { environment["PATH"] = path }
        let directory = AssistantClient.workingDirectory
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        guard case .exited(let out) = ProcessRunner.capture(claude.path, args, environment: environment, cwd: directory,
                                                           timeout: timeout, maxOutputBytes: 200_000), out.status == 0,
              let json = try? JSONSerialization.jsonObject(with: Data(out.stdout.utf8)) as? [String: Any],
              let answer = json["result"] as? String else {
            AssistantDiag.log("inbox todo: extraction failed")
            return nil
        }
        return InboxTodo.parse(answer)
    }
}
