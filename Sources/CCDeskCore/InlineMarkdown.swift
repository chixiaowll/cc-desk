import Foundation

/// 行内 Markdown（粗体、代码、链接），保留换行。
///
/// 裸网址的自动识别只在空白处断开，紧跟在网址后面的中文、全角标点会被算进链接（「https://a.com/x看一下」点开是
/// 「…/x看一下」）。这里把自动识别出来的链接截到第一个非 ASCII 字符为止，后面的字恢复成普通文字。
/// `[文字](网址)`、`<网址>` 写的链接不动。
public enum InlineMarkdown {
    public static func parse(_ text: String) -> AttributedString {
        guard var out = try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)) else {
            return AttributedString(text)
        }
        // 先收集再改：边遍历边改属性会让区间失效。
        let fixes: [(Range<AttributedString.Index>, String)] = out.runs[\.link].compactMap { link, range in
            guard let link else { return nil }
            let shown = String(out[range].characters)
            // 只处理自动识别的：显示的字就是网址本身（解码后相同），且带了非 ASCII 字符。
            guard shown.unicodeScalars.contains(where: { !$0.isASCII }),
                  link.absoluteString == shown || link.absoluteString.removingPercentEncoding == shown else { return nil }
            let ascii = String(shown.prefix { $0.unicodeScalars.allSatisfy(\.isASCII) })
            // 截断后末尾的英文标点也不算网址（和自动识别的规则一致）。
            var kept = Substring(ascii)
            while let last = kept.last, ".,;:!?'\")".contains(last) { kept = kept.dropLast() }
            return (range, String(kept))
        }
        for (range, kept) in fixes {
            let split = out.characters.index(range.lowerBound, offsetBy: kept.count)
            out[split..<range.upperBound].link = nil
            out[range.lowerBound..<split].link = kept.isEmpty ? nil : URL(string: kept)
        }
        return out
    }
}
