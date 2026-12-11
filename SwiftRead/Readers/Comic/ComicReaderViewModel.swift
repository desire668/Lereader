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
    let link: RemoteBookLink
    let source: BookSource

    @Published private(set) var chapters: [RemoteChapter] = []
    @Published private(set) var currentChapter = 0
    /// 当前章的图片地址（有序）。
    @Published private(set) var imageURLs: [String] = []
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
    private var context: ModelContext?
    private var saveTask: Task<Void, Never>?
    private let store = ComicReaderPreferences.shared

    /// 当前章的图片缓存键（书源 + 漫画 + 章节）。
    var chapterCacheKey: String {
        let comicID = ComicSourceKind.comicID(fromBookURL: link.bookURL) ?? ""
        let chapterID = chapters.indices.contains(currentChapter)
            ? (ComicSourceKind.chapterID(fromChapterURL: chapters[currentChapter].url) ?? "")
            : ""
        return "\(link.sourceURL)|\(comicID)|\(chapterID)"
    }

    var chapterTitle: String {
        chapters.indices.contains(currentChapter) ? chapters[currentChapter].name : ""
    }

    var hasPreviousChapter: Bool { currentChapter > 0 }
    var hasNextChapter: Bool { currentChapter < chapters.count - 1 }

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
         service: BookSourceService = .shared,
         contentService: ComicContentService = ComicContentService()) {
        self.book = book
        self.link = link
        self.source = source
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
        currentChapter = Self.resolveChapterIndex(saved: saved, chapters: chapters)
        await loadChapter(at: currentChapter, restoreImageIndex: saved?.imageIndex ?? 0)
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
    func loadChapter(at index: Int, restoreImageIndex: Int = 0) async {
        guard chapters.indices.contains(index) else { return }
        let previousChapter = currentChapter
        currentChapter = index
        isLoadingChapter = true
        errorMessage = nil
        lockedNotice = nil
        isLocked = false
        previewUnlocked = false
        imageURLs = []
        currentImage = 0
        scrollRatio = 0

        let chapter = chapters[index]
        let result = await contentService.content(for: chapter, book: link.remoteBook, source: source)
        // 快速切章时旧结果可能后到：章节已变则丢弃。
        guard currentChapter == index else { return }
        isLoadingChapter = false

        if let content = result.content {
            imageURLs = content.imageURLs
            isLocked = content.isLocked
            if content.isLocked {
                lockedNotice = content.lockedNotice ?? ComicContentService.defaultLockedNotice
            }
            currentImage = min(max(restoreImageIndex, 0), max(content.imageURLs.count - 1, 0))
            saveProgress(immediate: true)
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

    /// 重试当前章（网络类失败才值得重试）。
    func retryCurrentChapter() async {
        await loadChapter(at: currentChapter, restoreImageIndex: currentImage)
    }

    func goToPreviousChapter() async {
        guard hasPreviousChapter else { return }
        await loadChapter(at: currentChapter - 1, restoreImageIndex: 0)
    }

    func goToNextChapter() async {
        guard hasNextChapter else { return }
        await loadChapter(at: currentChapter + 1, restoreImageIndex: 0)
    }

    /// 从目录跳章。
    func jump(to index: Int) async {
        guard chapters.indices.contains(index), index != currentChapter else { return }
        await loadChapter(at: index, restoreImageIndex: 0)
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
            // 跨到上一章时停在最后一张。
            currentImage = max(imageURLs.count - 1, 0)
            saveProgress(immediate: true)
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
    func updateVerticalProgress(imageIndex: Int, ratio: Double) {
        let clamped = min(max(imageIndex, 0), max(imageURLs.count - 1, 0))
        let changedImage = clamped != currentImage
        currentImage = clamped
        scrollRatio = min(max(ratio, 0), 1)
        // 图片变化才写进度，滚动中不频繁落盘。
        saveProgress(immediate: false, forceWrite: changedImage)
    }

    /// 直接跳到某张图（缩略图 / 进度条用）。
    func jumpToImage(_ index: Int) {
        guard imageURLs.indices.contains(index) else { return }
        currentImage = index
        saveProgress(immediate: true)
    }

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
