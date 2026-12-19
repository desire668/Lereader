import Foundation

// MARK: - 错误

/// 目录刷新失败的原因。请求、解析、校验、迁移、保存分开，避免都显示成「刷新失败」。
enum RemoteCatalogRefreshError: LocalizedError {
    case sourceMissing(String)
    case tocFailed(String)
    case tocEmpty(String)
    case tocIncomplete(String)
    case suspectedIncomplete(previous: Int, current: Int)
    case alreadyRefreshing
    case saveFailed(String)
    case cancelled

    var errorDescription: String? {
        switch self {
        case .sourceMissing(let name):
            return "找不到书源「\(name)」，请在书源管理中确认它仍然存在并已启用。"
        case .tocFailed(let reason):
            return "获取目录失败：\(reason)"
        case .tocEmpty(let reason):
            return "没有取到目录：\(reason)"
        case .tocIncomplete(let reason):
            return "目录不完整：\(reason)"
        case .suspectedIncomplete(let previous, let current):
            return "新目录只有 \(current) 章，比原来的 \(previous) 章少了超过一半，疑似不完整，已保留原目录。"
        case .alreadyRefreshing:
            return "这本书正在刷新目录，请稍候。"
        case .saveFailed(let reason):
            return "保存新目录失败：\(reason)"
        case .cancelled:
            return "目录刷新已取消。"
        }
    }
}

// MARK: - 校验

/// 目录完整性校验结果。硬错误直接抛，软警告随计划带到 UI。
struct RemoteCatalogValidation: Sendable {
    var warnings: [String] = []
    var suspectedIncomplete = false
}

enum RemoteCatalogValidator {
    /// 最少章节数低于这个值时不做「腰斩」判断，避免 3 章变 1 章也被要求确认。
    static let incompleteThreshold = 10

    static func validate(chapters: [RemoteChapter], previousCount: Int) throws -> RemoteCatalogValidation {
        guard !chapters.isEmpty else {
            throw RemoteCatalogRefreshError.tocEmpty("站点返回了空目录")
        }
        var seen = Set<String>()
        var duplicated = 0
        var unnamed = 0
        for chapter in chapters {
            let name = chapter.name.trimmingCharacters(in: .whitespacesAndNewlines)
            if name.isEmpty { unnamed += 1 }
            if !seen.insert(chapter.id).inserted { duplicated += 1 }
        }
        if unnamed > 0 {
            throw RemoteCatalogRefreshError.tocIncomplete("有 \(unnamed) 章没有章节名，无法定位")
        }
        if duplicated > 0 {
            throw RemoteCatalogRefreshError.tocIncomplete("有 \(duplicated) 个章节标识重复，无法区分")
        }

        if previousCount >= incompleteThreshold,
           chapters.count * 2 < previousCount {
            throw RemoteCatalogRefreshError.suspectedIncomplete(previous: previousCount,
                                                                current: chapters.count)
        }
        return RemoteCatalogValidation()
    }
}

// MARK: - 进度迁移

/// 阅读进度在新目录中的落点方式。
enum ProgressMigrationPolicy: String, Sendable {
    /// 完全一致 / 规范化一致：章节内字符偏移保留。
    case preserved
    /// 模糊或手动匹配：定位到新章节开头。
    case dropped
    /// 原章节已删除，定位到原上一章开头。
    case locatedAtPrevious
    /// 原章节已删除，定位到原下一章开头。
    case locatedAtNext
    /// 无法可靠匹配时保留旧进度（只更新目录基线，不动进度字段）。
    case keptOld

    var label: String {
        switch self {
        case .preserved: return "保留章内位置"
        case .dropped: return "定位到章节开头"
        case .locatedAtPrevious: return "已定位到原上一章"
        case .locatedAtNext: return "已定位到原下一章"
        case .keptOld: return "保留旧进度"
        }
    }
}

/// 旧目录到新目录的章节位置映射。
///
/// 映射不依赖网络和 UI：提交阶段用它同步当前进度、阅读记录、书签和划线索引。
struct RemoteCatalogChapterMapping: Sendable {
    var oldToNew: [Int: Int]

    func newIndex(forOldIndex index: Int) -> Int? {
        oldToNew[index]
    }
}

/// 新旧目录的章节对应关系。
///
/// 匹配优先级：稳定 ID → URL/请求参数 → URL → 规范化标题。标题有重复时，
/// 按章节顺序选择最接近的目标位置，避免同名章节全部落到第一条。
enum RemoteCatalogChapterMappingService {
    static func map(oldEntries: [RemoteCatalogEntry],
                    newChapters: [RemoteChapter]) -> RemoteCatalogChapterMapping {
        let newEntries = newChapters.map(RemoteCatalogEntry.init)
        var oldToNew: [Int: Int] = [:]
        var usedNew = Set<Int>()

        func pick(_ candidates: [Int], oldIndex: Int) -> Int? {
            guard !candidates.isEmpty else { return nil }
            let oldCount = oldEntries.count
            let newCount = newEntries.count
            let expected = oldCount > 1 && newCount > 1
                ? Double(oldIndex) * Double(newCount - 1) / Double(oldCount - 1)
                : 0
            return candidates.min { lhs, rhs in
                let lhsDistance = abs(Double(lhs) - expected)
                let rhsDistance = abs(Double(rhs) - expected)
                if lhsDistance == rhsDistance { return lhs < rhs }
                return lhsDistance < rhsDistance
            }
        }

        func pair(_ oldIndices: [Int], candidates: (Int) -> [Int]) {
            for oldIndex in oldIndices where oldToNew[oldIndex] == nil {
                let available = candidates(oldIndex).filter { !usedNew.contains($0) }
                guard let newIndex = pick(available, oldIndex: oldIndex) else { continue }
                oldToNew[oldIndex] = newIndex
                usedNew.insert(newIndex)
            }
        }

        let allOld = Array(oldEntries.indices)
        pair(allOld) { oldIndex in
            newEntries.indices.filter { newEntries[$0].id == oldEntries[oldIndex].id }
        }
        pair(allOld) { oldIndex in
            let anchor = oldEntries[oldIndex].anchor
            guard !anchor.isEmpty else { return [] }
            return newEntries.indices.filter { newEntries[$0].anchor == anchor }
        }
        pair(allOld) { oldIndex in
            let url = oldEntries[oldIndex].url
            guard !url.isEmpty else { return [] }
            return newEntries.indices.filter { newEntries[$0].url == url }
        }

        let oldGroups = Dictionary(grouping: allOld.filter { oldToNew[$0] == nil }) {
            titleKey(oldEntries[$0].name)
        }.filter { !$0.key.isEmpty }
        let newGroups = Dictionary(grouping: Array(newEntries.indices)) {
            titleKey(newEntries[$0].name)
        }
        for (key, oldIndices) in oldGroups.sorted(by: {
            ($0.value.first ?? 0) < ($1.value.first ?? 0)
        }) {
            let available = (newGroups[key] ?? [])
                .filter { !usedNew.contains($0) }
                .sorted()
            let unmapped = oldIndices.sorted().filter { oldToNew[$0] == nil }
            for (oldIndex, newIndex) in zip(unmapped, available) {
                oldToNew[oldIndex] = newIndex
                usedNew.insert(newIndex)
            }
        }

        return RemoteCatalogChapterMapping(oldToNew: oldToNew)
    }

    private static func titleKey(_ raw: String) -> String {
        let core = ChapterMatcher.coreTitle(raw)
        if !core.isEmpty { return core }
        return raw.lowercased()
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }
}

/// 一次进度迁移的完整结果。
struct RemoteProgressMigration: Sendable {
    var oldIndex: Int
    var oldTitle: String
    var oldOffset: Int
    var oldCount: Int
    /// 原章节稳定 ID 是否仍存在于新目录。
    var originRemoved: Bool
    var match: ChapterMatchResult
    var newIndex: Int?
    var newOffset: Int
    var policy: ProgressMigrationPolicy
    /// exact/normalized 的偏移是否需要再校验（章节地址变了就有可能正文长度变化）。
    var offsetNeedsVerification: Bool
    /// 校验后正文字数（UTF-16）。未校验时为 nil。
    var verifiedLength: Int?
    var note: String
    var candidates: [Int]
}

enum RemoteProgressMigrationService {
    /// 纯计算：不联网、不改任何字段。
    ///
    /// 定位顺序：稳定章节 ID → 该 ID 在基线里的索引；基线缺失时才退回 `storedIndex`。
    /// 匹配一律走 `ChapterMatcher`，索引只作为同名候选的位置先验。
    static func migrate(oldEntries: [RemoteCatalogEntry]?,
                        newChapters: [RemoteChapter],
                        chapterKey: String,
                        storedIndex: Int,
                        offset: Int) -> RemoteProgressMigration {
        let newTitles = newChapters.map(\.name)
        let oldCount = oldEntries?.count ?? 0
        let keyTitle = SourceSwitchOrigin.title(fromChapterKey: chapterKey)

        // 原章节位置与标题
        var oldIndex = 0
        var oldTitle = keyTitle ?? "第 \(max(storedIndex, 0) + 1) 章"
        if let oldEntries, !oldEntries.isEmpty {
            if let matched = oldEntries.firstIndex(where: { $0.id == chapterKey }) {
                oldIndex = matched
                oldTitle = oldEntries[matched].name
            } else {
                oldIndex = min(max(storedIndex, 0), oldEntries.count - 1)
                oldTitle = keyTitle ?? oldEntries[oldIndex].name
            }
        } else {
            oldIndex = max(storedIndex, 0)
        }

        let previousTitle = oldEntries.flatMap { entries -> String? in
            guard entries.indices.contains(oldIndex - 1) else { return nil }
            return entries[oldIndex - 1].name
        }
        let nextTitle = oldEntries.flatMap { entries -> String? in
            guard entries.indices.contains(oldIndex + 1) else { return nil }
            return entries[oldIndex + 1].name
        }

        let originRemoved = !newChapters.contains { $0.id == chapterKey }
        let mapping = oldEntries.map {
            RemoteCatalogChapterMappingService.map(oldEntries: $0, newChapters: newChapters)
        }
        let originEntry = oldEntries.flatMap {
            $0.indices.contains(oldIndex) ? $0[oldIndex] : nil
        }
        var match: ChapterMatchResult
        if let mappedIndex = mapping?.newIndex(forOldIndex: oldIndex),
           newTitles.indices.contains(mappedIndex) {
            let newEntry = RemoteCatalogEntry(newChapters[mappedIndex])
            let kind: ChapterMatchKind
            let reason: String
            if let originEntry, newEntry.id == originEntry.id {
                kind = .exact
                reason = "章节标识一致"
            } else if let originEntry, newEntry.anchor == originEntry.anchor {
                kind = .exact
                reason = "章节地址一致"
            } else if let originEntry, newEntry.url == originEntry.url {
                kind = .normalized
                reason = "章节地址一致，请求参数已更新"
            } else {
                kind = .normalized
                reason = "章节标题一致"
            }
            match = ChapterMatchResult(kind: kind, targetIndex: mappedIndex,
                                       targetTitle: newTitles[mappedIndex],
                                       confidence: 1.0, reason: reason, candidates: [])
        } else {
            match = ChapterMatcher.match(originTitle: oldTitle,
                                         originIndex: oldIndex,
                                         originTotal: max(oldCount, storedIndex + 1, 1),
                                         previousTitle: previousTitle,
                                         nextTitle: nextTitle,
                                         targetTitles: newTitles)
        }

        var result = RemoteProgressMigration(oldIndex: oldIndex,
                                             oldTitle: oldTitle,
                                             oldOffset: max(0, offset),
                                             oldCount: oldCount,
                                             originRemoved: originRemoved,
                                             match: match,
                                             newIndex: match.targetIndex,
                                             newOffset: 0,
                                             policy: .keptOld,
                                             offsetNeedsVerification: false,
                                             verifiedLength: nil,
                                             note: match.reason,
                                             candidates: match.candidates)

        switch match.kind {
        case .exact, .normalized:
            let anchorSame = oldEntries.flatMap { entries -> Bool? in
                guard entries.indices.contains(oldIndex),
                      let newIndex = match.targetIndex,
                      newChapters.indices.contains(newIndex) else { return nil }
                return entries[oldIndex].anchor == RemoteCatalogEntry(newChapters[newIndex]).anchor
            } ?? false
            result.policy = .preserved
            result.newOffset = max(0, offset)
            // 同一次请求 = 同一段正文，偏移不用再校验；换了地址才需要按新正文长度校验。
            result.offsetNeedsVerification = !anchorSame && offset > 0
            if originRemoved {
                result.note = "章节地址已变化，按「\(match.kind.label)」找回"
            }
        case .fuzzy:
            result.policy = .dropped
            result.newOffset = 0
            result.note = "标题高度相似但不确定，定位到新章节开头"
        case .manual:
            result.policy = .dropped
            result.newOffset = 0
        case .ambiguous, .unmatched:
            // 原章节无法可靠对应时，先找最近的已匹配章节；没有映射则原样保留旧进度，
            // 绝不能把用户直接送回第一章。
            if let mapping,
               let fallback = nearestMappedIndex(from: oldIndex, mapping: mapping) {
                result.policy = fallback.isPrevious ? .locatedAtPrevious : .locatedAtNext
                result.newIndex = fallback.index
                result.newOffset = 0
                result.match.targetIndex = fallback.index
                result.match.targetTitle = newTitles[fallback.index]
                result.note = "原章节「\(oldTitle)」无法可靠匹配，已定位到最近的「\(newTitles[fallback.index])」"
            } else {
                result.policy = .keptOld
                result.newIndex = nil
                result.newOffset = 0
                result.note = "原章节「\(oldTitle)」无法可靠匹配，已保留原阅读进度并更新目录"
            }
        }
        return result
    }

    private static func nearestMappedIndex(from oldIndex: Int,
                                           mapping: RemoteCatalogChapterMapping)
        -> (index: Int, isPrevious: Bool)? {
        var best: (index: Int, oldIndex: Int, distance: Int)?
        for (old, new) in mapping.oldToNew where old != oldIndex {
            let distance = abs(old - oldIndex)
            if best == nil
                || distance < best!.distance
                || (distance == best!.distance && old < oldIndex) {
                best = (new, old, distance)
            }
        }
        guard let best else { return nil }
        return (best.index, best.oldIndex < oldIndex)
    }

    /// 邻章兜底只认唯一同名，多个候选一律不下结论。
    static func uniqueIndex(for title: String, in titles: [String]) -> Int? {
        let core = ChapterMatcher.coreTitle(title)
        guard !core.isEmpty else { return nil }
        let hits = titles.indices.filter { ChapterMatcher.coreTitle(titles[$0]) == core }
        return hits.count == 1 ? hits[0] : nil
    }

    /// 章节变短时把偏移收进正文范围，避免落到章末空白之外。
    static func clampOffset(_ offset: Int, textLength: Int) -> Int {
        guard textLength > 0 else { return max(0, offset) }
        return min(max(0, offset), textLength)
    }
}

// MARK: - 计划

/// 一次目录刷新的全部准备结果。校验通过后可直接提交。
struct RemoteCatalogRefreshPlan: Sendable {
    var bookID: UUID
    var link: RemoteBookLink
    var sourceName: String
    var chapters: [RemoteChapter]
    /// 基线缺失（第一次刷新）时为 nil。
    var diff: RemoteCatalogDiffResult?
    var baselineDate: Date?
    var previousCount: Int
    var progress: RemoteProgressMigration
    var chapterMapping: RemoteCatalogChapterMapping
    var warnings: [String]

    var newCount: Int { chapters.count }

    var matchedChapter: RemoteChapter? {
        guard let index = progress.newIndex, chapters.indices.contains(index) else { return nil }
        return chapters[index]
    }

    var canCommit: Bool {
        if let index = progress.newIndex {
            return chapters.indices.contains(index)
        }
        return progress.policy == .keptOld
    }

    /// 书架进度条用的粗估值：按章节位置比例，阅读器打开后会按实际分页重算。
    var estimatedProgress: Double {
        guard let index = progress.newIndex, newCount > 0 else { return 0 }
        return min(max(Double(index) / Double(newCount), 0), 1)
    }

}

// MARK: - 准备

enum RemoteCatalogRefreshService {
    typealias TocFetcher = @Sendable (RemoteBookLink) async throws -> RemoteBookDetail
    typealias ChapterLengthFetcher = @Sendable (RemoteChapter, RemoteBookLink) async throws -> Int

    /// 把已取到的目录整理成可直接提交的计划。**不修改任何书籍字段、不写任何文件**。
    ///
    /// 目录刷新不再要求用户确认差异：校验、进度迁移和章节映射都在这里完成，
    /// 返回的计划可以直接交给提交事务。
    static func makePlan(bookID: UUID,
                         link: RemoteBookLink,
                         previousEntries: [RemoteCatalogEntry]?,
                         newChapters: [RemoteChapter],
                         chapterKey: String,
                         storedIndex: Int,
                         offset: Int,
                         baselineDate: Date? = nil) throws -> RemoteCatalogRefreshPlan {
        let previousCount = previousEntries?.count ?? 0
        let validation = try RemoteCatalogValidator.validate(chapters: newChapters,
                                                              previousCount: previousCount)
        let mapping = previousEntries.map {
            RemoteCatalogChapterMappingService.map(oldEntries: $0, newChapters: newChapters)
        } ?? RemoteCatalogChapterMapping(oldToNew: [:])
        let progress = RemoteProgressMigrationService.migrate(oldEntries: previousEntries,
                                                              newChapters: newChapters,
                                                              chapterKey: chapterKey,
                                                              storedIndex: storedIndex,
                                                              offset: offset)
        let diff = previousEntries.map {
            RemoteCatalogDiff.compare(old: $0, new: newChapters.map(RemoteCatalogEntry.init))
        }
        return RemoteCatalogRefreshPlan(bookID: bookID,
                                        link: link,
                                        sourceName: link.sourceName,
                                        chapters: newChapters,
                                        diff: diff,
                                        baselineDate: baselineDate,
                                        previousCount: previousCount,
                                        progress: progress,
                                        chapterMapping: mapping,
                                        warnings: validation.warnings)
    }

    /// 拉取新目录并生成可直接提交的计划。**不修改任何书籍字段、不写任何文件**。
    ///
    /// 取数方式由调用方注入：App 内传真实的书源取数（见 `RemoteCatalogRefresh+Book.swift`），
    /// 离线测试传假实现，保证这段逻辑不联网也能完整覆盖。
    static func prepare(bookID: UUID,
                        link: RemoteBookLink,
                        chapterKey: String,
                        storedIndex: Int,
                        offset: Int,
                        baselineRoot: URL? = nil,
                        verifyOffset: Bool = true,
                        tocFetcher: @escaping TocFetcher,
                        chapterLengthFetcher: @escaping ChapterLengthFetcher) async throws -> RemoteCatalogRefreshPlan {
        let baseline = RemoteCatalogStore.load(bookID: bookID, root: baselineRoot)
        let oldEntries = baseline?.matches(link: link) == true ? baseline?.entries : nil

        let detail: RemoteBookDetail
        do {
            detail = try await tocFetcher(link)
        } catch is CancellationError {
            throw RemoteCatalogRefreshError.cancelled
        } catch {
            if let remote = error as? RemoteReadError, case .sourceMissing = remote {
                throw RemoteCatalogRefreshError.sourceMissing(link.sourceName)
            }
            let text = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            throw RemoteCatalogRefreshError.tocFailed(text)
        }

        var plan = try makePlan(bookID: bookID,
                                link: link,
                                previousEntries: oldEntries,
                                newChapters: detail.chapters,
                                chapterKey: chapterKey,
                                storedIndex: storedIndex,
                                offset: offset,
                                baselineDate: baseline?.savedAt)

        // 只有「章节地址变了」的情况才校验偏移；同一次请求的正文必然一致，不必多打一次站点。
        if verifyOffset,
           plan.progress.offsetNeedsVerification,
           let newIndex = plan.progress.newIndex,
           plan.chapters.indices.contains(newIndex),
           plan.progress.oldOffset > 0 {
            do {
                let length = try await chapterLengthFetcher(plan.chapters[newIndex], link)
                let clamped = RemoteProgressMigrationService.clampOffset(plan.progress.oldOffset,
                                                                         textLength: length)
                plan.progress.verifiedLength = length
                if clamped != plan.progress.oldOffset {
                    plan.progress.newOffset = clamped
                    plan.progress.note += "；新章节正文较短，章内位置已收拢到 \(clamped) 字"
                }
            } catch is CancellationError {
                throw RemoteCatalogRefreshError.cancelled
            } catch {
                // 取不到正文不影响刷新：偏移照原样带走，由阅读器按实际分页落页。
                plan.progress.note += "；未能校验新章节长度，章内位置按原值保留"
            }
            plan.progress.offsetNeedsVerification = false
        }

        return plan
    }
}

// MARK: - 字段提交

/// 目录刷新的字段级写入（不依赖 SwiftData，便于离线验证与回滚）。
///
/// 只改目录与进度相关字段：书源绑定 `remoteLinkData`、书名、封面、加入时间、阅读设置都不动。
enum RemoteCatalogCommit {
    /// 返回提交前的字段快照，供保存失败时回滚。
    @discardableResult
    static func apply(_ plan: RemoteCatalogRefreshPlan, to book: any RemoteSwitchBook) -> RemoteSwitchSnapshot {
        let snapshot = RemoteSwitchCommit.capture(book)
        book.remoteChapterCount = plan.newCount
        if let index = plan.progress.newIndex, plan.chapters.indices.contains(index) {
            book.remoteChapterKey = plan.chapters[index].id
            book.lastReadChapter = index
            book.lastReadCharOffset = plan.progress.newOffset
            book.lastReadPage = 0
            book.totalProgress = plan.estimatedProgress
        }
        return snapshot
    }

    static func restore(_ snapshot: RemoteSwitchSnapshot, to book: any RemoteSwitchBook) {
        RemoteSwitchCommit.restore(snapshot, to: book)
    }
}

// MARK: - 并发保护

/// 同一本书同时只允许一个刷新流程。
///
/// UI 是模态的，正常点不出第二次；但入口可能从书架菜单和后续的阅读器菜单同时进来，
/// 这里做一层兜底，避免两次请求和两次提交互相覆盖。
@MainActor
enum RemoteCatalogRefreshGate {
    private static var running: Set<UUID> = []

    static func begin(_ bookID: UUID) -> Bool {
        guard !running.contains(bookID) else { return false }
        running.insert(bookID)
        return true
    }

    static func end(_ bookID: UUID) {
        running.remove(bookID)
    }

    static func isRunning(_ bookID: UUID) -> Bool {
        running.contains(bookID)
    }
}
