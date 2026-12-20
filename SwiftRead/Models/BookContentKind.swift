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
        case .declaredAudio: return "书源声明"
        case .ruleComic: return "规则识别"
        case .ruleNovel: return "规则识别"
        case .insufficient: return "无法判断"
        }
    }
}

/// 书源原始 `bookSourceType` 的声明分类。
///
/// 只描述书源自己写了什么，不包含任何规则推断或用户选择。
enum BookSourceDeclaredContentKind: String, Codable, Sendable {
    case unspecified
    case text
    case audio
    case image
    case unsupported
}

/// 书源声明层：保存原始字段是否存在以及它的原始值。
///
/// `rawType == nil` 表示书源没有声明 `bookSourceType`，与显式声明 `0`（文本）
/// 严格区分。该层永远不会被规则推断结果改写。
struct BookSourceContentDeclaration: Codable, Equatable, Sendable {
    let rawType: Int?

    static let unspecified = BookSourceContentDeclaration(rawType: nil)

    var kind: BookSourceDeclaredContentKind {
        guard let rawType else { return .unspecified }
        switch rawType {
        case 0: return .text
        case 1: return .audio
        case 2: return .image
        default: return .unsupported
        }
    }
}

/// 运行时规则推断层：只描述静态规则特征，不冒充书源声明。
struct BookSourceRuntimeInference: Codable, Equatable, Sendable {
    var inferredKind: BookContentKind
    var comicScore: Double
    var novelScore: Double
    var comicSignals: [String]
    var novelSignals: [String]

    static let none = BookSourceRuntimeInference(inferredKind: .unknown,
                                                  comicScore: 0,
                                                  novelScore: 0,
                                                  comicSignals: [],
                                                  novelSignals: [])

    var signals: [String] {
        Array((comicSignals + novelSignals).prefix(6))
    }

    /// 足以推翻 `bookSourceType == 0` 文本声明的强漫画证据。
    var hasStrongComicEvidence: Bool {
        comicScore >= 3.0 && comicScore > novelScore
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

/// 三层类型信息的统一解析器。
///
/// 优先级：手动覆盖 → 书源声明 → 运行时规则推断。
/// 文本声明允许被足够强的漫画规则纠正（兼容大量把漫画源声明成 0 的书源），
/// 但声明层和推断层本身始终分开保存，解析器只负责合成最终业务类型。
enum BookContentKindResolver {
    static func resolve(declaration: BookSourceContentDeclaration,
                        inference: BookSourceRuntimeInference,
                        override: BookContentKindOverride = .auto) -> BookContentKindResult {
        if let manual = override.kind {
            return BookContentKindResult(kind: manual,
                                         evidence: .manual,
                                         signals: [])
        }

        switch declaration.kind {
        case .image:
            return BookContentKindResult(kind: .comic,
                                         evidence: .declaredImage,
                                         signals: ["bookSourceType=2"])
        case .audio, .unsupported:
            let raw = declaration.rawType.map(String.init) ?? "unknown"
            return BookContentKindResult(kind: .unknown,
                                         evidence: .declaredAudio,
                                         signals: ["bookSourceType=\(raw)"])
        case .text:
            if inference.hasStrongComicEvidence {
                return BookContentKindResult(kind: .comic,
                                             evidence: .ruleComic,
                                             signals: inference.comicSignals)
            }
            return BookContentKindResult(
                kind: .novel,
                evidence: .ruleNovel,
                signals: inference.novelSignals.isEmpty
                    ? ["bookSourceType=0"]
                    : inference.novelSignals)
        case .unspecified:
            switch inference.inferredKind {
            case .comic:
                return BookContentKindResult(kind: .comic,
                                             evidence: .ruleComic,
                                             signals: inference.comicSignals)
            case .novel:
                return BookContentKindResult(kind: .novel,
                                             evidence: .ruleNovel,
                                             signals: inference.novelSignals)
            case .unknown:
                return BookContentKindResult(kind: .unknown,
                                             evidence: .insufficient,
                                             signals: inference.signals)
            }
        }
    }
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
