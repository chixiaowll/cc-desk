import Foundation
import CCDeskCore

/// 收件箱日志的读写（设计 §39）：`~/.cc-desk/inbox.jsonl` 只追加，同 id 后写的覆盖前面的。命令行（多个 agent 同时写）
/// 和 App 都先拿 `inbox.lock` 的文件锁再写；锁放在单独的文件上，整理日志（换成新文件）时也不会丢掉别人的写入。
enum InboxStore {
    static var log: URL { Inbox.defaultLog }
    static var lockFile: URL { log.deletingLastPathComponent().appendingPathComponent("inbox.lock") }

    /// 在文件锁里执行。
    static func locked<T>(_ body: () throws -> T) throws -> T {
        try FileManager.default.createDirectory(at: log.deletingLastPathComponent(), withIntermediateDirectories: true)
        let fd = open(lockFile.path, O_RDWR | O_CREAT, 0o600)
        guard fd >= 0 else { throw CocoaError(.fileWriteNoPermission) }
        defer { close(fd) }
        flock(fd, LOCK_EX)
        defer { flock(fd, LOCK_UN) }
        return try body()
    }

    static func append(_ records: [Inbox.Record]) throws {
        try locked {
            let fd = open(log.path, O_WRONLY | O_CREAT | O_APPEND, 0o600)
            guard fd >= 0 else { throw CocoaError(.fileWriteNoPermission) }
            defer { close(fd) }
            for record in records {
                let data = Inbox.line(record)
                _ = data.withUnsafeBytes { write(fd, $0.baseAddress, data.count) }
            }
        }
    }

    /// 当前的全部条目（没有日志时为空）。
    static func items() -> [String: InboxItem] {
        var items: [String: InboxItem] = [:]
        Inbox.apply(Inbox.records(in: (try? Data(contentsOf: log)) ?? Data()), to: &items)
        return items
    }

    /// 从 offset 起新增的记录与新的末尾；文件比 offset 短（被整理过）时为 nil，调用方从头再读。
    static func records(from offset: UInt64) -> (records: [Inbox.Record], end: UInt64)? {
        guard let handle = try? FileHandle(forReadingFrom: log) else { return offset == 0 ? ([], 0) : nil }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        guard size >= offset else { return nil }
        guard size > offset else { return ([], size) }
        try? handle.seek(toOffset: offset)
        let data = (try? handle.readToEnd()) ?? Data()
        // 只处理完整的行；最后半行（另一个进程正在写）留到下次。
        guard let last = data.lastIndex(of: UInt8(ascii: "\n")) else { return ([], offset) }
        let complete = data[data.startIndex...last]
        return (Inbox.records(in: Data(complete)), offset + UInt64(complete.count))
    }

    /// 整理日志：只留 30 天内更新过的条目，一条一行重写（先写临时文件再换上去）。
    static func compact(now: Date = Date()) {
        try? locked {
            let kept = Inbox.retained(Array(items().values), now: now)
            var data = Data()
            for item in Inbox.sorted(kept).reversed() { data.append(Inbox.line(.upsert(item))) }
            let tmp = log.appendingPathExtension("tmp")
            try data.write(to: tmp)
            chmod(tmp.path, 0o600)
            _ = rename(tmp.path, log.path)
        }
    }
}
