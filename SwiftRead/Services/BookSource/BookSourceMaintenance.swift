import Foundation

/// 导入时对重复书源的处理方式。
///
/// 默认跳过，避免用户重复导入一份合集就把已有配置冲掉；
/// 覆盖只替换书源定义本身，不改变书架里的远程书籍与阅读进度。
enum BookSourceDuplicatePolicy: String, CaseIterable, Identifiable {
    case skip
    case overwrite

    var id: String { rawValue }

    var title: String {
        switch self {
        case .skip: return "跳过重复"
        case .overwrite: return "覆盖已有"
        }
    }

    var detail: String {
        switch self {
        case .skip: return "保留本地已有的同名 / 同址书源，只新增不存在的条目。"
        case .overwrite: return "用新导入的规则替换旧书源定义；书源标识、启用状态和书架书籍保持不变。"
        }
    }
}

/// 一次导入的落库结果。失败条目不落库，但必须能被统计到。
struct BookSourceImportOutcome: Equatable {
    var added = 0
    var replaced = 0
    var skipped = 0
    var invalid = 0

    var summary: String {
        var parts: [String] = []
        if added > 0 { parts.append("新增 \(added)") }
        if replaced > 0 { parts.append("覆盖 \(replaced)") }
        if skipped > 0 { parts.append("跳过重复 \(skipped)") }
        if invalid > 0 { parts.append("无法解析 \(invalid)") }
        return parts.isEmpty ? "没有可导入的书源。" : parts.joined(separator: "，") + "。"
    }

    var didChange: Bool { added > 0 || replaced > 0 }
}

/// 书源能力概览。只读本地 JSON，不发网络请求，所以打开详情页不会打站点。
struct BookSourceCapabilities: Equatable {
    var hasExplore = false
    var hasSearch = false
    var hasBookInfo = false
    var hasToc = false
    var hasContent = false

    /// 搜索是否真正可用：要么写了 searchUrl，要么写了 ruleSearch.bookList。
    var canSearch: Bool { hasSearch }
}

/// 导入计划：把解析结果按去重键分成「新增 / 重复」两组。
struct BookSourceImportPlan {
    var fresh: [BookSource] = []
    var duplicates: [BookSource] = []

    var candidateCount: Int { fresh.count + duplicates.count }
}

enum BookSourceMaintenance {

    // MARK: - 去重键

    static func key(url: String, name: String) -> String {
        let trimmedURL = url.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !trimmedURL.isEmpty { return "url:" + trimmedURL }
        return "name:" + name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    // MARK: - 导入计划

    /// 生成导入计划。重复判断与 `BookSource.dedupeKey` 完全一致，
    /// 不另建一套规则，避免 UI 说重复、落库却新增。
    static func plan(candidates: [BookSource], existing: [BookSource]) -> BookSourceImportPlan {
        let keys = Set(existing.map(\.dedupeKey))
        var plan = BookSourceImportPlan()
        var incoming = keys
        for item in candidates {
            let key = item.dedupeKey
            if keys.contains(key) {
                plan.duplicates.append(item)
            } else if incoming.contains(key) {
                // 同一批导入里重复出现的，算作重复，避免一次导入塞进两条同址书源。
                plan.duplicates.append(item)
            } else {
                incoming.insert(key)
                plan.fresh.append(item)
            }
        }
        return plan
    }

    /// 覆盖写入时保留的字段：标识、导入时间、启用状态、合集名（新值缺失时）。
    /// 保留 `id` 是关键 —— 书架书籍用 `sourceID` 找书源，换 ID 会让书全部失效。
    static func merged(_ incoming: BookSource, onto existing: BookSource) -> BookSource {
        var result = incoming
        result.id = existing.id
        result.importedAt = existing.importedAt
        result.enabled = existing.enabled
        let incomingWeight = incoming.jsonObject.isEmpty
            ? nil
            : BookSourceWeightRules.nativeWeight(in: incoming.jsonObject)
        if let incomingWeight {
            result.weight = incomingWeight
        } else if let existingWeight = BookSourceWeightRules.nativeWeight(of: existing) {
            // 更新定义没有写 weight 时保留旧原生权重，避免更新书源把权重悄悄清零。
            result.weight = existingWeight
            result.rawJSON = BookSourceWeightRules.injectingNativeWeight(existingWeight,
                                                                         into: incoming.rawJSON)
        }
        if result.collectionName == nil || result.collectionName?.isEmpty == true {
            result.collectionName = existing.collectionName
        }
        return result
    }

    // MARK: - 导出

    /// 导出为阅读 3.0 可重新导入的 JSON 数组。
    ///
    /// 只写书源定义本身：原始 JSON 的全部字段（含 jsLib、header、规则、分页）
    /// 原样保留，同时把管理页可编辑的名称 / 分组 / 地址 / 启用状态同步进去。
    /// 运行期变量（`BookSourceVariableStore`）与 Cookie 不写入导出文件。
    static func exportData(sources: [BookSource], pretty: Bool = true) throws -> Data {
        let objects: [Any] = sources.compactMap { source in
            var object = source.jsonObject
            guard !object.isEmpty else { return nil }
            object["bookSourceName"] = source.name
            if !source.group.isEmpty { object["bookSourceGroup"] = source.group }
            if !source.sourceURL.isEmpty { object["bookSourceUrl"] = source.sourceURL }
            object["enabled"] = source.enabled
            if object["weight"] == nil,
               let native = BookSourceWeightRules.nativeWeight(of: source) {
                object["weight"] = native
            }
            return object
        }
        guard !objects.isEmpty else {
            throw BookSourceMaintenanceError.nothingToExport
        }
        var options: JSONSerialization.WritingOptions = [.withoutEscapingSlashes]
        if pretty { options.insert(.prettyPrinted) }
        return try JSONSerialization.data(withJSONObject: objects, options: options)
    }

    /// 导出文件名：单条用书源名，多条带数量。
    static func exportFilename(sources: [BookSource]) -> String {
        if sources.count == 1, let name = sources.first?.name, !name.isEmpty {
            return sanitized(name) + ".json"
        }
        return "闲阅书源-\(sources.count)条.json"
    }

    private static func sanitized(_ text: String) -> String {
        let invalid = CharacterSet(charactersIn: "/\\:?%*|\"<>")
        return text.components(separatedBy: invalid).joined(separator: "_")
    }

    // MARK: - 编辑校验

    /// 返回 nil 表示可以保存，否则是给用户看的具体原因。
    static func editValidation(name: String,
                               url: String,
                               existing: [BookSource],
                               originalID: UUID) -> String? {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else { return "书源名称不能为空。" }

        let trimmedURL = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedURL.isEmpty else { return "书源地址不能为空，否则无法与已有书源区分。" }
        if let scheme = URL(string: trimmedURL)?.scheme?.lowercased(),
           scheme != "http", scheme != "https" {
            return "书源地址必须是 http 或 https 链接，当前为 \(scheme)://。"
        }

        let key = self.key(url: trimmedURL, name: trimmedName)
        if let clash = existing.first(where: { $0.id != originalID && $0.dedupeKey == key }) {
            return "「\(clash.name)」已经使用了同一地址，请先修改那一条再保存。"
        }
        return nil
    }

    // MARK: - 更换域名迁移

    /// 编辑书源地址时迁移域名：规则、原始 JSON、分类 / 搜索地址与请求头里
    /// 指向旧域名的绝对地址都会替换成新域名，并同步 rawJSON 的 bookSourceUrl。
    ///
    /// 只替换主机名，不改变协议、路径、端口等其余部分；旧域名没有变化时
    /// 仅同步地址。替换按域名边界匹配，不会误伤包含旧域名的其他域名。
    static func migratedSource(_ source: BookSource, toURL newURL: String) -> BookSource {
        let oldURL = source.sourceURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedNew = newURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard oldURL != trimmedNew else { return source }
        let transform = domainReplacer(from: oldURL, to: trimmedNew)

        var updated = source
        updated.sourceURL = trimmedNew
        updated.exploreURL = transform(source.exploreURL)
        updated.searchURL = transform(source.searchURL)
        updated.header = transform(source.header)
        updated.comment = transform(source.comment)

        let object = source.jsonObject
        if !object.isEmpty,
           let migrated = transformJSONValue(object, using: transform) as? [String: Any] {
            var merged = migrated
            merged["bookSourceUrl"] = trimmedNew
            if let data = try? JSONSerialization.data(withJSONObject: merged, options: []) {
                updated.rawJSON = data
            }
        }
        return updated
    }

    /// 生成「旧主机名 → 新主机名」的文本替换函数。
    ///
    /// `www.old.com` / `old.com` 这类省略写法、以及子域名（`img.old.com`）
    /// 都会按新主机名的对应形式替换；主机相同则返回恒等变换。
    static func domainReplacer(from oldURL: String, to newURL: String) -> (String) -> String {
        let oldHost = URL(string: oldURL.trimmingCharacters(in: .whitespacesAndNewlines))?
            .host?.lowercased() ?? ""
        let newHost = URL(string: newURL.trimmingCharacters(in: .whitespacesAndNewlines))?
            .host?.lowercased() ?? ""
        guard !oldHost.isEmpty, !newHost.isEmpty, oldHost != newHost else { return { $0 } }

        var pairs: [(String, String)] = [(oldHost, newHost)]
        if oldHost.hasPrefix("www.") {
            let oldBare = String(oldHost.dropFirst(4))
            let newBare = newHost.hasPrefix("www.") ? String(newHost.dropFirst(4)) : newHost
            if oldBare != newBare { pairs.append((oldBare, newBare)) }
        }
        if newHost.hasPrefix("www.") {
            let oldWithWWW = "www." + (oldHost.hasPrefix("www.") ? String(oldHost.dropFirst(4)) : oldHost)
            if oldWithWWW != oldHost { pairs.append((oldWithWWW, newHost)) }
        }

        let map = Dictionary(uniqueKeysWithValues: pairs.map { ($0.0.lowercased(), $0.1) })
        let pattern = "(?<![A-Za-z0-9-])(?:"
            + pairs.map { NSRegularExpression.escapedPattern(for: $0.0) }.joined(separator: "|")
            + ")(?![A-Za-z0-9.-])"
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return { $0 }
        }

        return { text in
            guard !text.isEmpty else { return text }
            let ns = text as NSString
            let matches = regex.matches(in: text, range: NSRange(location: 0, length: ns.length))
            guard !matches.isEmpty else { return text }
            var result = ""
            var cursor = 0
            for match in matches {
                let range = match.range
                if range.location > cursor {
                    result += ns.substring(with: NSRange(location: cursor,
                                                         length: range.location - cursor))
                }
                let token = ns.substring(with: range)
                result += map[token.lowercased()] ?? token
                cursor = range.location + range.length
            }
            if cursor < ns.length {
                result += ns.substring(with: NSRange(location: cursor, length: ns.length - cursor))
            }
            return result
        }
    }

    /// 把请求规格里所有可能含地址的文本字段按替换函数迁移。
    static func migratedRequestSpec(_ spec: LegadoRequestSpec,
                                    using transform: (String) -> String) -> LegadoRequestSpec {
        var result = spec
        result.url = transform(spec.url)
        result.body = spec.body.map(transform)
        result.headers = spec.headers.mapValues(transform)
        result.bodyJs = spec.bodyJs.map(transform)
        result.js = spec.js.map(transform)
        result.webJs = spec.webJs.map(transform)
        return result
    }

    private static func transformJSONValue(_ value: Any,
                                           using transform: (String) -> String) -> Any {
        if let text = value as? String { return transform(text) }
        if let array = value as? [Any] {
            return array.map { transformJSONValue($0, using: transform) }
        }
        if let dictionary = value as? [String: Any] {
            var result: [String: Any] = [:]
            result.reserveCapacity(dictionary.count)
            for (key, item) in dictionary {
                result[key] = transformJSONValue(item, using: transform)
            }
            return result
        }
        return value
    }

    // MARK: - 能力概览

    /// capabilities 的进程内缓存：键包含 rawJSON 指纹，书源定义一变自动失效。
    ///
    /// `jsonObject` 每次调用都会把 rawJSON 完整反序列化一遍；搜索范围解析、
    /// 换源候选、发现页过滤等调用方在列表渲染路径上反复对全部书源调用它，
    /// 书源一多就会把主线程拖卡。NSCache 线程安全，重复计算也无害。
    private static let capabilityCache = NSCache<NSString, CapabilityBox>()

    static func capabilities(of source: BookSource) -> BookSourceCapabilities {
        let key = "\(source.id.uuidString)-\(source.rawJSON.hashValue)-\(source.exploreURL)-\(source.searchURL)" as NSString
        if let hit = capabilityCache.object(forKey: key) {
            return hit.value
        }
        var result = BookSourceCapabilities()
        // 与管理页「可浏览发现」标签、发现页过滤共用同一判定：
        // 没有发现地址就无法浏览发现，`ruleExplore.bookList` 不能单独构成入口。
        result.hasExplore = source.hasExploreEntry
        let searchRule = source.ruleDictionary("ruleSearch")
        result.hasSearch = !source.searchURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !(searchRule["bookList"] ?? "").isEmpty
        result.hasBookInfo = !source.ruleDictionary("ruleBookInfo").isEmpty
        result.hasToc = !(source.ruleDictionary("ruleToc")["chapterList"] ?? "").isEmpty
        result.hasContent = !(source.ruleDictionary("ruleContent")["content"] ?? "").isEmpty
        capabilityCache.setObject(CapabilityBox(result), forKey: key)
        return result
    }

    private final class CapabilityBox {
        let value: BookSourceCapabilities
        init(_ value: BookSourceCapabilities) { self.value = value }
    }

    /// 是否具备参与**小说**搜索 / 换源的资格：已启用、小说源、有搜索入口。
    ///
    /// 这里必须用「识别后的业务类型」而不是 `type == 0`：
    /// 松子漫画声明为 0，但业务上是漫画源，把它当小说换源目标会拿到一堆
    /// 图片地址当正文，是明确的错误结果。
    ///
    /// 类型判定走 `BookContentKindDetector`（纯静态、无副作用），
    /// 因此可以在任何线程调用；用户手动覆盖由 `canSearch(_:kind:)` 覆盖。
    static func canSearch(_ source: BookSource) -> Bool {
        source.enabled && BookContentKindDetector.detectCached(source).kind == .novel
            && capabilities(of: source).canSearch
    }

    /// 带显式业务类型的版本：调用方已知类型（含用户手动覆盖）时用这个。
    static func canSearch(_ source: BookSource, kind: BookContentKind) -> Bool {
        source.enabled && kind == .novel && capabilities(of: source).canSearch
    }

    /// 漫画源是否可搜索（漫画发现页 / 漫画搜索用）。
    static func canSearchComic(_ source: BookSource) -> Bool {
        source.enabled && BookContentKindDetector.detectCached(source).kind == .comic
            && capabilities(of: source).canSearch
    }

    /// 带显式业务类型的版本。
    static func canSearchComic(_ source: BookSource, kind: BookContentKind) -> Bool {
        source.enabled && kind == .comic && capabilities(of: source).canSearch
    }

    /// 小说或漫画都可搜索（搜索范围选择、跨源搜索候选）。
    ///
    /// `unknown` 不参与：类型没确定就贸然参与搜索，只会得到无法渲染的结果。
    static func canSearchAny(_ source: BookSource) -> Bool {
        guard source.enabled, capabilities(of: source).canSearch else { return false }
        let kind = BookContentKindDetector.detectCached(source).kind
        return kind == .novel || kind == .comic
    }

    /// 带显式业务类型的版本。
    static func canSearchAny(_ source: BookSource, kind: BookContentKind) -> Bool {
        source.enabled && (kind == .novel || kind == .comic) && capabilities(of: source).canSearch
    }

    // MARK: - 删除范围

    /// 删除书源前给用户看的影响说明。删除只动书源与它的变量空间，
    /// 书架书籍、阅读进度、章节缓存都不在删除范围内。
    static func deletionMessage(for source: BookSource, remoteBookCount: Int) -> String {
        var lines = ["将从书源列表移除《\(source.name)》。",
                     "该书源的持久化变量（token、动态域名等）会一并清理。"]
        if remoteBookCount > 0 {
            lines.append("书架里有 \(remoteBookCount) 本来自该书源的远程书籍会保留，阅读进度不变；"
                         + "在书源恢复前它们会标记为「书源已删除」。")
        } else {
            lines.append("书架中没有来自该书源的远程书籍。")
        }
        lines.append("章节缓存与阅读进度不受影响。")
        return lines.joined(separator: "\n")
    }
}

enum BookSourceMaintenanceError: LocalizedError {
    case nothingToExport

    var errorDescription: String? {
        switch self {
        case .nothingToExport:
            return "没有可导出的书源。"
        }
    }
}
