import Foundation
import CCDeskCore

struct ActivityCollector {
    /// 不包含的目录（`Activity.isExcluded`）。
    let excluded: [String]
    /// 额外要查提交的项目目录（侧栏里的项目、最近用过的目录）。
    var knownRoots: [String] = []
    let resolver = ProjectResolver(git: SystemProbe.git)

    static let sources: [(AgentKind, URL)] = [
        (.claude, TranscriptIndex.defaultRoot),
        (.codex, AgentSessionIndex.defaultCodexRoot),
        (.pi, AgentSessionIndex.defaultPiRoot),
        (.opencode, OpenCodeMirror.defaultRoot),
    ]

    func projects(on day: Date, withLines: Bool = true) -> [Activity.Project] {
        let range = Activity.dayInterval(day)
        var byRoot: [String: Activity.Project] = [:]
        var editRoots: Set<String> = []
        for (kind, file) in Self.transcriptFiles(modifiedSince: range.start) {
            guard let (session, edited, documents) = session(kind: kind, file: file, range: range, withLines: withLines),
                  !Activity.isExcluded(session.cwd, by: excluded) else { continue }
            let roots = edited.compactMap(root(ofFile:))
            editRoots.formUnion(roots)
            let projectRoot = Self.mostCommon(roots) ?? resolver.resolve(session.cwd).root
            guard !Activity.isExcluded(projectRoot, by: excluded) else { continue }
            var project = byRoot[projectRoot]
                ?? Activity.Project(root: projectRoot, name: (projectRoot as NSString).lastPathComponent)
            project.sessions.append(session)
            for doc in documents where !Activity.isExcluded(doc.path, by: excluded) && !project.documents.contains(doc) {
                project.documents.append(doc)
            }
            byRoot[projectRoot] = project
        }
        let roots = Set(byRoot.keys).union(editRoots).union(knownRoots.map { resolver.resolve($0).root })
        for root in roots where !Activity.isExcluded(root, by: excluded) {
            let commits = Self.commits(root: root, range: range)
            guard !commits.isEmpty else { continue }
            var project = byRoot[root] ?? Activity.Project(root: root, name: (root as NSString).lastPathComponent)
            project.commits = commits
            byRoot[root] = project
        }
        return byRoot.values.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// 改动的文件所在的 git 仓库根目录（文件所在目录已不存在、或不在 git 仓库里时为 nil）。
    private func root(ofFile path: String) -> String? {
        let dir = (path as NSString).deletingLastPathComponent
        var isDir: ObjCBool = false
        guard dir.hasPrefix("/"), FileManager.default.fileExists(atPath: dir, isDirectory: &isDir), isDir.boolValue else { return nil }
        let ref = resolver.resolve(dir)
        return ref.root == ProjectResolver.canonical(dir) && SystemProbe.git(cwd: dir, args: ["rev-parse", "--git-dir"]) == nil
            ? nil : ref.root
    }

    static func mostCommon(_ items: [String]) -> String? {
        var counts: [String: Int] = [:]
        for item in items { counts[item, default: 0] += 1 }
        return counts.max { a, b in a.value != b.value ? a.value < b.value : a.key > b.key }?.key
    }

    /// 记录文件里这一天的记录、改动的文件和当天产出的文档；这一天没有内容时为 nil。
    private func session(kind: AgentKind, file: URL, range: DateInterval,
                         withLines: Bool) -> (Activity.Session, [String], [Activity.Document])? {
        guard let data = try? Data(contentsOf: file, options: .alwaysMapped) else { return nil }
        let entries = Activity.entries(kind: kind, data: data, range: range)
        let lines = Activity.condense(entries)
        guard !lines.isEmpty else { return nil }
        let head = TranscriptReader.readHead(file)
        let tail = TranscriptReader.readTail(file)
        let cwd: String?
        let meta: TranscriptMeta
        switch kind {
        case .claude:
            cwd = TranscriptReader.cwd(fromHead: head)
            meta = TranscriptReader.meta(fromTail: tail, head: head)
        default:
            cwd = AgentTranscriptReader.header(kind: kind, head: head)?.cwd
            meta = AgentTranscriptReader.meta(kind: kind, head: head, tail: tail)
        }
        guard let cwd else { return nil }
        let material = Activity.Session(kind: kind, title: meta.displayTitle(fallbackName: nil, fallbackIsDerived: true),
                                               cwd: cwd, lines: withLines ? lines : [])
        let edited = Activity.editedPaths(entries)
        let documents = withLines
            ? Activity.documents(edited: edited, mentioned: Activity.mentionedPaths(entries, cwd: cwd), since: range.start,
                                info: Self.fileInfo)
            : []
        return (material, edited, documents)
    }

    static func fileInfo(_ path: String) -> Activity.FileInfo? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              let modified = attrs[.modificationDate] as? Date else { return nil }
        return Activity.FileInfo(isFile: attrs[.type] as? FileAttributeType == .typeRegular, modified: modified,
                                size: (attrs[.size] as? NSNumber)?.int64Value ?? 0)
    }

    /// 各 agent 的记录，加上已被 agent 清理掉、只剩 CC Desk 备份的那些（设计 §33；备份保留原文件的修改时间）。
    static func transcriptFiles(modifiedSince since: Date) -> [(AgentKind, URL)] {
        var out = sources.flatMap { kind, root in files(under: root, modifiedSince: since).map { (kind, $0) } }
        let kinds: [String: AgentKind] = ["claude": .claude, "codex": .codex, "pi": .pi]
        for source in TranscriptArchive.standardSources {
            guard let kind = kinds[source.name] else { continue }
            let dir = TranscriptArchive.defaultRoot.appendingPathComponent(source.name, isDirectory: true)
            for url in files(under: dir, modifiedSince: since) {
                let relative = String(url.path.dropFirst(dir.path.count + 1))
                let original = source.root.appendingPathComponent(relative).path
                if Activity.usesArchivedCopy(name: url.lastPathComponent,
                                            originalExists: FileManager.default.fileExists(atPath: original)) {
                    out.append((kind, url))
                }
            }
        }
        return out
    }

    /// root 下 `since` 之后改过的 .jsonl（跳过 Claude 子 agent 的记录）。
    static func files(under root: URL, modifiedSince since: Date) -> [URL] {
        guard let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.contentModificationDateKey],
                                                          options: [.skipsHiddenFiles]) else { return [] }
        var out: [URL] = []
        for case let url as URL in walker where url.pathExtension == "jsonl" && !url.path.contains("/subagents/") {
            let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            if let modified, modified >= since { out.append(url) }
        }
        return out
    }

    /// 本人（这个仓库的 user.email）这一天在所有分支上的提交，`<短 hash> <标题>`；不是 git 仓库或没配邮箱时为空。
    static func commits(root: String, range: DateInterval) -> [String] {
        guard let email = SystemProbe.git(cwd: root, args: ["config", "user.email"])?
            .trimmingCharacters(in: .whitespacesAndNewlines), !email.isEmpty else { return [] }
        let iso = ISO8601DateFormatter()
        let log = SystemProbe.git(cwd: root, args: ["log", "--all", "--no-merges", "--author=\(email)",
                                                    "--since=\(iso.string(from: range.start))",
                                                    "--until=\(iso.string(from: range.end))",
                                                    "--pretty=format:%h %s"])
        return Activity.commits(fromGitLog: log ?? "")
    }
}

extension ActivityCollector {
    static let excludedKey = "activityExcluded"

    /// 设置里「活动记录不包含的目录」（每行一个，可以写 `~`）。
    static var excludedSetting: [String] {
        Activity.list(from: UserDefaults.standard.string(forKey: excludedKey) ?? "").map { ($0 as NSString).expandingTildeInPath }
    }
}
