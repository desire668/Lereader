import Foundation

/// 书源的应用内部业务类型。
///
/// 与阅读 3.0 的 `bookSourceType` **严格分离**：后者是书源文件里的原始声明，
/// 必须原样保留（松子漫画就声明为 0，但实际是漫画源）；这里表达的是
/// 「闲阅应该用哪条链路处理这本书」。
///
/// 之所以需要独立类型：`bookSourceType` 只能区分文本 / 音频 / 图片，
/// 大量漫画源（含松子漫画）把它写成 0，仅靠该字段会把漫画送进小说排版引擎，
/// 表现为「目录拿不到、正文是一堆 `<img>` 当文本显示」。
enum BookContentKind: String, Codable, CaseIterable, Sendable {
    /// 小说：正文是连续文本，走 `RemoteBookDocument` + 小说阅读器。
    case novel
    /// 漫画：正文是有序图片列表，走 `ComicContentService` + 漫画阅读器。
    case comic
    /// 无法确定：不做任何猜测，交由调用方按兼容路径处理并提示用户。
    case unknown

    var title: String {
        switch self {
        case .novel: return "小说"
        case .comic: return "漫画"
        case .unknown: return "未识别"
        }
    }
}

/// 类型识别依据：说明「为什么判成这个类型」，便于排查与展示。
enum BookContentKindEvidence: String, Codable, Sendable {
    /// 用户手动指定（最高优先级）。
    case manual
    /// 书源用 `bookSourceType == 2` 明确声明为图片源。
    case declaredImage
    /// 书源用 `bookSourceType == 1` 声明为音频源（无阅读链路）。
    case declaredAudio
    /// 规则特征综合判定为漫画。
    case ruleComic
    /// 规则特征综合判定为小说。
    case ruleNovel
    /// 没有足够信息。
    case insufficient

    var title: String {
        switch self {
        case .manual: return "手动指定"
        case .declaredImage: return "书源声明"
        case .declaredAudio: return "音频源"
        case .ruleComic: return "规则识别"
        case .ruleNovel: return "规则识别"
        case .insufficient: return "无法判断"
        }
    }
}

/// 一次类型识别的完整结果。
struct BookContentKindResult: Codable, Equatable, Sendable {
    var kind: BookContentKind
    var evidence: BookContentKindEvidence
    /// 识别时命中的特征（最多留几条，用于诊断；不参与业务逻辑）。
    var signals: [String]

    static let unknown = BookContentKindResult(kind: .unknown,
                                               evidence: .insufficient,
                                               signals: [])
}

/// 用户对书源类型的手动覆盖。
///
/// 单独存一份而不是改写 `BookSource.type`：原始字段必须保持书源文件里的值，
/// 否则导出 / 同步回阅读 3.0 时数据就变了。
enum BookContentKindOverride: String, Codable, CaseIterable, Sendable {
    /// 跟随自动识别（默认）。
    case auto
    case novel
    case comic

    var title: String {
        switch self {
        case .auto: return "自动识别"
        case .novel: return "小说"
        case .comic: return "漫画"
        }
    }

    /// 手动指定对应的业务类型；`auto` 没有固定类型。
    var kind: BookContentKind? {
        switch self {
        case .auto: return nil
        case .novel: return .novel
        case .comic: return .comic
        }
    }
}
