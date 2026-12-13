import Foundation

/// 离线测试替身：真实实现依赖 SwiftUI 与 UserDefaults，这里只保留
/// `TXTIndexer` 需要的章节识别接口，行为与内置「中文章节」规则一致。
struct HeadingMatcher {
    struct HeadingRule {
        let regex: NSRegularExpression
        let level: Int
    }

    struct CorrectionRule {
        let regex: NSRegularExpression
        let template: String
    }

    let headings: [HeadingRule]
    let corrections: [CorrectionRule] = []

    static func current(scope: DirectoryRuleScope = .txt) -> HeadingMatcher {
        let patterns = [
            "^第\\s*[0-9零一二三四五六七八九十百千万两]+\\s*[章回节篇话幕]",
            "^(序章|序言|自序|前言|楔子|引子|后记|尾声|终章|番外|外传|附录|作者的话|内容简介|简介)(\\s|$|[:：、.．·—-])",
            "^(Chapter|CHAPTER|Part|PART)\\s+[0-9IVXLCDMivxlcdm]+"
        ]
        let headings = patterns.compactMap { pattern -> HeadingRule? in
            guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
            return HeadingRule(regex: regex, level: 1)
        }
        return HeadingMatcher(headings: headings)
    }

    func match(_ line: String) -> (title: String, level: Int)? {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 2, trimmed.count <= 40 else { return nil }
        let range = NSRange(location: 0, length: (trimmed as NSString).length)
        for rule in headings where rule.regex.firstMatch(in: trimmed, options: [], range: range) != nil {
            return (trimmed, rule.level)
        }
        return nil
    }
}

enum DirectoryRuleScope: String {
    case all
    case txt
    case epub
}

/// `TXTIndexer.index` 的默认参数会读取规则版本；测试里固定一个值即可。
final class DirectoryRuleStore {
    static let shared = DirectoryRuleStore()
    var versionToken: String { "test" }
    init() {}
}
