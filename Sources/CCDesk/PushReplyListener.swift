import Foundation
import CCDeskCore

/// 订阅 ntfy 的回传主题：手机上点了推送里的按钮（AI 自动回复 / AI 拟回复），指令从这里回到这台 Mac。
/// 地址、行的解析在 CCDeskCore（`PushReply`）；这里只维持一条往外的长连接，断了就重连并补上中间漏掉的。
/// `update` 只在主线程调用；`onCommand` 在主线程回调。
final class PushReplyListener {
    var onCommand: ((PushReply.Command) -> Void)?
    private var endpoint: PushReply.Endpoint?
    private var task: Task<Void, Never>?
    private let session: URLSession

    init() {
        let configuration = URLSessionConfiguration.ephemeral
        // ntfy 每 45 秒发一次 keepalive：两分钟没有数据就当连接已断。
        configuration.timeoutIntervalForRequest = 120
        configuration.timeoutIntervalForResource = 60 * 60 * 24 * 7
        session = URLSession(configuration: configuration)
    }

    /// 设置或密钥变了时调用：地址没变就不动，nil = 停止订阅。
    func update(_ new: PushReply.Endpoint?) {
        guard new != endpoint else { return }
        endpoint = new
        task?.cancel()
        task = nil
        guard let new else { return }
        AssistantDiag.log("push reply: listening")
        let deliver: @Sendable (PushReply.Command) -> Void = { [weak self] command in
            DispatchQueue.main.async { self?.onCommand?(command) }
        }
        task = Task.detached { [session] in
            await Self.run(new, session: session, deliver: deliver)
        }
    }

    private static func run(_ endpoint: PushReply.Endpoint, session: URLSession,
                            deliver: @Sendable (PushReply.Command) -> Void) async {
        var since = String(Int(Date().timeIntervalSince1970))
        var seen: [String] = []
        var delay: UInt64 = 2
        while !Task.isCancelled {
            do {
                var request = URLRequest(url: endpoint.url(since: since))
                for (name, value) in endpoint.headers { request.setValue(value, forHTTPHeaderField: name) }
                let (bytes, response) = try await session.bytes(for: request)
                let http = (response as? HTTPURLResponse)?.statusCode ?? 0
                guard (200..<300).contains(http) else { throw URLError(.badServerResponse) }
                delay = 2
                for try await line in bytes.lines {
                    guard let event = PushReply.parse(line: line) else { continue }
                    since = event.id
                    guard !seen.contains(event.id) else { continue }
                    seen = Array((seen + [event.id]).suffix(50))
                    if let command = event.command {
                        // 日志不记是哪一条（编号里有频道）。
                        AssistantDiag.log("push reply: \(command.auto ? "auto" : "draft")")
                        deliver(command)
                    }
                }
            } catch {
                if Task.isCancelled { return }
                let ns = error as NSError
                AssistantDiag.log("push reply: disconnected \(ns.domain) \(ns.code)")
            }
            try? await Task.sleep(nanoseconds: delay * 1_000_000_000)
            delay = min(delay * 2, 60)
        }
    }
}
