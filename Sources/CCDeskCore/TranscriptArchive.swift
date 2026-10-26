import Foundation

/// 对话记录备份（设计 §33）：各 agent 会自动清理旧对话（Claude 默认 30 天），CC Desk 把它们的记录备份到
/// `~/.cc-desk/archive/<agent>/<相对路径>`。原文件被删后备份仍在，历史里可以看到并恢复。
/// 这里是纯规则：要备份哪些文件、每个文件该怎么做；实际复制（APFS 克隆）由 App 层执行。
public enum TranscriptArchive {
    public static let defaultRoot = URL(fileURLWithPath: NSHomeDirectory())
        .appendingPathComponent(".cc-desk/archive", isDirectory: true)

    /// 备份来源：agent 名（备份目录里的子目录）与它的记录根目录。
    public struct Source: Equatable, Sendable {
        public let name: String
        public let root: URL

        public init(name: String, root: URL) {
            self.name = name
            self.root = root
        }
    }

    public static var standardSources: [Source] {
        [Source(name: "claude", root: TranscriptIndex.defaultRoot),
         Source(name: "codex", root: AgentSessionIndex.defaultCodexRoot),
         Source(name: "pi", root: AgentSessionIndex.defaultPiRoot)]
    }

    /// 一个文件该怎么备份。
    public enum Action: Equatable, Sendable {
        /// 备份已是最新（大小与修改时间都没变）。
        case skip
        /// 还没有备份，或原文件只是变长了：用原文件的克隆替换备份（APFS 上几乎不占额外空间）。
        case clone
        /// 原文件比备份短（被重写 / 截断）：先把旧备份改名留下，再克隆新的，免得丢掉旧内容。
        case keepOldThenClone
    }

    /// 原文件（大小、修改时间）对比现有备份（大小、修改时间；没有备份时为 nil）。
    public static func action(sourceSize: Int64, sourceModified: Date,
                              archivedSize: Int64?, archivedModified: Date?) -> Action {
        guard let archivedSize else { return .clone }
        if sourceSize < archivedSize { return .keepOldThenClone }
        if sourceSize == archivedSize, let archivedModified,
           abs(archivedModified.timeIntervalSince(sourceModified)) < 1 { return .skip }
        return .clone
    }

    /// 备份文件的位置：`<archive>/<agent>/<相对来源根目录的路径>`。
    public static func archivedURL(for file: URL, source: Source, archiveRoot: URL = defaultRoot) -> URL? {
        let base = source.root.standardizedFileURL.path
        let path = file.standardizedFileURL.path
        let prefix = base.hasSuffix("/") ? base : base + "/"
        guard path.hasPrefix(prefix) else { return nil }
        let relative = String(path.dropFirst(prefix.count))
        guard !relative.isEmpty, !relative.split(separator: "/").contains("..") else { return nil }
        return archiveRoot.appendingPathComponent(source.name, isDirectory: true).appendingPathComponent(relative)
    }

    /// 旧备份改名时用的名字：`<名字>.<时间>.jsonl`。
    public static func keptName(for archived: URL, at date: Date) -> URL {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd-HHmmss"
        let stem = archived.deletingPathExtension().lastPathComponent
        return archived.deletingLastPathComponent()
            .appendingPathComponent("\(stem).\(f.string(from: date)).\(archived.pathExtension)")
    }

    /// 来源目录下要备份的文件：所有 .jsonl（含子目录，如 Claude 的子 agent 记录）。
    public static func files(in source: Source, fileManager: FileManager = .default) -> [URL] {
        guard let walker = fileManager.enumerator(at: source.root, includingPropertiesForKeys: [.isRegularFileKey],
                                                  options: [.skipsHiddenFiles]) else { return [] }
        var out: [URL] = []
        for case let url as URL in walker where url.pathExtension == "jsonl" {
            out.append(url)
        }
        return out
    }

    /// 克隆 src 到 dst（先克隆到临时文件再改名替换，备份文件不会出现半截）；克隆不行时退回普通复制。
    /// 修改时间保持与原文件一致（下次据此判断有没有变化）。
    @discardableResult
    public static func cloneReplacing(_ src: URL, to dst: URL) -> Bool {
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: dst.deletingLastPathComponent(), withIntermediateDirectories: true)
        } catch {
            return false
        }
        let tmp = dst.deletingLastPathComponent().appendingPathComponent(".\(dst.lastPathComponent).\(UUID().uuidString).tmp")
        // COPYFILE_CLONE：能克隆就克隆，否则自动退回普通复制；COPYFILE_ALL 保留修改时间等元数据。
        let ok = copyfile(src.path, tmp.path, nil, copyfile_flags_t(COPYFILE_CLONE | COPYFILE_ALL)) == 0
        guard ok else {
            try? fm.removeItem(at: tmp)
            return false
        }
        if rename(tmp.path, dst.path) != 0 {
            try? fm.removeItem(at: tmp)
            return false
        }
        return true
    }

}
