import Foundation

/// 终端里点开的 URL 的修正。
///
/// SwiftTerm 识别隐式链接时，上一行写到接近右边缘、下一行开头又是能接在 URL 里的字符，就猜是同一个链接被折行了，
/// 把两行拼起来（并去掉下一行开头的空白）。Claude Code 这类程序自己排版的列表里，URL 恰好占满一行时，下一行的列表符号
/// （「- 」「* 」「1. 」）就被拼进了链接末尾，点开变成 `…?ref=master-`。这里把这种拼接撤掉。
public enum TerminalLinks {
    /// 列表符号：`-` `*` `+` `•` `·`，或 `1.` `2)` 这类编号，后面跟空白。
    private static let listMarker = try! NSRegularExpression(pattern: #"^([-*+•·]|\d{1,3}[.)])\s"#)

    /// link：SwiftTerm 识别出的链接；rows：屏幕上各行的文字（从上到下）。
    /// 链接 = 某行行尾的一段 + 下一行开头的列表符号时，去掉这个列表符号；其他情况原样返回。
    public static func trimJoinedListMarker(_ link: String, rows: [String]) -> String {
        guard rows.count >= 2 else { return link }
        for i in 0..<(rows.count - 1) {
            let lower = rows[i + 1].drop(while: { $0 == " " || $0 == "\t" })
            let lowerText = String(lower)
            let ns = lowerText as NSString
            guard let m = listMarker.firstMatch(in: lowerText, range: NSRange(location: 0, length: ns.length)) else {
                continue
            }
            let marker = ns.substring(with: m.range(at: 1))
            guard link.hasSuffix(marker) else { continue }
            let head = String(link.dropLast(marker.count))
            guard head.contains("://") else { continue }
            var upper = rows[i]
            while let last = upper.last, last == " " || last == "\t" || last == TerminalPaths.wideSpacer {
                upper.removeLast()
            }
            if upper.hasSuffix(head) {
                return head
            }
        }
        return link
    }

    /// 网址后面紧跟的中文 / 全角标点被算进了链接（「https://a.com/x看一下」点开是「…/x%E7%9C%8B…」，12-21 主人）：
    /// 屏幕上确实是「网址 + 中文」连着写的，就截到第一个非 ASCII 字符为止（末尾的英文标点一起去掉）。
    /// 屏幕上显示的就是转码后的网址（%E7…）、或链接里本来没有中文的，原样返回。
    public static func trimTrailingText(_ link: String, rows: [String]) -> String {
        let decoded = link.removingPercentEncoding ?? link
        guard decoded.unicodeScalars.contains(where: { !$0.isASCII }) else { return link }
        let screen = rows.map { $0.replacingOccurrences(of: String(TerminalPaths.wideSpacer), with: "") }.joined(separator: "\n")
        let flat = rows.map { $0.replacingOccurrences(of: String(TerminalPaths.wideSpacer), with: "") }.joined()
        guard screen.contains(decoded) || flat.contains(decoded) else { return link }
        var kept = Substring(String(decoded.prefix { $0.unicodeScalars.allSatisfy(\.isASCII) }))
        while let last = kept.last, ".,;:!?'\")".contains(last) { kept = kept.dropLast() }
        return kept.contains("://") ? String(kept) : link
    }
}

/// 点开的本机文件不存在时兜底找一下：agent 写的相对路径常省掉一两层目录（「notes/x.md」实际在「资料/notes/x.md」），
/// 或者目录搬过。从路径里最近一层存在的目录往下找（最多 3 层），结尾一致的只有一个就用它。
public enum MissingFileLink {
    public enum Result: Equatable {
        case found(String)
        case ambiguous([String])
        case missing(nearestDir: String)
    }

    /// file:// 链接或绝对路径 → 路径；别的链接返回 nil（不管）。
    public static func localPath(_ link: String) -> String? {
        if link.hasPrefix("/") { return link }
        guard let url = URL(string: link), url.isFileURL else { return nil }
        return url.path
    }

    public static func resolve(_ path: String, maxDepth: Int = 3, fm: FileManager = .default) -> Result {
        var parts = (path as NSString).pathComponents
        var tail: [String] = []
        while parts.count > 1 {
            let dir = NSString.path(withComponents: parts)
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: dir, isDirectory: &isDir), isDir.boolValue { break }
            tail.insert(parts.removeLast(), at: 0)
        }
        let base = NSString.path(withComponents: parts)
        guard !tail.isEmpty else { return .missing(nearestDir: base) }
        let suffix = "/" + tail.joined(separator: "/")
        var hits: [String] = []
        func walk(_ dir: String, _ depth: Int) {
            guard depth <= maxDepth, hits.count < 5,
                  let names = try? fm.contentsOfDirectory(atPath: dir) else { return }
            for name in names where !name.hasPrefix(".") {
                let p = dir + "/" + name
                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: p, isDirectory: &isDir), isDir.boolValue else { continue }
                if fm.fileExists(atPath: p + suffix) { hits.append(p + suffix) }
                walk(p, depth + 1)
            }
        }
        walk(base, 1)
        if hits.count == 1 { return .found(hits[0]) }
        return hits.isEmpty ? .missing(nearestDir: base) : .ambiguous(hits)
    }
}
