import Foundation
import CCDeskCore

/// 对话记录备份（设计 §33）：启动 1 分钟后备份一次，之后每 10 分钟一次，在低优先级后台队列里跑。
/// 用 APFS 克隆（`copyfile` + `COPYFILE_CLONE`）：备份与原文件共用磁盘块，原文件还在时几乎不占额外空间；
/// 原文件被 agent 清理掉后，备份才真正占空间。原文件变长时重新克隆；变短时旧备份改名留下再克隆。
/// 备份里的文件从不删除。
final class TranscriptArchiver {
    static let enabledKey = "transcriptArchiveEnabled"
    static let interval: TimeInterval = 600

    let archiveRoot: URL
    private let sources: [TranscriptArchive.Source]
    private let queue = DispatchQueue(label: "cc-desk.archive", qos: .utility)
    private var timer: Timer?
    private var running = false

    struct Stats: Equatable {
        var scanned = 0
        var cloned = 0
        var kept = 0
        var failed = 0
    }

    init(archiveRoot: URL = TranscriptArchive.defaultRoot, sources: [TranscriptArchive.Source] = TranscriptArchive.standardSources) {
        self.archiveRoot = archiveRoot
        self.sources = sources
    }

    static var isEnabled: Bool {
        UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true
    }

    /// 开始定时备份（只在主线程调用）。
    func start() {
        guard timer == nil else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 60) { [weak self] in self?.runNow() }
        let t = Timer(timeInterval: Self.interval, repeats: true) { [weak self] _ in self?.runNow() }
        t.tolerance = 60
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    /// 立即备份一次（已在跑时忽略）；completion 在主线程。
    func runNow(completion: ((Stats) -> Void)? = nil) {
        guard Self.isEnabled, !running else { return }
        running = true
        queue.async { [weak self] in
            guard let self else { return }
            let started = Date()
            let stats = self.backup()
            AssistantDiag.log(String(format: "archive: scanned %d, cloned %d, kept %d, failed %d in %.1f s",
                                     stats.scanned, stats.cloned, stats.kept, stats.failed, Date().timeIntervalSince(started)))
            DispatchQueue.main.async {
                self.running = false
                completion?(stats)
            }
        }
    }

    /// 只在 queue 上调用。
    private func backup() -> Stats {
        var stats = Stats()
        let fm = FileManager.default
        for source in sources {
            for file in TranscriptArchive.files(in: source, fileManager: fm) {
                guard let target = TranscriptArchive.archivedURL(for: file, source: source, archiveRoot: archiveRoot),
                      let src = try? fm.attributesOfItem(atPath: file.path),
                      let srcSize = (src[.size] as? NSNumber)?.int64Value,
                      let srcDate = src[.modificationDate] as? Date else { continue }
                stats.scanned += 1
                let dst = try? fm.attributesOfItem(atPath: target.path)
                let action = TranscriptArchive.action(sourceSize: srcSize, sourceModified: srcDate,
                                                      archivedSize: (dst?[.size] as? NSNumber)?.int64Value,
                                                      archivedModified: dst?[.modificationDate] as? Date)
                switch action {
                case .skip:
                    continue
                case .keepOldThenClone:
                    try? fm.moveItem(at: target, to: TranscriptArchive.keptName(for: target, at: Date()))
                    stats.kept += 1
                case .clone:
                    break
                }
                if Self.cloneReplacing(file, to: target) {
                    stats.cloned += 1
                } else {
                    stats.failed += 1
                }
            }
        }
        return stats
    }

    @discardableResult
    static func cloneReplacing(_ src: URL, to dst: URL) -> Bool {
        TranscriptArchive.cloneReplacing(src, to: dst)
    }

    /// 备份占用的空间（逻辑大小；APFS 上与原文件共用的部分并不额外占盘）。只在后台调用。
    func archivedBytes() -> Int64 {
        guard let walker = FileManager.default.enumerator(at: archiveRoot, includingPropertiesForKeys: [.fileSizeKey]) else {
            return 0
        }
        var total: Int64 = 0
        for case let url as URL in walker {
            total += Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }
        return total
    }
}
