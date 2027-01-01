import Foundation

/// 漫画章节正文：一组有序图片，**不是文本**。
///
/// 与小说正文的分工必须彻底：
/// - 小说：`RemoteChapterContent.text` 交给排版引擎分页；
/// - 漫画：`imageURLs` 交给漫画阅读器逐张渲染。
///
/// 两者绝不互相转换。把 `<img>` HTML 塞进正文字符串会让排版引擎把图片地址当段落文字
/// 显示出来，既不能看图，也会污染缓存与全文搜索。
struct ComicChapterContent: Codable, Hashable, Sendable {
    /// 章节清单缓存格式版本。
    ///
    /// 解析规则修复后，旧清单里可能仍留着上一版产出的坏图片地址；版本不匹配时
    /// 直接让清单失效并重新请求章节页，避免修复只对新章节生效。
    static let currentSchemaVersion = 2

    /// 书源 URL（不是 UUID）：书源重装后 ID 会变，URL 才是稳定身份。
    var sourceId: String
    /// 漫画 ID（站点 `/comic/{id}` 里的数字）。
    var comicId: String
    /// 章节 ID（站点 `/view/{id}.html` 里的数字）。
    var chapterId: String
    var chapterName: String
    /// 有序图片地址，已补全协议、已过滤占位图、已去重。
    var imageURLs: [String]
    /// 每张图在规则里声明的附加请求头（`url,{"headers":...}`），键是图片地址。
    ///
    /// 可选是为了兼容旧缓存文件：旧数据没有这个字段时仍能正常解码。
    var imageHeaders: [String: [String: String]]?
    var fetchTime: Date
    /// 受限于 VIP / 阅币而未解锁时为 true。
    var isLocked: Bool
    /// 站点给出的受限说明（仅 isLocked 时有值）。
    var lockedNotice: String?
    /// 缓存格式版本；旧版本清单没有该字段，读取时视为过期。
    var schemaVersion: Int?

    var totalImages: Int { imageURLs.count }

    /// 没有任何可显示图片（含受限章节）。
    var isEmpty: Bool { imageURLs.isEmpty }

    init(sourceId: String,
         comicId: String,
         chapterId: String,
         chapterName: String,
         imageURLs: [String],
         imageHeaders: [String: [String: String]]? = nil,
         fetchTime: Date = Date(),
         isLocked: Bool = false,
         lockedNotice: String? = nil,
         schemaVersion: Int = ComicChapterContent.currentSchemaVersion) {
        self.sourceId = sourceId
        self.comicId = comicId
        self.chapterId = chapterId
        self.chapterName = chapterName
        self.imageURLs = imageURLs
        self.imageHeaders = imageHeaders
        self.fetchTime = fetchTime
        self.isLocked = isLocked
        self.lockedNotice = lockedNotice
        self.schemaVersion = schemaVersion
    }
}

/// 漫画正文取数失败的具体原因。
///
/// 每一种都必须能单独提示：把「章节已失效」「VIP 受限」「网络超时」混成一句
/// 「解析失败」，用户既不知道能不能重试，也不知道该去登录还是换源。
enum ComicContentError: LocalizedError, Equatable {
    /// 漫画 ID 提取失败（详情地址不是 `/comic/{id}` 形态）。
    case missingComicId
    /// 章节 ID 提取失败（章节地址里没有 `/view/{id}`）。
    case missingChapterId
    /// 图片接口请求失败（含 HTTP 错误、超时）。
    case requestFailed(String)
    /// 图片接口返回的不是合法 JSON。
    case invalidResponse
    /// JSON 合法但没有图片（站点结构变化或章节被清空）。
    case emptyImageList
    /// VIP / 阅币章节：有试看图但不完整。
    case locked(notice: String)
    /// 章节不存在（站点返回空 data）。
    case chapterNotFound

    var errorDescription: String? {
        switch self {
        case .missingComicId:
            return "无法从书籍地址识别漫画 ID，该章节可能已失效。"
        case .missingChapterId:
            return "无法从章节地址识别章节 ID，请返回目录换一章。"
        case .requestFailed(let detail):
            return "图片接口请求失败：\(detail)"
        case .invalidResponse:
            return "图片接口返回的内容无法解析，站点接口可能已调整。"
        case .emptyImageList:
            return "本章没有取到任何图片，可能章节已失效。"
        case .locked(let notice):
            return notice
        case .chapterNotFound:
            return "站点没有这一章的内容，可能已被删除。"
        }
    }

    /// 是否值得重试：网络类失败可重试，ID 解析失败与空列表重试也没用。
    var isRetryable: Bool {
        switch self {
        case .requestFailed: return true
        default: return false
        }
    }
}

/// 漫画章节图片解析结果：正文 + 失败原因二选一。
struct ComicContentResult {
    var content: ComicChapterContent?
    var error: ComicContentError?
}
