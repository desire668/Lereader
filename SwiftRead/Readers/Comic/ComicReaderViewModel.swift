import Foundation
import SwiftUI
import SwiftData

/// 漫画阅读器的阅读模式。
enum ComicReadingMode: String, CaseIterable, Identifiable, Codable {
    /// 纵向连续滚动（默认）：长图按原比例顺排，最贴近网络漫画的阅读习惯。
    case vertical
    /// 单页：一次一张，左右滑动切换。
    case single
    /// 左右翻页：横向分页滚动。
    case horizontal

    var id: String { rawValue }

    var title: String {
        switch self {
        case .vertical: return "纵向"
        case .single: return "单页"
        case .horizontal: return "左右"
        }
    }

    /// 设置面板里展示的读法名称（漫画语境：纵向连续 = 条漫）。
    var displayTitle: String {
        switch self {
        case .vertical: return "条漫"
        case .single: return "单页"
        case .horizontal: return "左右翻页"
        }
    }

    var icon: String {
        switch self {
        case .vertical: return "arrow.up.and.down"
        case .single: return "rectangle.portrait"
        case .horizontal: return "arrow.left.and.right"
        }
    }
}

/// 漫画阅读进度。
///
/// 与小说进度分开存：小说进度是「章节 + 字符偏移」，漫画是「章节 + 图片序号」。
/// 存进 `ReadingProgress` 的 `pageIndex` / `scrollOffset` 两个字段，复用既有持久化，
/// 不新增 SwiftData 模型（避免迁移风险）。
struct ComicReadingPosition: Codable, Hashable {
    /// 章节在目录里的序号。
    var chapterIndex: Int
    /// 当前图片页码（0 基）。
    var imageIndex: Int
    /// 纵向模式下的滚动比例（0...1）；单页/左右模式为 0。
    var scrollRatio: Double
    /// 章节稳定键（`RemoteChapter.id`）：目录刷新后按它找回原章节。
    var chapterKey: String
    var updatedAt: Date

    static let start = ComicReadingPosition(chapterIndex: 0,
                                            imageIndex: 0,
                                            scrollRatio: 0,
                                            chapterKey: "",
                                            updatedAt: Date())
}

/// 漫画阅读器状态机。
///
/// 职责边界：
/// - 只管漫画：图片列表、页码、阅读模式、进度；
/// - 不碰小说阅读器：`ReaderViewModel`、分页、PageCurl 一行都不改；
/// - 目录复用 `RemoteCatalogStore` 快照 / `BookSourceService.detail`，与小说同源。
@MainActor
final class ComicReaderViewModel: ObservableObject {
    let book: Book
    /// 当前来源。换源是用户显式操作，允许整体替换（见 `switchSource`）。
    private(set) var link: RemoteBookLink
    private(set) var source: BookSource

    @Published private(set) var chapters: [RemoteChapter] = []
    @Published private(set) var currentChapter = 0
    /// 当前章的图片地址（有序）。
    @Published private(set) var imageURLs: [String] = []
    /// 当前章每张图在规则里声明的附加请求头。
    @Published private(set) var imageHeaders: [String: [String: String]] = [:]
    /// 当前图片页码（单页/左右模式的当前页；纵向模式跟随滚动）。
    @Published private(set) var currentImage = 0
    /// 纵向滚动比例（0...1）。
    @Published private(set) var scrollRatio: Double = 0

    @Published private(set) var isLoadingCatalog = false
    @Published private(set) var isLoadingChapter = false
    @Published var errorMessage: String?
    /// VIP / 阅币受限提示（不是错误：章节本身存在，只是没解锁）。
    @Published private(set) var lockedNotice: String?
    /// 当前章是否受限。
    @Published private(set) var isLocked = false
    /// 阅读模式（纵向 / 单页 / 左右）。
    ///
    /// 切换只影响渲染方式：`currentImage` 是三种模式共用的当前位置，
    /// 因此切模式后仍停在同一张图，不会跳章。
    @Published var mode: ComicReadingMode {
        didSet {
            guard mode != oldValue else { return }
            store.saveComicMode(mode)
        }
    }

    private let service: BookSourceService
    private let contentService: ComicContentService
    /// 详情页目录传入的稳定章节 ID；目录刷新后仍能找回同一章。
    private let startChapterKey: String?
    private var context: ModelContext?
    private var saveTask: Task<Void, Never>?
    private let store = ComicReaderPreferences.shared

    /// 当前章的图片缓存键（书源 + 漫画 + 章节）。
    ///
    /// 三段都来自站点无关的稳定键：以前用 `/comic/(\d+)`、`/view/(\d+)` 提取，
    /// 地址形态不匹配时会退化成 `书源||`，同一本书的不同章节共用一个缓存键，
    /// 图片就会串章。现在章节键由 `RemoteChapter.id` 决定，形态无关且章章不同。
    var chapterCacheKey: String {
        let comicKey = ComicSourceKind.stableComicKey(bookURL: link.bookURL)
        let chapterKey = chapters.indices.contains(currentChapter)
            ? ComicSourceKind.stableChapterKey(chapters[currentChapter])
            : ""
        return ComicChapterCache.key(sourceURL: link.sourceURL,
                                     comicKey: comicKey,
                                     chapterKey: chapterKey)
    }

    var chapterTitle: String {
        chapters.indices.contains(currentChapter) ? chapters[currentChapter].name : ""
    }

    /// `ruleContent.imageDecode`：漫画图片还原脚本（条带还原 / 解密），无则为空。
    var imageDecodeRule: String {
        source.ruleDictionary("ruleContent")["imageDecode"] ?? ""
    }

    var hasPreviousChapter: Bool { currentChapter > 0 }
    var hasNextChapter: Bool { currentChapter < chapters.count - 1 }

    // MARK: - 图片预缓存

    /// 预缓存任务：切章时取消，避免旧章节继续占带宽。
    private var prefetchTask: Task<Void, Never>?
    /// 已经发起过预取的章节缓存键，切章时按 key 取消旧章节预取，
    /// 避免用全局取消误伤新章节或下一话。
    private var prefetchedChapterKeys: Set<String> = []
    /// 上次预取覆盖到的图片下标上界。
    ///
    /// 用来做节流：每翻一张就重启预取会把任务反复取消又重建，
    /// 反而拖慢。只有当前页越过上次窗口才重新算。
    private var prefetchCoveredUntil = 0

    /// 预取图片：本章当前页之后 N 张 + 下一话前 N 张。
    ///
    /// 为什么按「张」而不是按「章」：漫画一章动辄几十张、几 MB，
    /// 整章预取既费流量又可能抢掉用户正在看的那张的带宽。
    /// 只取几张就够覆盖「翻页 / 自动续话」的等待。
    ///
    /// 张数来自高级设置（`comicPrefetchCount`，默认 2，0 关闭）。
    /// 任何网络都预取：这是用户在设置里明确选的行为。
    func startPrefetch(force: Bool = false) {
        let count = ReaderPerformanceStore.shared.settings.comicPrefetchCount
        guard count > 0, !isLocked, !imageURLs.isEmpty else {
            prefetchedChapterKeys.removeAll()
            ComicImageLoader.shared.cancelPrefetch()
            return
        }
        // 节流：当前页还没走出上次的预取窗口就不重算。
        if !force, currentImage < prefetchCoveredUntil { return }

        let key = chapterCacheKey
        let sourceID = link.sourceID
        let referer = link.bookURL.isEmpty ? link.sourceURL : link.bookURL

        // 翻页只更新本章的预取窗口，不能取消下一话预取；
        // 切章（force）才取消旧的下一话任务与旧章节预取。
        if force {
            prefetchTask?.cancel()
            for oldKey in prefetchedChapterKeys where oldKey != key {
                ComicImageLoader.shared.cancelPrefetch(chapterKey: oldKey)
            }
            prefetchedChapterKeys = [key]
        }
        prefetchedChapterKeys.insert(key)

        // 本章：当前页之后的几张（往前翻过的不用预取，已经缓存了）。
        let window = ComicPrefetchWindow.sameChapter(currentImage: currentImage,
                                                     total: imageURLs.count,
                                                     count: count)
        let sameChapter = window.isEmpty ? [] : Array(imageURLs[window])
        prefetchCoveredUntil = window.upperBound

        ComicImageLoader.shared.prefetch(urls: sameChapter,
                                         chapterKey: key,
                                         sourceID: sourceID,
                                         referer: referer,
                                         extraHeaders: imageHeaders,
                                         imageDecodeRule: imageDecodeRule)

        guard force,
              ReaderPerformanceStore.shared.settings.comicPrefetchNextChapter,
              hasNextChapter else { return }
        let nextIndex = currentChapter + 1
        let nextChapter = chapters[nextIndex]
        let nextKey = nextChapterCacheKey(at: nextIndex)

        prefetchTask = Task(priority: .utility) { [weak self] in
            guard let self else { return }
            // 先取下一话的图片地址（一次正文请求），再预取前 N 张。
            let result = await self.contentService.content(for: nextChapter,
                                                           book: self.link.remoteBook,
                                                           source: self.source)
            guard !Task.isCancelled else { return }
            guard let content = result.content, !content.imageURLs.isEmpty else { return }
            let take = ComicPrefetchWindow.nextChapter(total: content.imageURLs.count, count: count)
            guard take > 0 else { return }
            let head = Array(content.imageURLs.prefix(take))
            self.prefetchedChapterKeys.insert(nextKey)
            ComicImageLoader.shared.prefetch(urls: head,
                                             chapterKey: nextKey,
                                             sourceID: sourceID,
                                             referer: referer,
                                             extraHeaders: content.imageHeaders,
                                             imageDecodeRule: imageDecodeRule)
        }
    }

    /// 指定章节的缓存键（预取下一话时要用，不能直接用 `chapterCacheKey`）。
    private func nextChapterCacheKey(at index: Int) -> String {
        let comicKey = ComicSourceKind.stableComicKey(bookURL: link.bookURL)
        let chapterKey = chapters.indices.contains(index)
            ? ComicSourceKind.stableChapterKey(chapters[index])
            : ""
        return ComicChapterCache.key(sourceURL: link.sourceURL,
                                     comicKey: comicKey,
                                     chapterKey: chapterKey)
    }

    /// 停止预取（关书 / 切章 / 进后台时调用）。
    func stopPrefetch() {
        prefetchTask?.cancel()
        prefetchTask = nil
        prefetchedChapterKeys.removeAll()
        ComicImageLoader.shared.cancelPrefetch()
    }

    /// 当前章阅读进度（0...1）：章内按图片序号，整本按章节比例。
    var chapterProgress: Double {
        guard !imageURLs.isEmpty else { return 0 }
        if mode == .vertical {
            return min(max(scrollRatio, 0), 1)
        }
        return min(max(Double(currentImage) / Double(max(imageURLs.count - 1, 1)), 0), 1)
    }

    var totalProgress: Double {
        guard !chapters.isEmpty else { return 0 }
        let per = 1.0 / Double(chapters.count)
        return min(max((Double(currentChapter) + chapterProgress) * per, 0), 1)
    }

    var pageIndicator: String {
        guard !imageURLs.isEmpty else { return "" }
        return "\(currentImage + 1)/\(imageURLs.count)"
    }

    init(book: Book, link: RemoteBookLink, source: BookSource,
         startChapterKey: String? = nil,
         service: BookSourceService = .shared,
         contentService: ComicContentService = ComicContentService()) {
        self.book = book
        self.link = link
        self.source = source
        self.startChapterKey = startChapterKey
        self.service = service
        self.contentService = contentService
        self.mode = store.comicMode
    }

    func attach(context: ModelContext) {
        self.context = context
    }

    // MARK: - 打开

    /// 打开漫画：取目录 → 恢复进度 → 加载当前章图片。
    func load() async {
        errorMessage = nil
        isLoadingCatalog = true

        // 目录优先用快照（与小说同源），断网也能进。
        if let snapshot = RemoteCatalogStore.load(bookID: book.id),
           snapshot.sourceURL == link.sourceURL,
           !snapshot.entries.isEmpty {
            chapters = snapshot.entries.map(\.remoteChapter)
        } else {
            do {
                let detail = try await service.detail(for: link.remoteBook, source: source)
                chapters = detail.chapters
                if !chapters.isEmpty {
                    let chapters = chapters
                    let link = link
                    let bookID = book.id
                    Task.detached(priority: .utility) {
                        RemoteCatalogStore.recordIfAbsent(chapters: chapters, link: link, bookID: bookID)
                    }
                }
            } catch {
                isLoadingCatalog = false
                errorMessage = error.localizedDescription
                return
            }
        }
        isLoadingCatalog = false

        guard !chapters.isEmpty else {
            errorMessage = "没有取到目录，无法打开漫画。"
            return
        }
        // 恢复上次位置：优先章节稳定键，其次索引。
        let saved = store.loadPosition(bookID: book.id)
        if let startChapterKey,
           let matched = chapters.firstIndex(where: { $0.id == startChapterKey }) {
            currentChapter = matched
            await loadChapter(at: matched, restoreImageIndex: 0)
        } else {
            currentChapter = Self.resolveChapterIndex(saved: saved, chapters: chapters)
            await loadChapter(at: currentChapter, restoreImageIndex: saved?.imageIndex ?? 0)
        }
    }

    private static func resolveChapterIndex(saved: ComicReadingPosition?,
                                            chapters: [RemoteChapter]) -> Int {
        guard let saved else { return 0 }
        if !saved.chapterKey.isEmpty,
           let matched = chapters.firstIndex(where: { $0.id == saved.chapterKey }) {
            return matched
        }
        return min(max(saved.chapterIndex, 0), chapters.count - 1)
    }

    // MARK: - 章节

    /// 加载指定章节的图片。
    ///
    /// 章节清单命中缓存时同步套用，不进入「正在加载本章图片」状态；
    /// 图片本身再由各页从磁盘缓存直接读取。
    func loadChapter(at index: Int,
                     restoreImageIndex: Int = 0,
                     forceRefreshContent: Bool = false) async {
        guard chapters.indices.contains(index) else { return }
        let previousChapter = currentChapter
        currentChapter = index
        errorMessage = nil
        lockedNotice = nil
        isLocked = false
        previewUnlocked = false
        scrollRatio = 0

        let chapter = chapters[index]
        if !forceRefreshContent,
           let cached = contentService.cachedContent(for: chapter,
                                                     book: link.remoteBook,
                                                     source: source) {
            isLoadingChapter = false
            apply(content: cached, restoreImageIndex: restoreImageIndex)
            return
        }

        isLoadingChapter = true
        imageURLs = []
        imageHeaders = [:]
        currentImage = 0

        let result = await contentService.content(for: chapter,
                                                  book: link.remoteBook,
                                                  source: source,
                                                  forceRefresh: forceRefreshContent)
        // 快速切章时旧结果可能后到：章节已变则丢弃。
        guard currentChapter == index else { return }
        isLoadingChapter = false

        if let content = result.content {
            apply(content: content, restoreImageIndex: restoreImageIndex)
            return
        }

        if let error = result.error {
            if case .locked(let notice) = error {
                // 受限章节：不是错误，单独提示，不重试。
                isLocked = true
                lockedNotice = notice
                return
            }
            // 章节确实拿不到：保留章节号，允许用户重试或切章。
            errorMessage = error.errorDescription
            // 加载失败不覆盖上次进度（把章节号退回去，避免书架显示错误的章节）。
            if previousChapter != index { currentChapter = index }
            return
        }
    }

    private func apply(content: ComicChapterContent, restoreImageIndex: Int) {
        imageURLs = content.imageURLs
        imageHeaders = content.imageHeaders ?? [:]
        isLocked = content.isLocked
        lockedNotice = content.isLocked
            ? (content.lockedNotice ?? ComicContentService.defaultLockedNotice)
            : nil
        currentImage = min(max(restoreImageIndex, 0), max(content.imageURLs.count - 1, 0))
        if mode == .vertical, content.imageURLs.count > 1 {
            scrollRatio = Double(currentImage) / Double(content.imageURLs.count - 1)
        } else {
            scrollRatio = 0
        }
        prewarmCurrentImage()
        saveProgress(immediate: true)
        // 图片地址拿到就预取：本章前几张 + 下一话前几张。
        // 切章要重置节流窗口，否则新章会因为「上次已覆盖」而跳过预取。
        prefetchCoveredUntil = 0
        startPrefetch(force: true)
    }

    /// 把当前这张图从磁盘读入内存，让 `ComicPageView` 首帧直接命中内存缓存。
    private func prewarmCurrentImage() {
        guard imageURLs.indices.contains(currentImage) else { return }
        _ = ComicImageLoader.shared.diskCachedImage(for: imageURLs[currentImage],
                                                    chapterKey: chapterCacheKey,
                                                    imageDecodeRule: imageDecodeRule)
    }

    /// 重试当前章（网络类失败才值得重试）。
    func retryCurrentChapter() async {
        await loadChapter(at: currentChapter, restoreImageIndex: currentImage)
    }

    func goToPreviousChapter() async {
        guard hasPreviousChapter else { return }
        // 回到上一话时停在最后一张，继续向上滚动/翻页就能自然接上。
        await loadChapter(at: currentChapter - 1, restoreImageIndex: Int.max)
    }

    func goToNextChapter() async {
        guard hasNextChapter else { return }
        await loadChapter(at: currentChapter + 1, restoreImageIndex: 0)
    }

    /// 从目录跳章。
    ///
    /// `restart` 用于详情页「从这一章开始读」：即使目标就是当前章，
    /// 也从第一张图重新开始，而不是恢复上次看到的那张。
    func jump(to index: Int, restart: Bool = false) async {
        guard chapters.indices.contains(index) else { return }
        guard index != currentChapter || restart else { return }
        await loadChapter(at: index, restoreImageIndex: 0)
    }

    /// 按稳定章节 ID 跳章；目录刷新后章节序号变化也能找到同一章。
    func jump(toStableKey key: String, restart: Bool = false) async {
        guard let index = chapters.firstIndex(where: { $0.id == key }) else { return }
        await jump(to: index, restart: restart)
    }

    // MARK: - 设置面板动作

    /// 刷新：重新拉当前章图片（丢弃图片缓存，保证拿到最新内容）。
    ///
    /// 只清当前章的图片缓存：其他章缓存仍然有效，清全量会让整本漫画重新下载。
    func refreshChapter() async {
        let key = chapterCacheKey
        await ComicImageLoader.shared.cancelAll(chapterKey: key)
        ComicImageMemoryCache.shared.removeChapter(chapterKey: key)
        await loadChapter(at: currentChapter,
                          restoreImageIndex: currentImage,
                          forceRefreshContent: true)
    }

    /// 刷新目录：重新读站点详情，成功校验后直接替换目录，不要求用户确认差异。
    ///
    /// 与小说链路共用 `RemoteCatalogRefreshService.makePlan`：优先按 URL/稳定 ID，
    /// 其次按标题和顺序迁移当前章节；无法匹配时保留旧位置，不重置到第一章。
    @discardableResult
    func refreshCatalog() async -> Bool {
        isLoadingCatalog = true
        defer { isLoadingCatalog = false }
        let previousKey = chapters.indices.contains(currentChapter) ? chapters[currentChapter].id : ""
        let previousIndex = currentChapter
        let previousImage = currentImage
        do {
            let detail = try await service.detail(for: link.remoteBook, source: source)
            let previousEntries = chapters.isEmpty ? nil : chapters.map(RemoteCatalogEntry.init)
            let plan = try RemoteCatalogRefreshService.makePlan(
                bookID: book.id,
                link: link,
                previousEntries: previousEntries,
                newChapters: detail.chapters,
                chapterKey: previousKey,
                storedIndex: previousIndex,
                offset: 0
            )
            let newBaseline = RemoteCatalogSnapshot(link: link, chapters: detail.chapters)
            guard RemoteCatalogStore.save(newBaseline, bookID: book.id) else {
                errorMessage = "保存新目录失败，已保留原目录。"
                return false
            }
            chapters = detail.chapters
            let target: Int
            if let matched = plan.progress.newIndex, chapters.indices.contains(matched) {
                target = matched
            } else {
                target = min(previousIndex, chapters.count - 1)
            }
            let restoreImage = plan.progress.policy == .preserved ? previousImage : 0
            await loadChapter(at: target, restoreImageIndex: restoreImage)
            return true
        } catch let error as RemoteCatalogRefreshError {
            errorMessage = error.errorDescription ?? "刷新目录失败，已保留原目录。"
            return false
        } catch {
            errorMessage = (error as? LocalizedError)?.errorDescription
                ?? "刷新目录失败，已保留原目录。"
            return false
        }
    }

    /// 换源后重载：书源与书籍地址已变，按新来源重新取目录与正文。
    ///
    /// `link` / `source` 原本是 `let`（阅读期间来源不应悄悄变化）。换源是用户显式操作，
    /// 这里允许整体替换并重置所有章节状态，避免旧目录与新来源混用。
    func switchSource(link newLink: RemoteBookLink, source newSource: BookSource) async {
        link = newLink
        source = newSource
        chapters = []
        currentChapter = 0
        imageURLs = []
        imageHeaders = [:]
        currentImage = 0
        scrollRatio = 0
        errorMessage = nil
        isLocked = false
        lockedNotice = nil
        previewUnlocked = false
        // 不删目录基线：`load()` 会先按新 link 校验快照是否匹配，
        // 不匹配自然重新拉取并用 `recordIfAbsent` 覆盖成新来源的基线。
        // 提前 remove 会让「换回原来源」时丢掉已有快照，白白多一次网络请求。
        await load()
    }

    // MARK: - 页码

    /// 单页 / 左右模式翻页：`delta` 为 +1 / -1。
    ///
    /// 到章首/章尾时自动跨章，与小说阅读器的翻页手感一致。
    func turnPage(_ delta: Int) async {
        let target = currentImage + delta
        if target < 0 {
            guard hasPreviousChapter else { return }
            await goToPreviousChapter()
            return
        }
        if target >= imageURLs.count {
            guard hasNextChapter else { return }
            await goToNextChapter()
            return
        }
        currentImage = target
        saveProgress(immediate: false)
    }

    /// 纵向模式：视图把当前可见图片序号与滚动比例回传。
    func updateVerticalProgress(chapter: Int, imageIndex: Int, ratio: Double) {
        guard chapter == currentChapter, !imageURLs.isEmpty else { return }
        let clamped = min(max(imageIndex, 0), max(imageURLs.count - 1, 0))
        let changedImage = clamped != currentImage
        currentImage = clamped
        scrollRatio = min(max(ratio, 0), 1)
        // 图片变化才写进度，滚动中不频繁落盘。
        saveProgress(immediate: false, forceWrite: changedImage)
        // 滚动推进到新的图片时，把预取窗口跟着往后挪，
        // 否则预取的永远是进章时那几张，翻到后面照样要等。
        if changedImage { startPrefetch() }
    }

    /// 直接跳到某张图（缩略图 / 进度条用）。
    func jumpToImage(_ index: Int) {
        guard imageURLs.indices.contains(index) else { return }
        currentImage = index
        if mode == .vertical, imageURLs.count > 1 {
            scrollRatio = Double(index) / Double(imageURLs.count - 1)
        }
        saveProgress(immediate: true)
    }

    /// 纵向模式滚到章末时自动进入下一话。
    ///
    /// 条漫是连续往下读的，滚到底再让用户去找「下一话」按钮是多余的打断。
    /// 用 `isAutoAdvancing` 挡住重入：滚动到底会连续触发多次 onAppear，
    /// 不设闸门会一次性跳好几话。
    func autoAdvanceToNextChapterIfNeeded(from chapter: Int) async {
        guard ComicChapterAdvancePolicy.canAutoAdvance(
            from: chapter,
            currentChapter: currentChapter,
            currentImage: currentImage,
            imageCount: imageURLs.count,
            hasNextChapter: hasNextChapter,
            isAutoAdvancing: isAutoAdvancing
        ) else { return }
        isAutoAdvancing = true
        defer { isAutoAdvancing = false }
        await goToNextChapter()
    }

    /// 纵向模式在章首继续下拉 / 分页模式滑过前导哨兵时回到上一话末尾。
    func autoAdvanceToPreviousChapterIfNeeded(from chapter: Int) async {
        guard ComicChapterAdvancePolicy.canAutoAdvanceBackward(
            from: chapter,
            currentChapter: currentChapter,
            imageCount: imageURLs.count,
            hasPreviousChapter: hasPreviousChapter,
            isAutoAdvancing: isAutoAdvancing
        ) else { return }
        isAutoAdvancing = true
        defer { isAutoAdvancing = false }
        await goToPreviousChapter()
    }

    /// 自动续章进行中（防止重复触发）。
    ///
    /// 用 `@Published` 而不是普通属性：视图的 `onChange(of: vm.currentImage)`
    /// 里要读它来决定「这次归零是自动续章导致的，不要 scrollTo」，
    /// 普通属性变更不会触发视图更新，可能读到过期值。
    @Published private(set) var isAutoAdvancing = false

    /// 分页容器翻到某张图（TabView 选中项变化时调用）。
    ///
    /// 与 `turnPage` 的区别：这里已经是目标页，只负责记录与落盘；
    /// 越界到章首/章尾的跨章逻辑仍由 `turnPage` 处理。
    func setImage(_ index: Int) async {
        guard imageURLs.indices.contains(index) else { return }
        currentImage = index
        saveProgress(immediate: false)
    }

    /// 受限章节里「查看试看内容」：解除拦截界面，只保留试看图。
    ///
    /// 不改 `isLocked` 语义（进度与提示仍标记为受限），只让 UI 放行已有图片；
    /// 这样用户能看试看部分，又不会误以为整章已解锁。
    func clearLockedStateForPreview() {
        guard !imageURLs.isEmpty else { return }
        previewUnlocked = true
    }

    /// 用户主动查看试看图后置位（仅影响 UI 是否显示拦截页）。
    @Published var previewUnlocked = false

    // MARK: - 进度持久化

    private func saveProgress(immediate: Bool, forceWrite: Bool = true) {
        guard let context else { return }
        guard !chapters.isEmpty else { return }
        let chapterKey = chapters.indices.contains(currentChapter) ? chapters[currentChapter].id : ""
        let position = ComicReadingPosition(chapterIndex: currentChapter,
                                            imageIndex: currentImage,
                                            scrollRatio: mode == .vertical ? scrollRatio : 0,
                                            chapterKey: chapterKey,
                                            updatedAt: Date())
        store.savePosition(position, bookID: book.id)

        let overall = totalProgress
        saveTask?.cancel()
        let write = { [weak self] in
            guard let self else { return }
            // 复用小说同一套进度写入：lastReadPage 存图片页码，characterOffset 存滚动比例。
            let location = ReadingLocation(chapterIndex: position.chapterIndex,
                                           pageIndex: position.imageIndex,
                                           characterOffset: 0,
                                           scrollRatio: position.scrollRatio)
            LibraryStore.saveProgress(location: location,
                                      progress: overall,
                                      chapterKey: chapterKey,
                                      in: self.book,
                                      context: context)
        }
        if immediate {
            write()
        } else {
            guard forceWrite else { return }
            saveTask = Task {
                try? await Task.sleep(nanoseconds: 800_000_000)
                guard !Task.isCancelled else { return }
                write()
            }
        }
    }

    /// 退出阅读器时立刻落盘，避免 0.8 秒延迟期间被杀进程丢进度。
    func flushProgress() {
        saveTask?.cancel()
        saveProgress(immediate: true)
    }
}

/// 漫画阅读器的本地偏好（阅读模式）与进度缓存。
///
/// 进度以 `ComicReadingPosition` JSON 存 UserDefaults：比 SwiftData 轻，
/// 且与 `ReadingProgress`（书架展示用）分工明确——后者给书架/详情读，
/// 前者给漫画阅读器精确恢复「第几张图」。
final class ComicReaderPreferences {
    static let shared = ComicReaderPreferences()

    private let defaults: UserDefaults
    private let modeKey = "comic.reader.mode"

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    var comicMode: ComicReadingMode {
        get {
            guard let raw = defaults.string(forKey: modeKey),
                  let mode = ComicReadingMode(rawValue: raw) else { return .vertical }
            return mode
        }
        set { defaults.set(newValue.rawValue, forKey: modeKey) }
    }

    func saveComicMode(_ mode: ComicReadingMode) {
        comicMode = mode
    }

    func savePosition(_ position: ComicReadingPosition, bookID: UUID) {
        guard let data = try? JSONEncoder().encode(position) else { return }
        defaults.set(data, forKey: Self.positionKey(bookID))
    }

    func loadPosition(bookID: UUID) -> ComicReadingPosition? {
        guard let data = defaults.data(forKey: Self.positionKey(bookID)) else { return nil }
        return try? JSONDecoder().decode(ComicReadingPosition.self, from: data)
    }

    func clearPosition(bookID: UUID) {
        defaults.removeObject(forKey: Self.positionKey(bookID))
    }

    private static func positionKey(_ bookID: UUID) -> String {
        "comic.reader.position.\(bookID.uuidString)"
    }
}
