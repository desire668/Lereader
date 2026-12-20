import CoreFoundation
import Foundation

/// 一次完整识别的三层结果：原始声明、规则推断、最终解析。
///
/// 缓存与持久化都以这份分层结果为准，避免把规则推断写回声明字段。
struct BookSourceContentKindResolution: Equatable, Sendable {
    let declaration: BookSourceContentDeclaration
    let inference: BookSourceRuntimeInference
    let result: BookContentKindResult
}

/// 书源类型识别器：静态分析规则结构，判定该用小说还是漫画链路。
///
/// 设计原则（按重要性排序）：
///
/// 1. **只看规则结构，不执行任何书源脚本**。识别发生在导入时，若为了判定类型
///    就去跑 `@js:` / 加载 WKWebView，导入会被拖慢甚至卡死，还会引入安全风险。
/// 2. **多信号加权，不做单点判定**。名称含「漫画」、域名含 comic、正文有一个
///    `<img>`、封面是图片 —— 这些单独都不足以定性，只能作为辅助分。
/// 3. **宁可 unknown 也不猜**。信息不足时返回 `unknown`，由调用方按兼容路径处理，
///    绝不默认当成小说（那正是松子漫画被误判的原因）。
enum BookContentKindDetector {

    // MARK: - 进程级缓存

    /// 识别结果缓存：书源地址 → (规则指纹, 结果)。
    ///
    /// `detect` 要反序列化 `rawJSON` 并做多轮规则字符串分析，单源约 1.2 ms。
    /// 而 `supportsDiscovery` / `canSearchAny` 这些属性会被发现页、搜索范围、
    /// 书源仓库的 filter 反复访问 —— 一次切页就是几十上百次调用，
    /// 实测 201 个书源全量识别一次 250 ms，切页肉眼可见卡顿。
    ///
    /// 用 `NSLock` 保护：这些属性不是 @MainActor 隔离的（书源仓库、后台补全
    /// 都可能调用），必须保证线程安全。
    private static let cacheLock = NSLock()
    private nonisolated(unsafe) static var cache: [String: (fingerprint: Int, resolution: BookSourceContentKindResolution)] = [:]

    /// 带缓存的识别：规则没变就复用上次结果。
    ///
    /// 所有非 @MainActor 的调用点（`supportsDiscovery`、`canSearch*`）
    /// 都应该走这里，避免在渲染路径上重复识别。
    static func detectCached(_ source: BookSource) -> BookContentKindResult {
        inspectCached(source).result
    }

    /// 带缓存的三层识别结果。
    static func inspectCached(_ source: BookSource) -> BookSourceContentKindResolution {
        let key = source.sourceURL.lowercased()
        let fingerprint = Self.fingerprint(source)

        cacheLock.lock()
        if let hit = cache[key], hit.fingerprint == fingerprint {
            cacheLock.unlock()
            return hit.resolution
        }
        cacheLock.unlock()

        // 识别本身不持锁：它可能耗时，持锁会把并发调用串行化。
        let resolution = inspect(source)

        cacheLock.lock()
        cache[key] = (fingerprint, resolution)
        cacheLock.unlock()
        return resolution
    }

    /// 清空缓存（书源被删除或整体替换时调用）。
    static func clearCache() {
        cacheLock.lock()
        cache.removeAll()
        cacheLock.unlock()
    }

    /// 规则指纹：判断书源是否变过，用于决定缓存是否失效。
    ///
    /// 必须同时包含 `type` 和 rawJSON 的采样：`BookSource.type` 是从 rawJSON
    /// 解析出来的独立字段，构造后可能被单独修改（编辑书源、测试代码），
    /// 只哈希 rawJSON 会命中过期缓存，把「type=2」的旧结果套到「type=0」上。
    ///
    /// rawJSON 只取「长度 + 首尾采样」而不是全量哈希：这些书源合计近 6 MB，
    /// 全量哈希在每帧几十次调用下不可忽略。覆盖导入必然改变长度或首尾，
    /// 碰撞概率可忽略。
    private static func fingerprint(_ source: BookSource) -> Int {
        let data = source.rawJSON
        let count = data.count
        var hasher = Hasher()
        hasher.combine(source.type)
        hasher.combine(count)
        guard count > 0 else { return hasher.finalize() }
        let headCount = min(64, count)
        let tailStart = max(0, count - 64)
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            for i in 0..<headCount { hasher.combine(base[i]) }
            for i in tailStart..<count { hasher.combine(base[i]) }
        }
        return hasher.finalize()
    }

    /// 识别一本书源的内容类型。
    ///
    /// 优先级（对应任务约定的四层）：
    /// 1. 用户手动指定 —— 在 `BookSourceContentKindStore` 层处理，这里不参与；
    /// 2. `bookSourceType` 的**明确声明**：2 → comic；1 / 其他 → unknown（无阅读链路）；
    /// 3. 规则特征综合判断 —— 只有**强漫画证据**才能推翻 `type == 0` 的文本声明；
    /// 4. 无声明（缺少 `bookSourceType`）且规则判断不出 → unknown。
    ///
    /// 关键点：`type == 0` 是书源自己的声明，属于「可靠的类型声明」，
    /// 不能无视它。若要求「必须有明确文本特征才算小说」，绝大多数正常书源
    /// （规则简单、只有 `bookList` + `content@text`）都会被判成 unknown，
    /// 整个搜索与发现链路会一起失效 —— 这本身就是另一种误判。
    static func detect(_ source: BookSource) -> BookContentKindResult {
        inspect(source).result
    }

    /// 分层读取声明与规则推断，再由统一解析器合成最终类型。
    static func inspect(_ source: BookSource) -> BookSourceContentKindResolution {
        let declaration = declaration(for: source)
        let inference = inferRuntime(source)
        let result = BookContentKindResolver.resolve(declaration: declaration,
                                                     inference: inference)
        return BookSourceContentKindResolution(declaration: declaration,
                                               inference: inference,
                                               result: result)
    }

    /// 从原始 JSON 判断 `bookSourceType` 是否真实存在。
    ///
    /// `BookSource.type` 为了兼容旧调用点会在字段缺失时填 0，因此不能反过来
    /// 把 0 当成显式声明。原始 JSON 完整保留，缺失字段必须还原为 `.unspecified`。
    static func declaration(for source: BookSource) -> BookSourceContentDeclaration {
        let object = source.jsonObject
        if let raw = object["bookSourceType"], !(raw is NSNull) {
            let declaredType: Int
            if let number = raw as? NSNumber,
               CFGetTypeID(number) != CFBooleanGetTypeID() {
                declaredType = number.intValue
            } else if let text = raw as? String,
                      let value = Int(text.trimmingCharacters(in: .whitespacesAndNewlines)) {
                declaredType = value
            } else {
                return .unspecified
            }
            // `BookSource.type` 是公开的当前配置字段，允许用户编辑流程显式修改。
            // rawJSON 仍保持原样；只有类型字段与原始值不一致时才采用当前配置。
            return BookSourceContentDeclaration(rawType:
                source.type == declaredType ? declaredType : source.type)
        }
        // 兼容旧数据或测试中直接构造的 BookSource：非 0 的展平字段仍视为显式声明。
        if source.type != 0 {
            return BookSourceContentDeclaration(rawType: source.type)
        }
        return .unspecified
    }

    // MARK: - 规则特征分析

    /// 从规则结构里提取特征并打分。
    ///
    /// 这里只产出「运行时规则推断层」，不读取也不修改书源声明。
    static func inferRuntime(_ source: BookSource) -> BookSourceRuntimeInference {
        var comicScore = 0.0
        var novelScore = 0.0
        var comicSignals: [String] = []
        var novelSignals: [String] = []

        func comic(_ weight: Double, _ signal: String) {
            comicScore += weight
            if comicSignals.count < 6 { comicSignals.append(signal) }
        }
        func novel(_ weight: Double, _ signal: String) {
            novelScore += weight
            if novelSignals.count < 6 { novelSignals.append(signal) }
        }

        let content = source.ruleDictionary("ruleContent")
        let toc = source.ruleDictionary("ruleToc")
        let search = source.ruleDictionary("ruleSearch")
        let explore = source.ruleDictionary("ruleExplore")
        let contentRule = content["content"] ?? ""

        // ---- 正文规则：最强的信号来源 ----

        if !contentRule.isEmpty {
            let analysis = RuleScriptAnalyzer.analyze(contentRule)
            if analysis.producesImageTags {
                comic(4.0, "正文规则生成 <img> 标签")
            }
            if analysis.hasImageArrayPath {
                comic(2.5, "正文规则读取图片数组字段")
            }
            if analysis.imageTagCount >= 2 {
                comic(1.5, "正文规则含 \(analysis.imageTagCount) 处图片标签")
            }
            // 选择器直指图片容器并取整段 HTML / src：典型漫画正文写法
            // （`#chapter-img@html`、`img.page@src`）。
            if analysis.selectsImageContainer {
                comic(3.5, "正文规则选择器指向图片容器")
            }
            if analysis.selectsTextNodes {
                novel(3.0, "正文规则提取文本节点")
            }
            if analysis.hasTextContentPath {
                novel(2.0, "正文规则读取文本字段")
            }
            // 正文规则整体是「单值文本」形态：没有数组遍历、没有 img，
            // 且选择器指向正文容器 —— 小说特征。
            if analysis.isSingleTextSelector {
                novel(1.5, "正文规则为单一文本选择器")
            }
        }

        // ---- 目录规则：JS 生成章节 + 图片章节 ----

        let tocRule = toc["chapterList"] ?? ""
        if !tocRule.isEmpty {
            let analysis = RuleScriptAnalyzer.analyze(tocRule)
            // 目录里出现图片地址字段，通常意味着章节就是图片页。
            if analysis.hasImageArrayPath {
                comic(2.0, "目录规则读取图片数组")
            }
        }

        // ---- 列表规则：漫画卡片选择器（弱信号）----

        for (name, rule) in [("搜索", search), ("发现", explore)] {
            let bookList = rule["bookList"] ?? ""
            guard !bookList.isEmpty else { continue }
            if RuleScriptAnalyzer.looksLikeComicCard(bookList) {
                comic(0.8, "\(name)列表使用漫画卡片选择器")
            }
            // 列表项取封面但没有任何文字字段，是漫画站的典型结构（弱信号）。
            let hasTextField = ["name", "author", "intro", "kind", "lastChapter"]
                .contains { !(rule[$0] ?? "").isEmpty }
            let hasCover = !(rule["coverUrl"] ?? "").isEmpty
            if hasCover && !hasTextField {
                comic(0.6, "\(name)列表只有封面没有文字字段")
            }
        }

        // ---- bookUrlPattern：作品详情路径（很弱的辅助信号）----

        let pattern = source.string("bookUrlPattern")
        if !pattern.isEmpty, RuleScriptAnalyzer.looksLikeComicDetailPath(pattern) {
            comic(0.5, "详情地址形如漫画作品页")
        }

        let inferredKind: BookContentKind
        if comicScore > 0 || novelScore > 0 {
            if comicScore >= novelScore + 1.0 {
                inferredKind = .comic
            } else if novelScore >= comicScore + 1.0 {
                inferredKind = .novel
            } else {
                inferredKind = .unknown
            }
        } else {
            inferredKind = .unknown
        }
        return BookSourceRuntimeInference(inferredKind: inferredKind,
                                          comicScore: comicScore,
                                          novelScore: novelScore,
                                          comicSignals: comicSignals,
                                          novelSignals: novelSignals)
    }

    /// 兼容旧调用点：按指定的声明层合成结果。
    static func detectByRules(_ source: BookSource,
                              declaredNovel: Bool = true) -> BookContentKindResult {
        let declaration = declaredNovel
            ? BookSourceContentDeclaration(rawType: 0)
            : BookSourceContentDeclaration.unspecified
        return BookContentKindResolver.resolve(declaration: declaration,
                                               inference: inferRuntime(source))
    }
}

// MARK: - 规则脚本静态分析

/// 对单条规则文本做静态结构分析。
///
/// 只做词法 / 结构识别，**绝不执行脚本**：
/// - 判断是否含 `<img>` 生成逻辑；
/// - 判断是否读取 `images` / `pics` / `pages` 这类图片数组字段；
/// - 判断是否遍历数组（`for` / `forEach` / `map` / `[*]`）；
/// - 判断是否提取文本节点（`@text` / `.text()` / `ownText`）。
///
/// 关键词匹配只在**规则表达式的语法位置**上做，不做全文 contains，
/// 避免把注释、字符串常量里的词当成特征。
enum RuleScriptAnalyzer {

    struct Analysis {
        /// 规则会生成 `<img>` 标签（拼接字符串或直接写入）。
        var producesImageTags = false
        /// 规则读取图片数组字段（`chapter.images`、`pics`、`pages` 等）。
        var hasImageArrayPath = false
        /// 规则里出现的 `<img` 片段数量。
        var imageTagCount = 0
        /// 规则提取文本节点。
        var selectsTextNodes = false
        /// 规则读取文本字段（`content` / `text` / `body` 等）。
        var hasTextContentPath = false
        /// 规则是单一文本选择器（不含脚本、不含数组）。
        var isSingleTextSelector = false
        /// 选择器直指图片容器（`#chapter-img@html`、`img.page@src`）。
        var selectsImageContainer = false
    }

    /// 图片数组字段名：这些字段出现通常意味着「一组图片地址」。
    private static let imageArrayFields = [
        "images", "imageList", "pics", "picList", "pages", "pageList",
        "imgList", "imageUrls", "imgUrls", "photos", "shots"
    ]

    /// 文本字段名：小说正文常见的字段。
    private static let textContentFields = [
        "content", "text", "body", "chapterContent", "txt", "article"
    ]

    static func analyze(_ rule: String) -> Analysis {
        var result = Analysis()
        let trimmed = rule.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return result }

        // 是否脚本规则（`@js:` / `<js>`）：脚本与选择器的分析方式不同。
        let lower = trimmed.lowercased()
        let isScript = lower.hasPrefix("@js:") || lower.contains("<js>")

        // --- 图片标签 ---
        // 统计 `<img` 出现次数（脚本里拼 HTML 字符串是最典型的漫画正文写法）。
        result.imageTagCount = countOccurrences(of: "<img", in: trimmed)
        // 出现 `<img` 且伴随属性拼接（`src=`），说明是「生成图片标签」而不是偶然提及。
        if result.imageTagCount > 0 && trimmed.contains("src=") {
            result.producesImageTags = true
        }
        // 「处理已有图片」不等于「生成图片」：
        // 一个阅读的正文是图文混排文章，规则里只是把 `<img src="a?x">` 正则替换成
        // `<img src="a">`（清洗参数），本质仍是文本正文。
        // 识别信号：替换 / 正则处理（`replace`、`/g`、`[^>]*`）而不是「循环拼接」。
        if result.producesImageTags, looksLikeImageCleanup(trimmed) {
            result.producesImageTags = false
        }

        // --- 图片数组字段 ---
        // 在标识符边界上匹配：`chapter.images` / `j.images` / `$.data.pics` /
        // `images[*]`。要求前后不是字母数字，避免 `imagesTotal` 这类误命中。
        for field in imageArrayFields {
            if containsIdentifier(field, in: trimmed) {
                result.hasImageArrayPath = true
                break
            }
        }

        // --- 文本节点 / 文本字段 ---
        if trimmed.contains("@text") || trimmed.contains(".text()")
            || trimmed.contains("ownText") || trimmed.contains("@html") {
            result.selectsTextNodes = true
        }
        // 文本字段只在「脚本读取对象属性」的位置判断：`.content` / `.text` /
        // `["content"]`，避免把选择器里的 `content` 类名当字段。
        if isScript {
            for field in textContentFields where containsPropertyAccess(field, in: trimmed) {
                result.hasTextContentPath = true
                break
            }
        }

        // --- 图片容器选择器 ---
        // 非脚本规则里出现「选择器 + @html / @src」且选择器带图片语义，
        // 是 HTML 漫画源最典型的正文写法（`#chapter-img@html`、`img.page@src`）。
        //
        // 关键词必须足够「像图片」：`page` 这类词太宽泛 ——
        // 经致文学的正文规则是 `class.page-content@html`（纯文本容器），
        // 用 `page` 会把它误判成漫画。
        if !isScript {
            let lower = trimmed.lowercased()
            let imageSemantic = ["img", "image", "pic", "photo", "comic", "manga"]
                .contains { lower.contains($0) }
            let takesImageOutput = lower.contains("@html") || lower.contains("@src")
            if imageSemantic && takesImageOutput {
                result.selectsImageContainer = true
            }
        }

        // --- 单一文本选择器 ---
        // 不是脚本、不含数组遍历、不含 img，且是 CSS / XPath 选择器形态。
        // 注意排除「已判定为图片容器」的情况：`#chapter-img@html` 也长得像
        // 普通选择器，但它取的是图片容器的 HTML，不是文本。
        if !isScript,
           !result.selectsImageContainer,
           result.imageTagCount == 0,
           !trimmed.contains("[*]"),
           isSelectorLike(trimmed) {
            result.isSingleTextSelector = true
        }

        return result
    }

    /// 列表规则是否像「漫画卡片」：选择器里含 comic / manga / cartoon 等词。
    ///
    /// 只作为弱信号使用：小说站也可能用 `.comic-list` 这类类名。
    static func looksLikeComicCard(_ bookList: String) -> Bool {
        let lower = bookList.lowercased()
        let keywords = ["comic", "manga", "cartoon", "manhua", "manhwa"]
        // 必须在选择器标识符里出现，而不是任意位置：要求前面是 `.` `#` 或 `[`。
        for keyword in keywords {
            for prefix in [".", "#", "[class", "[id"] {
                if lower.contains(prefix + keyword) { return true }
            }
        }
        return false
    }

    /// 详情地址是否形如漫画作品页：`/comic/123`、`/manga/xxx`、`/book/123`。
    ///
    /// 只作为极弱信号（0.5 分），单独不足以定性。
    static func looksLikeComicDetailPath(_ pattern: String) -> Bool {
        let lower = pattern.lowercased()
        let keywords = ["/comic/", "/manga/", "/cartoon/", "/manhua/"]
        return keywords.contains { lower.contains($0) }
    }

    // MARK: - 词法辅助

    /// 规则里的 `<img>` 是否只是「清洗 / 改写已有图片」而不是「生成图片列表」。
    ///
    /// 判据（同时满足才算清洗）：
    /// - 出现替换调用（`.replace(`）或正则字面量（`/g`、`[^>]*`）；
    /// - **没有**循环拼接（`for (`、`.map(`、`.forEach(`、`.push(`）。
    ///
    /// 漫画正文几乎必然有循环 / map 去遍历图片数组；
    /// 图文混排的文章源通常只是对已有 HTML 做一次 replace。
    static func looksLikeImageCleanup(_ text: String) -> Bool {
        let hasReplace = text.contains(".replace(") || text.contains(".replaceAll(")
        let hasRegex = text.contains("/g,") || text.contains("/g)") || text.contains("[^>]*")
        let hasLoop = text.contains("for (") || text.contains("for(")
            || text.contains(".map(") || text.contains(".forEach(")
            || text.contains(".push(")
        return (hasReplace || hasRegex) && !hasLoop
    }

    private static func countOccurrences(of needle: String, in text: String) -> Int {
        guard !needle.isEmpty else { return 0 }
        var count = 0
        var searchRange = text.startIndex..<text.endIndex
        while let found = text.range(of: needle, options: .caseInsensitive, range: searchRange) {
            count += 1
            searchRange = found.upperBound..<text.endIndex
        }
        return count
    }

    /// 是否以「标识符」形态出现（前后不是字母数字下划线）。
    ///
    /// 用原生 `range(of:)` 定位，而不是「把整串转成字符数组后逐位比较」：
    /// 后者是 O(n·m) 且每步都新建数组，单条规则字符串几千字符、每个书源
    /// 又要查十几个字段，实测单源 2 ms 全耗在这里（书架渲染会明显掉帧）。
    private static func containsIdentifier(_ identifier: String, in text: String) -> Bool {
        guard !identifier.isEmpty, text.count >= identifier.count else { return false }
        var searchStart = text.startIndex
        while let found = text.range(of: identifier,
                                     options: .caseInsensitive,
                                     range: searchStart..<text.endIndex) {
            let before = found.lowerBound > text.startIndex
                ? text[text.index(before: found.lowerBound)]
                : " "
            let after = found.upperBound < text.endIndex
                ? text[found.upperBound]
                : " "
            if !isWordCharacter(before) && !isWordCharacter(after) { return true }
            searchStart = found.upperBound
            if searchStart >= text.endIndex { break }
        }
        return false
    }

    private static func isWordCharacter(_ c: Character) -> Bool {
        c.isLetter || c.isNumber || c == "_"
    }

    /// 是否以「属性访问」形态出现：`.field` 或 `["field"]` 或 `['field']`。
    private static func containsPropertyAccess(_ field: String, in text: String) -> Bool {
        if text.contains("." + field) { return true }
        if text.contains("\"\(field)\"") || text.contains("'\(field)'") { return true }
        return false
    }

    /// 粗判是否是 CSS / XPath 选择器（而不是脚本文本）。
    private static func isSelectorLike(_ text: String) -> Bool {
        // 含 JS 语句特征就不是选择器。
        let scriptMarkers = ["var ", "let ", "function", "return", "=>", ";", "{}"]
        if scriptMarkers.contains(where: { text.contains($0) }) { return false }
        // 选择器常见特征：@ 属性、# id、. class、/ 路径、[] 属性、> 子元素。
        let selectorMarkers = ["@", "#", ".", "/", "[", ">"]
        return selectorMarkers.contains { text.contains($0) }
    }
}
