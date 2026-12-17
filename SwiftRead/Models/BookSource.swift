import Foundation

/// 阅读 3.0（Legado）书源的本地实体。
///
/// 设计原则：**原始 JSON 完整保留**。当前版本只把需要展示/检索的少量字段拍平，
/// 执行规则时一律从 `rawJSON` 重新解码，避免升级时丢失阅读 3.0 的专有字段。
struct BookSource: Identifiable, Codable, Hashable, Sendable {
    var id: UUID
    /// 书源名称（bookSourceName）
    var name: String
    /// 书源分组（bookSourceGroup）
    var group: String
    /// 书源地址（bookSourceUrl），去重的主要依据
    var sourceURL: String
    /// bookSourceType：0 文本，1 音频，2 图片
    var type: Int
    var enabled: Bool
    var enabledExplore: Bool
    var exploreURL: String
    var searchURL: String
    var header: String
    var comment: String
    var weight: Int
    var lastUpdateTime: Int64
    var importedAt: Date
    /// 来自集合导入时记录集合名，用于列表里区分「集合中的书源」
    var collectionName: String?
    /// 原始 JSON（单个书源对象）
    var rawJSON: Data

    /// 去重键：优先用书源地址；没有地址时退回「名称 + 备注」。
    var dedupeKey: String {
        let url = sourceURL.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !url.isEmpty { return "url:" + url }
        return "name:" + name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    /// Cookie 与网页上下文使用的书源作用域。
    ///
    /// 正常书源以 `bookSourceUrl` 为稳定键；旧配置或导入数据缺少地址时，退回书源 UUID，
    /// 至少保证不同书源不会共用同一个匿名 Cookie 桶。
    var cookieScope: String {
        let url = sourceURL.trimmingCharacters(in: .whitespacesAndNewlines)
        return url.isEmpty ? "id:\(id.uuidString)" : url
    }

    /// 是否属于「可在发现 / 搜索 / 阅读链路使用」的类型。
    ///
    /// 按**识别后的业务类型**判断，而不是原始 `bookSourceType`：
    /// 松子漫画声明为 0 但业务上是漫画源，按原始字段会被误当作文本源。
    /// 音频（1）与视频（4）仍然排除 —— 它们没有阅读链路。
    ///
    /// 走 `BookContentKindDetector` 的**进程级缓存**：这个属性会被发现页、
    /// 搜索范围、书源仓库的 filter 反复访问，每次全量识别一次会让切页明显掉帧。
    var supportsDiscovery: Bool {
        let kind = BookContentKindDetector.detectCached(self).kind
        return kind == .novel || kind == .comic
    }

    /// 书源是否真的提供了「发现」入口（`exploreUrl` 非空）。
    ///
    /// 只认地址：阅读 3.0 的发现地址来自 `exploreUrl`，`ruleExplore` 里的
    /// `bookList` 只是列表解析规则，没有地址就无法发起发现请求。
    /// 仅按类型放行会把不具备发现能力的书源塞进发现页，点进去必然失败，
    /// 所以发现页与管理页标签共用这一处判定。
    var hasExploreEntry: Bool {
        !exploreURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var displayGroup: String {
        let g = group.trimmingCharacters(in: .whitespacesAndNewlines)
        return g.isEmpty ? "未分组" : g
    }

    var jsonObject: [String: Any] {
        (try? JSONSerialization.jsonObject(with: rawJSON)) as? [String: Any] ?? [:]
    }

    /// 取嵌套规则字典（例如 ruleExplore / ruleSearch / ruleToc / ruleContent / ruleBookInfo）。
    func ruleDictionary(_ key: String) -> [String: String] {
        guard let dict = jsonObject[key] as? [String: Any] else { return [:] }
        var result: [String: String] = [:]
        for (k, v) in dict {
            if let s = v as? String { result[k] = s }
        }
        return result
    }

    func string(_ key: String) -> String {
        if let s = jsonObject[key] as? String { return s }
        if let n = jsonObject[key] as? NSNumber { return n.stringValue }
        return ""
    }
}

/// 书源导入后的解析结果（尚未落库）。
struct ParsedBookSource: Identifiable {
    let id = UUID()
    let name: String
    let group: String
    let sourceURL: String
    let type: Int
    let enabled: Bool
    let rawJSON: Data
    let error: String?

    var isUsable: Bool { error == nil && !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
}

/// 一次导入的预览内容。
struct BookSourceImportPreview: Identifiable {
    enum Kind: Equatable {
        case single
        case collection
    }

    let id = UUID()
    let kind: Kind
    /// 集合名（单条书源为 nil）
    let collectionName: String?
    /// 原始来源描述：文件名或 URL
    let origin: String
    let sources: [ParsedBookSource]
    /// 与本地已有书源重复的名称（按去重键匹配）
    let duplicateNames: [String]
    /// 集合整体格式错误
    let fatalError: String?

    var newSources: [ParsedBookSource] {
        sources.filter { $0.isUsable }
    }
}
