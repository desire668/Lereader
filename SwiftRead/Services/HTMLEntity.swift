import Foundation

/// 统一的 HTML 实体解码器。
///
/// 全 App 的实体解码都走这一个实现（书源 HTML 解析、EPUB 分词、纯文本/JSON 正文、
/// 旧缓存兜底），保证行为一致。核心约束：
/// - **单遍解码**：一次正则扫描，绝不循环替换，`&amp;emsp;` 解码一次得到字面
///   `&emsp;`，不会被继续展开成空格（`&amp;amp;emsp;` → `&amp;emsp;`）。
/// - 未识别的实体与畸形写法（缺分号）原样保留，不破坏正文。
/// - 十进制（`&#8195;`）与十六进制（`&#x2003;`）数字实体都支持。
enum HTMLEntity {
    /// 命名实体表（键一律小写，匹配时大小写不敏感）。
    /// 空白类实体的映射：`&emsp;` → 全角空格 U+3000（与正文归一化的中文缩进处理衔接，
    /// 会得到与其他书源「直接写全角空格」一致的两空格缩进）；`&ensp;` → 半角宽空格；
    /// `&nbsp;` → 不换行空格。数字实体忠实解码（`&#8195;` → U+2003 EM SPACE）。
    static let named: [String: String] = [
        "emsp": "\u{3000}", "ensp": "\u{2002}", "thinsp": "\u{2009}", "nbsp": "\u{00A0}",
        "amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'",
        "ldquo": "\u{201C}", "rdquo": "\u{201D}", "lsquo": "\u{2018}", "rsquo": "\u{2019}",
        "hellip": "\u{2026}", "mdash": "\u{2014}", "ndash": "\u{2013}", "middot": "\u{00B7}",
        "times": "×", "divide": "÷", "copy": "©", "reg": "®", "deg": "°",
        "laquo": "«", "raquo": "»", "sect": "§", "para": "¶", "plusmn": "±",
        "cent": "¢", "pound": "£", "yen": "¥", "bull": "\u{2022}", "dagger": "\u{2020}",
        "permil": "\u{2030}", "larr": "\u{2190}", "rarr": "\u{2192}", "uarr": "\u{2191}", "darr": "\u{2193}",
        "minus": "−", "lowast": "∗", "sdot": "⋅", "lceil": "⌈", "rceil": "⌉",
        "lfloor": "⌊", "rfloor": "⌋", "isin": "∈", "ne": "≠", "le": "≤", "ge": "≥",
        "alpha": "α", "beta": "β", "gamma": "γ", "delta": "δ", "pi": "π", "sigma": "σ", "omega": "ω",
        "infin": "∞", "asymp": "≈", "equiv": "≡", "sum": "∑", "prod": "∏", "radic": "√",
        "lrm": "\u{200E}", "rlm": "\u{200F}", "zwnj": "\u{200C}", "zwj": "\u{200D}",
        "lre": "\u{202A}", "rle": "\u{202B}", "pdf": "\u{202C}", "lro": "\u{202D}", "rlo": "\u{202E}",
        "lri": "\u{2066}", "rli": "\u{2067}", "fsi": "\u{2068}", "pdi": "\u{2069}",
        "zerowidthspace": "\u{200B}", "nobreak": "\u{2060}", "shy": "\u{00AD}", "sol": "/",
    ]

    /// 实体语法：`&emsp;` / `&#8195;` / `&#x2003;` / `&#X2003;`（1–31 字母命名上限即 HTML 规范长度）。
    private static let pattern = "&(?:#[xX][0-9A-Fa-f]+|#[0-9]+|[a-zA-Z][a-zA-Z0-9]{1,31});"
    private static let regex = try? NSRegularExpression(pattern: pattern)

    /// 单遍解码。只扫描一次、逐个匹配替换，不做任何第二轮处理。
    static func decode(_ text: String) -> String {
        guard text.contains("&"), let regex else { return text }
        let ns = text as NSString
        var result = ""
        var cursor = 0
        for match in regex.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            if match.range.location > cursor {
                result += ns.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
            }
            result += replacement(for: ns.substring(with: match.range))
            cursor = match.range.location + match.range.length
        }
        if cursor < ns.length {
            result += ns.substring(from: cursor)
        }
        return result
    }

    /// 快速判断文本里是否还有「未解码的实体源码」。
    /// 用于旧缓存兜底：已正确解码的正文不含实体，零成本跳过；
    /// 不含 `&` 的普通中文（绝大多数正文）直接短路返回。
    static func containsKnownEntity(_ text: String) -> Bool {
        guard text.contains("&"), let regex else { return false }
        return regex.firstMatch(in: text, range: NSRange(location: 0, length: (text as NSString).length)) != nil
    }

    private static func replacement(for entity: String) -> String {
        // 数字实体：&#8195; / &#x2003;。超出 Unicode 标量范围的写法原样保留。
        if entity.hasPrefix("&#") {
            let isHex = entity.hasPrefix("&#x") || entity.hasPrefix("&#X")
            let digits = String(entity.dropFirst(isHex ? 3 : 2).dropLast())
            if let code = UInt32(digits, radix: isHex ? 16 : 10),
               code > 0, code < 0xD800 || code > 0xDFFF,
               let scalar = Unicode.Scalar(code) {
                return String(Character(scalar))
            }
            return entity
        }
        let name = String(entity.dropFirst().dropLast()).lowercased()
        return named[name] ?? entity
    }
}
