import Foundation
import SwiftUI
import SwiftData
import UIKit
import Combine

/// 单章排版状态。`completed` 只在分页结果成功落盘后设置，
/// 因此 App 崩溃或退出后，未完成的章节下次打开会自动重新排版。
enum ChapterLayoutState: String {
    case pending
    case parsing
    case layingOut
    case completed
    case failed
}

struct PageSnapshot: Identifiable {
    let chapterIndex: Int
    let chapterCount: Int
    let pageIndex: Int
    let pageCount: Int
    let chapterTitle: String
    let attributed: NSAttributedString
    let version: String
    /// 页面顶部留白：章节标题是本页首段且没有 Logo 时，用它实现「标题上边距」。
    var topInset: CGFloat = 0
    var paragraphCommentMarkers: [ParagraphCommentMarker] = []

    var overallProgress: Double {
        let chapterFraction = Double(pageIndex) / Double(max(pageCount, 1))
        return min(max((Double(chapterIndex) + chapterFraction) / Double(max(chapterCount, 1)), 0), 1)
    }

    var id: String { "\(chapterIndex)-\(pageIndex)-\(version)" }
}

struct ReaderNoteDraft: Identifiable {
    let id = UUID()
    let range: NSRange
    let text: String
    var note: String = ""
}

struct BrowserVerificationRequest: Identifiable, Equatable {
    let id = UUID()
    let chapter: Int
    let url: URL
    let characterOffset: Int?

    init(chapter: Int, url: URL, characterOffset: Int? = nil) {
        self.chapter = chapter
        self.url = url
        self.characterOffset = characterOffset
    }
}

@MainActor
final class ReaderViewModel: ObservableObject {
    let book: Book

    @Published var settings: ReadingSettings
    @Published var systemIsDark: Bool = false
    @Published private(set) var isLoading = true
    @Published private(set) var errorMessage: String?
    @Published private(set) var chapters: [Chapter] = []
    @Published private(set) var currentSnapshot: PageSnapshot?
    @Published private(set) var nextSnapshot: PageSnapshot?
    @Published private(set) var previousSnapshot: PageSnapshot?
    @Published private(set) var chapterPageCount = 0
    @Published private(set) var progress: Double = 0
    @Published var currentChapter = 0 {
        didSet {
            guard oldValue != currentChapter else { return }
            document?.setActiveReadingChapter(currentChapter)
        }
    }
    @Published var currentPage = 0
    @Published var showChrome = false
    @Published var searchHighlight: NSRange?
    @Published private(set) var highlights: [Highlight] = []
    @Published private(set) var bookmarks: [Bookmark] = []
    @Published var toast: String?
    @Published private(set) var pageSize: CGSize = .zero
    /// 当前章正文刷新中（菜单与页面加载提示用）。
    @Published private(set) var isRefreshingCurrentChapter = false
    /// 当前章正文内容版本；刷新成功后自增，驱动分页与滚动视图重建。
    @Published private(set) var contentRevision = 0
    /// 当前生效的替换净化规则指纹，用于页面缓存与滚动内容刷新。
    @Published private(set) var purificationVersion = "none"
    /// 替换净化开关（全局持久化）。
    @Published private(set) var purificationEnabled: Bool
    /// 当前书籍的段评开关。
    @Published private(set) var paragraphCommentsEnabled: Bool
    /// 开启段评后的单次结果提示。
    @Published var paragraphCommentAlert: ParagraphCommentLoadNotice?
    /// 当前章节匹配成功的段评锚点（章节纯文本坐标）。
    @Published private(set) var paragraphCommentAnchors: [ParagraphCommentAnchor] = []
    /// 阅读设置面板的统一数据适配层（与设置 Tab 共用同一模型）。
    private(set) var settingsModel: ReaderSettingsModel?
    /// 每章排版状态，供 UI 展示与失败重试。
    @Published private(set) var chapterStates: [Int: ChapterLayoutState] = [:]
    /// 当前章节确实没有可显示的正文（解码失败或整章只有标题）。
    @Published private(set) var contentUnavailable = false
    /// 当前章节加载失败的具体原因（网络 / 空正文 / 质量不合格），供占位页展示。
    @Published private(set) var chapterErrorText: String?
    /// 当前章节需要进入内置浏览器完成站点验证。
    @Published private(set) var browserVerificationRequest: BrowserVerificationRequest?

    private(set) var document: BookDocument?
    let paragraphComments: ParagraphCommentCoordinator
    private var context: ModelContext?
    private var themeManager: ThemeManager?
    private var appSettings: AppSettings?
    private let initialChapter: Int?
    private let initialChapterKey: String?
    private let initialOffset: Int?

    private var contents: [Int: ChapterContent] = [:]
    private var styledContents: [Int: NSAttributedString] = [:]
    private var pageRanges: [Int: [NSRange]] = [:]
    private var layoutStoreChapters: [Int: [NSRange]] = [:]
    private var layoutStoreSignature = ""
    private var currentPageRange: NSRange?
    private var pendingAnchor: Int?
    /// `book.lastReadCharOffset` 属于哪一章；跳章打开时不能把它带到新章节。
    private var storedAnchorChapter: Int?
    private var availableSize: CGSize = .zero
    private var layoutSignature = ""
    private var neighborTask: Task<Void, Never>?
    private var saveTask: Task<Void, Never>?
    /// 章节预缓存任务：换源/关书/设置变化时整批取消；generation 防止旧书籍任务回写。
    private var preloadTasks: [Int: Task<Void, Never>] = [:]
    private var preloadSchedulerTask: Task<Void, Never>?
    private var preloadGeneration = 0
    /// 已确认正文缓存的章节集合（目录灰显用）。预缓存/当前章加载成功后增量更新。
    @Published private(set) var cachedChapterIndexes: Set<Int> = []
    /// 排版预热产物（净化后的完整章节内容 + styled + 分页范围），翻章时优先复用。
    /// 键带章节索引；换源/关书时随 preloadGeneration 一起清空。
    private struct WarmedChapter {
        let content: ChapterContent
        let styled: NSAttributedString
        let ranges: [NSRange]
    }
    private var warmedLayouts: [Int: WarmedChapter] = [:]
    private var toastTask: Task<Void, Never>?
    private var chapterTasks: [Int: Task<Bool, Never>] = [:]
    private struct ChapterLoadFailure {
        let message: String
        let verificationURL: URL?
    }
    private var chapterFailures: [Int: ChapterLoadFailure] = [:]
    /// 排版代次：跳章/重排会自增，旧的后台排版结果不会覆盖新的阅读位置。
    private var layoutGeneration = 0
    private var hasLoaded = false
    /// 打开时旧章节键已不在目录里：此时按索引落到了一个「替代章节」，
    /// 但不能把这个替代章节的键写回书架，否则原进度就再也找不回来了（刷新目录会用到它）。
    private var preserveStoredChapterKey = false
    private var sessionStart = Date()
    private var savedTime: TimeInterval = 0
    private var settingsCancellable: AnyCancellable?
    private var paragraphCommentCancellables = Set<AnyCancellable>()

    init(book: Book,
         startChapter: Int? = nil,
         startChapterKey: String? = nil,
         startOffset: Int? = nil) {
        self.book = book
        let paragraphComments = ParagraphCommentCoordinator(bookID: book.id)
        self.paragraphComments = paragraphComments
        self.paragraphCommentsEnabled = paragraphComments.isEnabled
        self.settings = ReadingSettings()
        self.initialChapter = startChapter
        self.initialChapterKey = startChapterKey
        self.initialOffset = startOffset
        // 替换净化默认关闭。三个状态必须区分：
        // - 配置不存在（新安装 / 旧版本从未动过开关）→ 关闭；
        // - 用户主动关闭（false）→ 关闭；
        // - 用户主动开启（true）→ 开启。
        // 只有 object(forKey:) 非 nil 才视为用户显式选择过，不能把缺失当启用。
        self.purificationEnabled = UserDefaults.standard.object(forKey: Self.purificationEnabledKey) as? Bool ?? false
    }

    static let purificationEnabledKey = "swiftread.purification.enabled"

    var theme: ReadingTheme {
        guard let themeManager, let appSettings else { return ReadingTheme.builtIn[1] }
        let id = appSettings.resolvedThemeID(for: settings, systemIsDark: systemIsDark)
        return themeManager.theme(withID: id)
    }

    var chapterTitle: String {
        guard chapters.indices.contains(currentChapter) else { return book.title }
        return chapters[currentChapter].title
    }

    var headerHeight: CGFloat {
        settings.headerBarHeight
    }

    var footerHeight: CGFloat {
        settings.footerBarHeight
    }

    var hasNextChapter: Bool { currentChapter + 1 < chapters.count }
    var hasPreviousChapter: Bool { currentChapter > 0 }

    var progressPercentText: String {
        "\(Int((progress * 100).rounded()))%"
    }

    var pageIndicator: String {
        guard chapterPageCount > 0 else { return "" }
        return "第 \(currentPage + 1) / \(chapterPageCount) 页"
    }

    /// 当前章的排版状态（未请求过的章节视为 pending）。
    var currentChapterState: ChapterLayoutState {
        chapterStates[currentChapter] ?? .pending
    }

    var currentChapterVerificationRequest: BrowserVerificationRequest? {
        guard let request = browserVerificationRequest,
              request.chapter == currentChapter else { return nil }
        return request
    }

    // MARK: - 生命周期

    func attach(context: ModelContext, themeManager: ThemeManager, appSettings: AppSettings) {
        self.context = context
        self.themeManager = themeManager
        self.appSettings = appSettings
        // 统一数据源：所有书籍使用同一套阅读设置。
        settings = appSettings.defaults
        let model = ReaderSettingsModel(settings: settings,
                                        systemIsDark: systemIsDark,
                                        appSettings: appSettings,
                                        themeManager: themeManager,
                                        onCommit: { [weak self] newSettings in
                                            self?.applyUnifiedSettings(newSettings)
                                        },
                                        onRefresh: { [weak self] in
                                            self?.refreshForThemeChange()
                                        })
        settingsModel = model
        // 统一设置源变化时同步阅读器，保证任何入口修改后立即生效。
        settingsCancellable = appSettings.$defaults
            .dropFirst()
            .sink { [weak self] newSettings in
                Task { @MainActor in
                    self?.applyUnifiedSettings(newSettings)
                }
            }
        paragraphComments.$anchors
            .sink { [weak self] anchors in
                guard let self else { return }
                self.paragraphCommentAnchors = anchors
                if self.currentSnapshot != nil {
                    self.refreshCurrentPage()
                }
            }
            .store(in: &paragraphCommentCancellables)
        paragraphComments.$isEnabled
            .sink { [weak self] enabled in
                guard let self else { return }
                self.paragraphCommentsEnabled = enabled
                if self.currentSnapshot != nil {
                    self.refreshCurrentPage()
                }
            }
            .store(in: &paragraphCommentCancellables)
        paragraphComments.$completionNotice
            .sink { [weak self] notice in
                self?.paragraphCommentAlert = notice
            }
            .store(in: &paragraphCommentCancellables)
    }

    /// 打开设置面板前同步系统外观状态。
    func prepareSettingsModel() -> ReaderSettingsModel? {
        settingsModel?.systemIsDark = systemIsDark
        return settingsModel
    }

    func load() async {
        guard !hasLoaded else { return }
        hasLoaded = true
        isLoading = true
        do {
            let document = try await BookDocumentFactory.makeDocument(for: book)
            self.document = document
            refreshPurificationRules(force: true)
            guard !document.chapters.isEmpty else {
                throw BookDocumentError.corruptedFile("没有解析到可阅读的章节")
            }
            chapters = document.chapters
            if let initialChapterKey,
               let matched = document.chapterIndex(forStableKey: initialChapterKey) {
                currentChapter = matched
            } else if let initialChapter {
                currentChapter = min(max(initialChapter, 0), max(chapters.count - 1, 0))
            } else {
                let stored = min(max(book.lastReadChapter, 0), max(chapters.count - 1, 0))
                // 远程书籍的目录可能刷新：先用稳定章节 ID 找回上次那一章，
                // 只有 ID 已不存在时才退回旧索引，避免「目录一变就读到别的章」。
                if book.isRemote,
                   !book.remoteChapterKey.isEmpty,
                   let matched = document.chapterIndex(forStableKey: book.remoteChapterKey) {
                    currentChapter = matched
                } else {
                    currentChapter = stored
                    // 目录变了、原章节已不存在：保留原章节键，等用户主动跳章或刷新目录再更新。
                    preserveStoredChapterKey = book.isRemote && !book.remoteChapterKey.isEmpty
                }
            }
            document.setActiveReadingChapter(currentChapter)
            if book.isRemote, context != nil, book.remoteChapterCount != chapters.count {
                book.remoteChapterCount = chapters.count
                try? context?.save()
            }
            if let initialOffset {
                pendingAnchor = max(0, initialOffset)
            } else if initialChapter == nil, initialChapterKey == nil,
                      book.lastReadCharOffset > 0, currentChapter == book.lastReadChapter {
                pendingAnchor = max(0, book.lastReadCharOffset)
                storedAnchorChapter = currentChapter
            }
            loadAnnotations()
            sessionStart = Date()
            isLoading = false
            if pageSize.width > 1 {
                await relayout(anchor: pendingAnchor, chapter: currentChapter)
            }
        } catch {
            errorMessage = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            isLoading = false
        }
    }

    /// 打开换源 Sheet 前调用：先把当前进度落盘，并取消延迟保存。
    /// 否则换源提交后，旧来源的章节键可能被上一次延迟保存写回，把新进度覆盖掉。
    func prepareForSourceSwitch() {
        saveTask?.cancel()
        saveProgress(immediate: true)
    }

    /// 换源成功后原地重开文档：按迁移后的章节键与字符位置定位，不退出阅读器。
    ///
    /// 只重置「文档 + 排版缓存 + 分页」，阅读设置、书签、笔记、净化规则都不动；
    /// 旧来源的内容缓存已由 M16 提交流程清理，这里不会再读到旧正文。
    func reloadAfterSourceSwitch() async {
        guard book.isRemote else { return }
        paragraphComments.resetForSourceChange()
        paragraphCommentAnchors = []
        saveTask?.cancel()
        neighborTask?.cancel()
        cancelChapterPreload()
        for task in chapterTasks.values { task.cancel() }
        chapterTasks.removeAll()

        layoutGeneration &+= 1
        document?.clearActiveReadingChapter()
        document = nil
        contents.removeAll()
        styledContents.removeAll()
        pageRanges.removeAll()
        layoutStoreChapters.removeAll()
        layoutStoreSignature = ""
        chapterStates.removeAll()
        chapterErrorText = nil
        browserVerificationRequest = nil
        chapterFailures.removeAll()
        contentUnavailable = false
        currentSnapshot = nil
        nextSnapshot = nil
        previousSnapshot = nil
        chapterPageCount = 0
        errorMessage = nil
        preserveStoredChapterKey = false
        searchHighlight = nil
        isLoading = true
        // 换源后正文整体变了：递增内容版本，驱动分页视图与滚动视图重建，
        // 否则版本串不变，页面宿主会继续显示旧书源的内容。
        contentRevision &+= 1

        do {
            let document = try await BookDocumentFactory.makeDocument(for: book)
            self.document = document
            guard !document.chapters.isEmpty else {
                throw BookDocumentError.corruptedFile("没有解析到可阅读的章节")
            }
            chapters = document.chapters
            if !book.remoteChapterKey.isEmpty,
               let matched = document.chapterIndex(forStableKey: book.remoteChapterKey) {
                currentChapter = matched
            } else {
                currentChapter = min(max(book.lastReadChapter, 0), max(chapters.count - 1, 0))
            }
            if book.lastReadCharOffset > 0, currentChapter == book.lastReadChapter {
                pendingAnchor = book.lastReadCharOffset
                storedAnchorChapter = currentChapter
            } else {
                pendingAnchor = nil
            }
            document.setActiveReadingChapter(currentChapter)
            loadAnnotations()
            isLoading = false
            await relayout(anchor: pendingAnchor, chapter: currentChapter)
        } catch {
            errorMessage = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            isLoading = false
        }
    }

    /// 关闭阅读器：保存进度与阅读时长。
    func close() {
        neighborTask?.cancel()
        cancelChapterPreload()
        paragraphComments.cancel()
        document?.clearActiveReadingChapter()
        saveTask?.cancel()
        settingsCancellable?.cancel()
        for task in chapterTasks.values { task.cancel() }
        chapterTasks.removeAll()
        persistReadingTime()
        saveProgress(immediate: true)
    }

    private func persistReadingTime() {
        guard let context else { return }
        let elapsed = Date().timeIntervalSince(sessionStart) - savedTime
        savedTime += elapsed
        LibraryStore.recordReadingTime(elapsed, for: book, context: context)
    }

    // MARK: - 布局与分页

    func updateLayout(availableSize: CGSize) {
        guard availableSize.width > 80, availableSize.height > 80 else { return }
        self.availableSize = availableSize
        let size = computePageSize(available: availableSize)
        let signature = settings.layoutSignature + "|\(Int(size.width))x\(Int(size.height))"
        guard signature != layoutSignature else { return }
        let anchor = pendingAnchor ?? currentPageRange?.location
        layoutSignature = signature
        pageSize = size
        invalidatePagination(clearContent: true)
        guard document != nil else { return }
        // 记录本次排版的代次：期间用户跳章则丢弃这次结果。
        let generation = layoutGeneration
        Task { await relayout(anchor: anchor, chapter: currentChapter, generation: generation) }
    }

    private func computePageSize(available: CGSize) -> CGSize {
        let horizontal = CGFloat(settings.leftMargin) + CGFloat(settings.rightMargin)
        let vertical = CGFloat(settings.topMargin) + CGFloat(settings.bottomMargin)
        let width = max(80, min(available.width - horizontal, CGFloat(settings.maxContentWidth)))
        let height = max(80, available.height - vertical - headerHeight - footerHeight)
        return CGSize(width: width, height: height)
    }

    /// 分页缓存键：排版参数 + 屏幕尺寸 + 净化规则 + 索引版本 + 远程来源。
    /// 任何一项变化都会命中新的缓存文件，不会把旧分页套用到新字体上。
    ///
    /// 远程来源必须进键：换源后 `book.id` 不变、排版参数也可能完全相同，
    /// 但正文已换成新书源，旧书源的分页范围绝不能套到新正文上。
    private var layoutCacheSignature: String {
        let sourceKey = book.remoteLink.map { "\($0.sourceURL)|\($0.bookURL)" } ?? "local"
        return [
            settings.layoutSignature,
            "\(Int(pageSize.width))x\(Int(pageSize.height))",
            purificationVersion,
            settings.showChapterTitle ? "t1" : "t0",
            "idx\(TXTIndexer.indexVersion)",
            // 正文构建修订：远程章节标题去重会缩短正文，落盘分页范围
            // 只按长度校验、长度变短仍会通过，必须随内容规则整体失效。
            "ct1",
            sourceKey
        ].joined(separator: "|")
    }

    private func invalidatePagination(clearContent: Bool) {
        layoutGeneration &+= 1
        pageRanges.removeAll()
        styledContents.removeAll()
        layoutStoreChapters.removeAll()
        layoutStoreSignature = ""
        chapterStates.removeAll()
        // 预热产物按旧页面尺寸排版；旋转/改字号后必须丢弃，
        // 否则翻到下一章会命中旧尺寸的分页范围，继续丢行。
        warmedLayouts.removeAll()
        if clearContent { contents.removeAll() }
    }

    private func ensureLayoutStoreLoaded() {
        let signature = layoutCacheSignature
        guard signature != layoutStoreSignature else { return }
        layoutStoreSignature = signature
        layoutStoreChapters = ChapterLayoutStore.chapters(bookID: book.id, signature: signature)
    }

    private func relayout(anchor: Int?,
                          chapter: Int,
                          generation: Int? = nil) async {
        guard document != nil, pageSize.width > 1 else { return }
        let generation = generation ?? layoutGeneration
        let count = max(chapters.count, 1)
        var targetChapter = min(max(chapter, 0), count - 1)

        // 逐章按需排版：只处理当前章节；空章节自动向后跳过，避免停在空白页。
        var prepared = await prepareChapter(targetChapter)
        var skips = 0
        // 本地书遇到「只有标题的空章节」可以向后跳过；远程书的失败多为网络/站点原因，
        // 跳章会让读者以为内容被切换，必须停在原章并给出错误提示。
        let allowsAutoSkip = document?.format != .remote
        while !prepared, allowsAutoSkip, skips < 2, targetChapter + 1 < chapters.count {
            targetChapter += 1
            skips += 1
            prepared = await prepareChapter(targetChapter)
        }

        // 排版期间用户已经跳章或设置发生变化：丢弃这次结果，避免覆盖新位置。
        guard generation == layoutGeneration else { return }

        guard prepared, let ranges = pageRangesForPrepared(targetChapter), !ranges.isEmpty else {
            contentUnavailable = true
            currentSnapshot = nil
            nextSnapshot = nil
            previousSnapshot = nil
            chapterPageCount = 0
            if document?.format == .remote {
                presentChapterFailure(chapter: targetChapter, characterOffset: anchor)
            }
            return
        }
        contentUnavailable = false

        var pageIndex = 0
        if let anchor {
            if let index = ranges.firstIndex(where: { NSLocationInRange(anchor, $0) }) {
                pageIndex = index
            } else if let index = ranges.firstIndex(where: { $0.location > anchor }) {
                pageIndex = max(0, index - 1)
            } else {
                pageIndex = ranges.count - 1
            }
        }
        currentChapter = targetChapter
        currentPage = min(max(pageIndex, 0), ranges.count - 1)
        pendingAnchor = nil
        refreshCurrentPage()
        saveProgress(immediate: false)
        prefetchNeighbors()
    }

    /// 渲染并分页指定章节（同一章不会重复执行）。
    @discardableResult
    private func prepareChapter(_ index: Int) async -> Bool {
        guard let document, index >= 0, index < max(chapters.count, 1) else { return false }
        ensureLayoutStoreLoaded()

        if contents[index] != nil,
           styledContents[index] != nil,
           pageRangesForPrepared(index) != nil {
            chapterStates[index] = .completed
            markChapterPrepared(index)
            if index == currentChapter { chapterErrorText = nil }
            return true
        }
        if let existing = chapterTasks[index] {
            return await existing.value
        }

        chapterStates[index] = .layingOut
        chapterFailures[index] = nil
        if index == currentChapter { chapterErrorText = nil }
        // 预缓存排版预热命中：直接复用预热产物，零网络零排版等待。
        if let warmed = warmedLayouts[index], !warmed.ranges.isEmpty {
            warmedLayouts[index] = nil
            contents[index] = warmed.content
            styledContents[index] = warmed.styled
            pageRanges[index] = warmed.ranges
            chapterStates[index] = .completed
            markChapterPrepared(index)
            cachedChapterIndexes.insert(index)
            if index == currentChapter { chapterErrorText = nil }
            return true
        }
        let task = Task { [weak self] () -> Bool in
            // 排版走 TextKit（Paginator 标注 @MainActor 保守隔离），在主 Task 里执行；
            // 重活（网络取正文、净化）已在 document.content(of:) 内部后台化，
            // 这里主线程只承担排版 + 内存字典写入，耗时可控。
            guard let self, let document = self.document else { return false }
            do {
                let content = try await document.content(of: index,
                                                         includeChapterTitle: self.settings.showChapterTitle)
                self.contents[index] = content
                let layoutPerformance = BookSourcePerformanceMonitor.shared.begin(
                    stage: .textLayout,
                    sourceID: self.book.remoteLink?.sourceURL ?? self.book.id.uuidString,
                    bookName: self.book.title,
                    chapterName: self.chapters[index].title,
                    inputBytes: content.attributed.length)
                defer {
                    let pageCount = self.pageRanges[index]?.count ?? 0
                    BookSourcePerformanceMonitor.shared.end(
                        layoutPerformance,
                        outputBytes: pageCount * MemoryLayout<NSRange>.size,
                        nodeCount: pageCount)
                }
                let styled = TypographyRenderer(settings: self.settings,
                                                contentWidth: self.pageSize.width,
                                                contentHeight: self.pageSize.height).styled(content.attributed)
                self.styledContents[index] = styled
                // 已有同排版指纹的落盘结果时直接复用，避免重复分页。
                if let stored = self.pageRangesForPrepared(index), !stored.isEmpty {
                    self.chapterStates[index] = .completed
                    return true
                }
                let ranges = Paginator.pageRanges(for: styled, pageSize: self.pageSize, firstPageTopInset: self.firstPageTopInset(for: index))
                guard !ranges.isEmpty else { throw BookDocumentError.emptyChapter }
                self.pageRanges[index] = ranges
                // 落盘成功后才算 completed；失败则下次打开自动重排。
                let saved = ChapterLayoutStore.save(bookID: self.book.id,
                                                    signature: self.layoutCacheSignature,
                                                    chapter: index,
                                                    ranges: ranges)
                self.chapterStates[index] = saved ? .completed : .failed
                if saved { self.cachedChapterIndexes.insert(index) }
                if index == self.currentChapter { self.chapterErrorText = nil }
                return true
            } catch is CancellationError {
                self.chapterStates[index] = .pending
                return false
            } catch {
                self.chapterStates[index] = .failed
                let failure = self.makeChapterFailure(error)
                self.chapterFailures[index] = failure
                if index == self.currentChapter {
                    self.chapterErrorText = failure.message
                }
                return false
            }
        }
        chapterTasks[index] = task
        let result = await task.value
        chapterTasks[index] = nil
        if result { markChapterPrepared(index) }
        return result
    }

    private func markChapterPrepared(_ index: Int) {
        chapterFailures[index] = nil
        if browserVerificationRequest?.chapter == index {
            browserVerificationRequest = nil
        }
    }

    private func makeChapterFailure(_ error: Error) -> ChapterLoadFailure {
        if let network = error as? BookSourceNetworkError,
           let verificationURL = network.websiteVerificationURL {
            return ChapterLoadFailure(message: network.localizedDescription,
                                      verificationURL: verificationURL)
        }
        let message = (error as? LocalizedError)?.errorDescription
            ?? error.localizedDescription
        return ChapterLoadFailure(message: message, verificationURL: nil)
    }

    private func pageRangesForPrepared(_ chapter: Int) -> [NSRange]? {
        if let cached = pageRanges[chapter] { return cached }
        ensureLayoutStoreLoaded()
        guard let stored = layoutStoreChapters[chapter], !stored.isEmpty else { return nil }
        // 校验缓存与新内容长度一致，防止净化规则变化后错位。
        if let styled = styledContents[chapter], let last = stored.last, NSMaxRange(last) > styled.length {
            return nil
        }
        pageRanges[chapter] = stored
        chapterStates[chapter] = .completed
        return stored
    }

    /// 兼容旧调用点：取当前排版参数下的分页范围。
    private func pageRanges(for chapter: Int) -> [NSRange]? {
        pageRangesForPrepared(chapter)
    }

    /// 限制内存中保留的章节数量，避免连续翻页无限累积。
    ///
    /// 窗口 ±4 章：翻回去的章节命中内存缓存时直接复用净化与排版结果；
    /// 窗口外章节回落到 ChapterLayoutStore 分页缓存（净化结果仍需重算，
    /// 但远程书正文缓存命中，成本可控）。
    private func trimCaches(around chapter: Int) {
        let keep = Set((chapter - 4)...(chapter + 4))
        contents = contents.filter { keep.contains($0.key) }
        styledContents = styledContents.filter { keep.contains($0.key) }
        pageRanges = pageRanges.filter { keep.contains($0.key) }
        chapterStates = chapterStates.filter { keep.contains($0.key) || $0.value != .completed }
    }

    // MARK: - 页面构建

    /// 查询任意章节任意页的快照（仿真翻页 UIPageViewController 数据源用）。
    ///
    /// 只读已准备好的章节（分页范围 + 正文 + 样式命中才返回），不发起网络、
    /// 不触发排版——数据源绝不能阻塞主线程；相邻章节未就绪时返回 nil，
    /// 翻页控制器会自然停在当前页边界。
    func snapshot(forChapter chapter: Int, page: Int) -> PageSnapshot? {
        guard chapters.indices.contains(chapter),
              let ranges = pageRanges(for: chapter),
              ranges.indices.contains(page) else { return nil }
        return makeSnapshot(chapter: chapter, page: page, ranges: ranges)
    }

    /// 指定章节的分页数（未就绪返回 nil，不触发准备）。
    func pageCount(forChapter chapter: Int) -> Int? {
        guard chapters.indices.contains(chapter) else { return nil }
        return pageRanges(for: chapter)?.count
    }

    /// 手势翻页完成后的轻量提交（同步、原子）。
    ///
    /// 与 `jumpTo` 的区别：翻页控制器只会在页面**已就绪**时把它交给系统，
    /// 所以这里不需要 prepareChapter、不需要递增 layoutGeneration。只移动页码、
    /// 刷新当前页并裁剪章节缓存；同步执行意味着没有 await 挂起点，
    /// 不会与显示状态竞争，也不需要串行队列。
    ///
    /// 这是「手势翻上一页后状态错乱」的根治点：之前复用 async jumpTo，
    /// 提交在挂起点前后被其他刷新穿插，VM 与系统显示页会短暂分叉。
    func commitUserTurn(chapter: Int, page: Int) {
        let targetChapter = min(max(chapter, 0), max(chapters.count - 1, 0))
        guard let ranges = pageRanges(for: targetChapter), !ranges.isEmpty else { return }
        let targetPage = min(max(page, 0), ranges.count - 1)
        guard targetChapter != currentChapter || targetPage != currentPage else { return }
        currentChapter = targetChapter
        preserveStoredChapterKey = false
        currentPage = targetPage
        if searchHighlight != nil { searchHighlight = nil }
        chapterErrorText = nil
        contentUnavailable = false
        refreshCurrentPage()
        trimCaches(around: targetChapter)
        saveProgress(immediate: false)
        prefetchNeighbors()
    }

    private func refreshCurrentPage() {
        loadParagraphCommentsIfNeeded()
        guard let ranges = pageRanges(for: currentChapter), !ranges.isEmpty else {
            // 正在准备或排版失败：保留上一页内容，避免闪成空白页。
            if currentSnapshot == nil {
                chapterPageCount = 0
                contentUnavailable = true
            }
            return
        }
        contentUnavailable = false
        currentPage = min(max(currentPage, 0), ranges.count - 1)
        chapterPageCount = ranges.count
        currentPageRange = ranges[currentPage]
        currentSnapshot = makeSnapshot(chapter: currentChapter, page: currentPage, ranges: ranges)
        updateProgress()
    }

    /// 章节第一页为「标题上边距」预留的顶部留白。
    /// 有 Logo 的章节由标题段前距负责（参照 Logo 下边缘），这里返回 0；
    /// 没有 Logo（TXT、纯文字 EPUB）时标题是文本首段，TextKit 会丢弃首段段前距，
    /// 因此改为在页面顶部留出这段空白。
    func firstPageTopInset(for chapter: Int) -> CGFloat {
        guard settings.showChapterTitle,
              let styled = styledContents[chapter] else { return 0 }
        return firstPageTopInset(forStyled: styled)
    }

    private func firstPageTopInset(forStyled styled: NSAttributedString) -> CGFloat {
        let info = ChapterHeaderMarker.headerInfo(in: styled)
        guard info.isMarked, !info.hasLogo else { return 0 }
        return CGFloat(max(0, settings.chapterTitle.titleTopSpacing))
    }

    /// 滚动模式使用同一段留白，保证两种阅读模式表现一致。
    var scrollTopInset: CGFloat {
        firstPageTopInset(for: currentChapter)
    }

    private func makeSnapshot(chapter: Int, page: Int, ranges: [NSRange]) -> PageSnapshot? {
        guard ranges.indices.contains(page),
              let content = contents[chapter],
              let styled = styledContents[chapter] else { return nil }
        let range = ranges[page]
        let chapterHighlights = highlights
            .filter { $0.chapterIndex == chapter }
            .map { (range: $0.range, colorHex: $0.colorHex) }
        let attributed = PageComposer.compose(pageRange: range,
                                              chapter: content,
                                              styled: styled,
                                              settings: settings,
                                              theme: theme,
                                              highlights: chapterHighlights,
                                              searchHighlight: searchHighlight)
        let commentMarkers = paragraphCommentMarkersForPage(chapter: chapter,
                                                            pageRange: range,
                                                            pageLength: attributed.length)
        let highlightKey = highlights.filter { $0.chapterIndex == chapter }.map { "\($0.location)-\($0.length)" }.joined(separator: ",")
        let searchKey = searchHighlight.map { "\($0.location)-\($0.length)" } ?? ""
        let commentKey = commentMarkers.map {
            "\($0.segmentID)-\($0.localLocation)-\($0.localLength)-\($0.count)"
        }.joined(separator: ",")
        // 版本必须包含页面尺寸：旋转后分页范围与正文区域都变了，
        // 若版本相同，UIPageViewController 会认为「还是同一页」而不重建宿主，
        // 继续显示旧尺寸切出来的正文 —— 表现为横屏丢行、返回上一页又正常。
        let version = "\(chapter)-\(page)|\(settings.layoutSignature)|\(Int(pageSize.width))x\(Int(pageSize.height))|\(theme.id)|\(chapterHighlights.count)|\(highlightKey)|\(searchKey)|\(purificationVersion)|r\(contentRevision)|pc\(commentKey)|cs\(settings.paragraphCommentStyle.rawValue)"
        return PageSnapshot(chapterIndex: chapter,
                            chapterCount: chapters.count,
                            pageIndex: page,
                            pageCount: ranges.count,
                            chapterTitle: content.title,
                            attributed: attributed,
                            version: version,
                            topInset: page == 0 ? firstPageTopInset(for: chapter) : 0,
                            paragraphCommentMarkers: commentMarkers)
    }

    private func updateProgress() {
        let chapterCount = max(chapters.count, 1)
        let pageFraction = chapterPageCount > 1 ? Double(currentPage) / Double(chapterPageCount) : 0
        progress = min(max((Double(currentChapter) + pageFraction) / Double(chapterCount), 0), 1)
    }

    // MARK: - 翻页

    func turnPage(forward: Bool) async {
        guard !chapters.isEmpty else { return }
        if forward {
            if currentPage + 1 < chapterPageCount {
                await jumpTo(chapter: currentChapter, page: currentPage + 1)
            } else if currentChapter + 1 < chapters.count {
                await jumpTo(chapter: currentChapter + 1, page: 0)
            }
        } else {
            if currentPage > 0 {
                await jumpTo(chapter: currentChapter, page: currentPage - 1)
            } else if currentChapter > 0 {
                guard await prepareChapter(currentChapter - 1) else { return }
                let count = pageRanges(for: currentChapter - 1)?.count ?? 1
                await jumpTo(chapter: currentChapter - 1, page: max(0, count - 1))
            }
        }
    }

    // MARK: - 插图

    /// 全屏查看：优先取更高分辨率的原图，取不到时由调用方沿用内联图。
    func fullScreenImage(for source: String?) async -> UIImage? {
        guard let source, !source.isEmpty else { return nil }
        return await document?.image(forResolvedKey: source,
                                     maxPixelSize: EPUBImageDecoder.fullScreenMaxPixelSize)
    }

    /// 关闭全屏查看后释放临时高清缓存。
    func releaseFullScreenImageCache() {
        document?.releaseFullScreenImages()
    }

    func jumpTo(chapter: Int, page: Int) async {
        let targetChapter = min(max(chapter, 0), max(chapters.count - 1, 0))
        layoutGeneration &+= 1
        let generation = layoutGeneration
        let prepared = await prepareChapter(targetChapter)
        guard generation == layoutGeneration else { return }
        guard prepared else {
            presentChapterFailure(chapter: targetChapter, characterOffset: nil)
            return
        }
        guard let ranges = pageRanges(for: targetChapter), !ranges.isEmpty else {
            showToast("这一段暂时无法显示")
            return
        }
        currentChapter = targetChapter
        preserveStoredChapterKey = false
        currentPage = min(max(page, 0), ranges.count - 1)
        if searchHighlight != nil { searchHighlight = nil }
        chapterErrorText = nil
        contentUnavailable = false
        refreshCurrentPage()
        trimCaches(around: targetChapter)
        saveProgress(immediate: false)
        prefetchNeighbors()
    }

    func jumpToLocation(chapter: Int, characterOffset: Int) async {
        let targetChapter = min(max(chapter, 0), max(chapters.count - 1, 0))
        layoutGeneration &+= 1
        let generation = layoutGeneration
        let prepared = await prepareChapter(targetChapter)
        guard generation == layoutGeneration else { return }
        guard prepared else {
            presentChapterFailure(chapter: targetChapter,
                                  characterOffset: characterOffset)
            return
        }
        guard let ranges = pageRanges(for: targetChapter), !ranges.isEmpty else {
            showToast("这一段暂时无法显示")
            return
        }
        let index = ranges.firstIndex(where: { NSLocationInRange(characterOffset, $0) })
            ?? ranges.firstIndex(where: { $0.location >= characterOffset })
            ?? (ranges.count - 1)
        currentChapter = targetChapter
        preserveStoredChapterKey = false
        currentPage = min(max(index, 0), ranges.count - 1)
        contentUnavailable = false
        refreshCurrentPage()
        trimCaches(around: targetChapter)
        saveProgress(immediate: false)
        prefetchNeighbors()
    }

    func jumpToTOCItem(_ item: TOCItem) async {
        if let chapter = item.chapterIndex {
            let offset = document?.location(forHref: item.href)?.characterOffset ?? 0
            await jumpToLocation(chapter: chapter, characterOffset: offset)
        }
    }

    /// 章节的稳定 ID（远程书）。目录高亮用，不依赖标题。
    func stableChapterKey(at index: Int) -> String? {
        document?.stableKey(forChapter: index)
    }

    func jumpToChapter(offset: Int) async {
        let target = currentChapter + offset
        guard target >= 0, target < chapters.count else { return }
        await jumpTo(chapter: target, page: 0)
    }

    func jumpToProgress(_ value: Double) async {
        guard !chapters.isEmpty else { return }
        let clamped = min(max(value, 0), 0.9999)
        let chapter = min(Int(clamped * Double(chapters.count)), chapters.count - 1)
        await jumpTo(chapter: chapter, page: 0)
    }

    func jump(to result: SearchResult) async {
        searchHighlight = NSRange(location: result.location, length: result.length)
        await jumpToLocation(chapter: result.chapterIndex, characterOffset: result.location)
    }

    /// 当前章排版失败时的重试入口（例如章节内容为空或分页异常）。
    func retryCurrentChapter() async {
        chapterErrorText = nil
        chapterFailures[currentChapter] = nil
        if browserVerificationRequest?.chapter == currentChapter {
            browserVerificationRequest = nil
        }
        chapterStates[currentChapter] = .pending
        pageRanges[currentChapter] = nil
        contents[currentChapter] = nil
        styledContents[currentChapter] = nil
        await relayout(anchor: nil, chapter: currentChapter)
    }

    /// 刷新当前章正文：绕过正文缓存重新请求书源，成功后再替换当前页面。
    ///
    /// 刷新期间保留旧页面与旧排版，失败不会把阅读页清空；成功后按刷新前的
    /// 字符锚点在新分页结果中重新定位，当前书籍和章节始终不变。
    func refreshCurrentChapter() async {
        guard !isRefreshingCurrentChapter,
              !isLoading,
              let document,
              chapters.indices.contains(currentChapter) else { return }

        let chapter = currentChapter
        let previousState = chapterStates[chapter] ?? .pending
        let anchor = ReaderChapterRefreshPosition.anchor(
            pageRange: currentPageRange,
            pendingAnchor: pendingAnchor,
            storedOffset: book.lastReadCharOffset,
            storedChapterMatches: currentChapter == book.lastReadChapter)

        isRefreshingCurrentChapter = true
        defer { isRefreshingCurrentChapter = false }

        do {
            let content = try await document.refreshContent(
                of: chapter,
                includeChapterTitle: settings.showChapterTitle)
            // 请求期间用户已经跳章：只让文档缓存拿到新正文，不改动当前阅读页。
            guard currentChapter == chapter else { return }

            let layoutPerformance = BookSourcePerformanceMonitor.shared.begin(
                stage: .textLayout,
                sourceID: book.remoteLink?.sourceURL ?? book.id.uuidString,
                bookName: book.title,
                chapterName: chapters[chapter].title,
                inputBytes: content.attributed.length)
            defer {
                let pageCount = pageRanges[chapter]?.count ?? 0
                BookSourcePerformanceMonitor.shared.end(
                    layoutPerformance,
                    outputBytes: pageCount * MemoryLayout<NSRange>.size,
                    nodeCount: pageCount)
            }
            let styled = TypographyRenderer(settings: settings,
                                            contentWidth: pageSize.width,
                                            contentHeight: pageSize.height).styled(content.attributed)
            let ranges = Paginator.pageRanges(
                for: styled,
                pageSize: pageSize,
                firstPageTopInset: firstPageTopInset(forStyled: styled))
            guard !ranges.isEmpty else { throw BookDocumentError.emptyChapter }

            layoutGeneration &+= 1
            contents[chapter] = content
            styledContents[chapter] = styled
            pageRanges[chapter] = ranges
            layoutStoreChapters[chapter] = ranges
            warmedLayouts[chapter] = nil
            chapterFailures[chapter] = nil
            if browserVerificationRequest?.chapter == chapter {
                browserVerificationRequest = nil
            }
            chapterErrorText = nil
            contentUnavailable = false
            let saved = ChapterLayoutStore.save(bookID: book.id,
                                                signature: layoutCacheSignature,
                                                chapter: chapter,
                                                ranges: ranges)
            chapterStates[chapter] = saved ? .completed : .failed
            cachedChapterIndexes.insert(chapter)
            contentRevision &+= 1

            if settings.readingMode == .paged {
                currentPage = ReaderChapterRefreshPosition.pageIndex(for: anchor, in: ranges)
                pendingAnchor = nil
                refreshCurrentPage()
                prefetchNeighbors()
                saveProgress(immediate: false)
            } else {
                pendingAnchor = anchor
            }
            showToast("已刷新")
        } catch is CancellationError {
            chapterStates[chapter] = previousState
        } catch {
            chapterStates[chapter] = previousState
            let failure = makeChapterFailure(error)
            chapterFailures[chapter] = failure
            if chapter == currentChapter {
                chapterErrorText = failure.message
                presentChapterFailure(chapter: chapter, characterOffset: anchor)
            }
        }
    }

    /// 站点验证完成后，从失败章节原处重试，不把用户丢回当前已缓存的上一章。
    func retryAfterWebsiteVerification(_ request: BrowserVerificationRequest) async {
        guard chapters.indices.contains(request.chapter) else { return }
        browserVerificationRequest = nil
        chapterFailures[request.chapter] = nil
        if let characterOffset = request.characterOffset {
            await jumpToLocation(chapter: request.chapter,
                                 characterOffset: characterOffset)
        } else if request.chapter == currentChapter {
            await retryCurrentChapter()
        } else {
            await jumpTo(chapter: request.chapter, page: 0)
        }
    }

    private func presentChapterFailure(chapter: Int, characterOffset: Int?) {
        guard let failure = chapterFailures[chapter] else { return }
        if let verificationURL = failure.verificationURL {
            browserVerificationRequest = BrowserVerificationRequest(
                chapter: chapter,
                url: verificationURL,
                characterOffset: characterOffset)
            showToast("需要完成网站验证")
        } else {
            showToast(failure.message)
        }
    }

    /// 手势开始翻页前确保相邻页已准备好。
    func prepareAdjacent(forward: Bool) async {
        if forward {
            if currentPage + 1 < chapterPageCount { return }
            guard currentChapter + 1 < chapters.count else { return }
            _ = await prepareChapter(currentChapter + 1)
        } else {
            if currentPage > 0 { return }
            guard currentChapter > 0 else { return }
            _ = await prepareChapter(currentChapter - 1)
        }
    }

    private func prefetchNeighbors() {
        neighborTask?.cancel()
        neighborTask = Task { [weak self] in
            guard let self else { return }
            await self.buildNeighborSnapshots()
        }
        scheduleChapterPreload()
    }

    // MARK: - 章节预缓存

    /// 按「高级设置 → 章节预缓存」的策略，把当前章之后的章节正文提前取回缓存，
    /// 并在取回后立即完成净化与排版预热（styled + 分页范围落盘），
    /// 用户翻到时 `prepareChapter` 直接命中内存缓存，零等待显示。
    ///
    /// - 当前章永远由 `prepareChapter` 加载，优先级高于预缓存（预缓存走
    ///   `withPreloadSlot`，正文请求在共享闸门里排在预缓存之前）；
    /// - 已有排版的章节直接跳过，不重复请求也不重复排版；
    /// - 翻章/换源/关书时 `cancelChapterPreload` 取消失效任务，只预缓存当前章之后的
    ///   `preloadCount` 章窗口，不会扩张到整本书；
    /// - 失败静默：预缓存任务失败不影响阅读，正常翻到该章时会按原链路重试。
    private func scheduleChapterPreload() {
        cancelChapterPreload()
        let runtime = BookSourceRuntime.shared
        guard runtime.preloadEnabled else { return }
        let count = runtime.chapterPreload
        guard count > 0 else { return }
        let generation = preloadGeneration
        let pageSize = self.pageSize
        let settings = self.settings
        let signature = self.layoutCacheSignature
        let startIndex = currentChapter + 1
        let endIndex = min(currentChapter + count, chapters.count - 1)
        guard startIndex <= endIndex, let document else { return }

        preloadSchedulerTask = Task { [weak self] in
            guard let self else { return }
            for index in startIndex...endIndex {
                guard generation == self.preloadGeneration,
                      runtime.preloadEnabled, count > 0 else { return }
                // 已有排版结果的章节无需预热。
                if self.pageRangesForPrepared(index) != nil { continue }
                let cached = await document.hasChapterCache(index)
                guard generation == self.preloadGeneration else { return }
                if cached {
                    self.cachedChapterIndexes.insert(index)
                } else {
                    let preloadStarted = Date()
                    let task = Task {
                        _ = await document.preloadChapter(index)
                    }
                    self.preloadTasks[index] = task
                    await task.value
                    guard generation == self.preloadGeneration else { return }
                    self.preloadTasks[index] = nil
                    let loaded = await document.hasChapterCache(index)
                    BookSourcePerformanceMonitor.shared.record(
                        stage: .chapterPreload,
                        sourceID: self.book.remoteLink?.sourceURL ?? self.book.id.uuidString,
                        bookName: self.book.title,
                        chapterName: self.chapters[index].title,
                        startedAt: preloadStarted,
                        outputBytes: loaded ? 1 : 0,
                        nodeCount: 1)
                    guard generation == self.preloadGeneration else { return }
                    self.cachedChapterIndexes.insert(index)
                }
                // 正文已就位：后台净化 + 排版预热，翻章时直接命中。
                self.warmLayout(for: index,
                                document: document,
                                pageSize: pageSize,
                                settings: settings,
                                signature: signature,
                                generation: generation)
            }
        }
    }

    /// 目录打开时批量刷新缓存状态（不阻塞：actor 内只读文件属性）。
    func refreshTOCCacheStates() async {
        guard let document else { return }
        let indexes = Array(0..<max(chapters.count, 0))
        guard !indexes.isEmpty else { return }
        var states = await document.chapterCacheStates(for: indexes)
        // 本地书默认全 true（协议默认实现）；远程书以真实查询为准。
        states[currentChapter] = true
        cachedChapterIndexes = Set(states.filter { $0.value }.map(\.key))
    }

    /// 排版预热：把预缓存正文构建成 styled 内容并落盘分页范围。
    /// 全部在后台执行，失败静默；generation 过期后结果直接丢弃，不会污染新章节。
    private func warmLayout(for index: Int,
                            document: BookDocument,
                            pageSize: CGSize,
                            settings: ReadingSettings,
                            signature: String,
                            generation: Int) {
        guard pageSize.width > 1 else { return }
        preloadTasks[index] = Task { [weak self] in
            guard let preview = await document.purifiedPreview(index) else { return }
            let title = await MainActor.run { self?.chapters[index].title ?? "" }
            let content = RemoteChapterMapper.content(chapterIndex: index,
                                                      title: title,
                                                      text: preview,
                                                      includeChapterTitle: self?.settings.showChapterTitle ?? true)
            let layoutStarted = Date()
            let styled = TypographyRenderer(settings: settings,
                                            contentWidth: pageSize.width,
                                            contentHeight: pageSize.height).styled(content.attributed)
            let inset = await MainActor.run { self?.firstPageTopInset(for: index) ?? 0 }
            let ranges = Paginator.pageRanges(for: styled,
                                              pageSize: pageSize,
                                              firstPageTopInset: inset)
            BookSourcePerformanceMonitor.shared.record(
                stage: .textLayout,
                sourceID: self?.book.remoteLink?.sourceURL ?? self?.book.id.uuidString ?? "",
                bookName: self?.book.title ?? "",
                chapterName: title,
                startedAt: layoutStarted,
                inputBytes: content.attributed.length,
                outputBytes: ranges.count * MemoryLayout<NSRange>.size,
                nodeCount: ranges.count)
            guard !ranges.isEmpty else { return }
            _ = ChapterLayoutStore.save(bookID: self?.book.id ?? UUID(),
                                        signature: signature,
                                        chapter: index,
                                        ranges: ranges)
            guard let self, generation == self.preloadGeneration else { return }
            self.warmedLayouts[index] = WarmedChapter(content: content,
                                                      styled: styled,
                                                      ranges: ranges)
            self.preloadTasks[index] = nil
        }
    }

    /// 取消全部在途预缓存任务。换章、换源、关书、设置关闭时调用。
    private func cancelChapterPreload() {
        preloadGeneration &+= 1
        preloadSchedulerTask?.cancel()
        preloadSchedulerTask = nil
        for task in preloadTasks.values { task.cancel() }
        preloadTasks.removeAll()
        warmedLayouts.removeAll()
    }

    private func buildNeighborSnapshots() async {
        // 下一页
        if let ranges = pageRanges(for: currentChapter), currentPage + 1 < ranges.count {
            nextSnapshot = makeSnapshot(chapter: currentChapter, page: currentPage + 1, ranges: ranges)
        } else if currentChapter + 1 < chapters.count {
            if await prepareChapter(currentChapter + 1),
               let ranges = pageRanges(for: currentChapter + 1), !ranges.isEmpty {
                nextSnapshot = makeSnapshot(chapter: currentChapter + 1, page: 0, ranges: ranges)
            } else {
                nextSnapshot = nil
            }
        } else {
            nextSnapshot = nil
        }

        if Task.isCancelled { return }

        // 上一页
        if currentPage > 0, let ranges = pageRanges(for: currentChapter) {
            previousSnapshot = makeSnapshot(chapter: currentChapter, page: currentPage - 1, ranges: ranges)
        } else if currentChapter > 0 {
            if await prepareChapter(currentChapter - 1),
               let ranges = pageRanges(for: currentChapter - 1), !ranges.isEmpty {
                previousSnapshot = makeSnapshot(chapter: currentChapter - 1, page: ranges.count - 1, ranges: ranges)
            } else {
                previousSnapshot = nil
            }
        } else {
            previousSnapshot = nil
        }
    }

    // MARK: - 进度保存

    private func saveProgress(immediate: Bool) {
        guard let context else { return }
        // 目录变了、原章节已不存在：当前落点是「替代章节」，写回书架会把原进度真的丢掉。
        // 等用户翻页/跳章（确定位置）后再记录，刷新目录也才有依据可迁移。
        guard !preserveStoredChapterKey else { return }
        let location = ReadingLocation(chapterIndex: currentChapter,
                                       pageIndex: currentPage,
                                       characterOffset: currentPageRange?.location ?? 0,
                                       scrollRatio: scrollRatio)
        let chapterKey = document?.stableKey(forChapter: currentChapter)
        let overall = progress
        saveTask?.cancel()
        if immediate {
            LibraryStore.saveProgress(location: location, progress: overall,
                                      chapterKey: chapterKey, in: book, context: context)
            progress = overall
        } else {
            saveTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 800_000_000)
                guard !Task.isCancelled, let self else { return }
                LibraryStore.saveProgress(location: location, progress: overall,
                                          chapterKey: chapterKey, in: self.book, context: context)
                self.progress = overall
            }
        }
    }

    // MARK: - 设置

    func applySettings(_ mutate: (inout ReadingSettings) -> Void) {
        var updated = settings
        mutate(&updated)
        appSettings?.defaults = updated
        applyUnifiedSettings(updated)
    }

    /// 统一设置源变更后同步到阅读器并按需重排。
    private func applyUnifiedSettings(_ newSettings: ReadingSettings) {
        guard newSettings != settings else { return }
        let oldSignature = settings.layoutSignature
        settings = newSettings
        if newSettings.layoutSignature != oldSignature {
            invalidatePagination(clearContent: true)
            layoutSignature = ""
            if availableSize.width > 1 {
                let anchor = pendingAnchor ?? currentPageRange?.location
                pendingAnchor = anchor
                updateLayout(availableSize: availableSize)
            }
        } else {
            refreshCurrentPage()
            prefetchNeighbors()
        }
    }

    func refreshForThemeChange() {
        refreshCurrentPage()
        prefetchNeighbors()
    }

    /// 设置面板直接修改 `settings` 后的提交：写入唯一数据源并按需重新排版。
    func commitLiveSettings() {
        appSettings?.defaults = settings
        let signature = settings.layoutSignature + "|\(Int(pageSize.width))x\(Int(pageSize.height))"
        if signature != layoutSignature {
            let anchor = pendingAnchor ?? currentPageRange?.location
            pendingAnchor = anchor
            layoutSignature = ""
            invalidatePagination(clearContent: true)
            if availableSize.width > 1 {
                updateLayout(availableSize: availableSize)
            }
        } else {
            refreshCurrentPage()
            prefetchNeighbors()
        }
    }

    /// 滚动模式：返回当前章节带主题颜色的富文本与起始字符偏移。
    func loadScrollChapter() async -> (content: NSAttributedString, offset: Int)? {
        guard await prepareChapter(currentChapter), let styled = styledContents[currentChapter] else { return nil }
        loadParagraphCommentsIfNeeded()
        let mutable = NSMutableAttributedString(attributedString: styled)
        PageComposer.applyColors(mutable, theme: theme)
        let offset = pendingAnchor
            ?? (currentChapter == storedAnchorChapter ? book.lastReadCharOffset : 0)
        return (mutable, max(0, offset))
    }

    // MARK: - 替换净化

    /// 阅读页更多菜单中的「段评」开关：按书籍独立持久化，关闭只隐藏气泡并取消请求，不清缓存。
    func setParagraphCommentsEnabled(_ enabled: Bool) {
        paragraphComments.setEnabled(enabled)
        paragraphCommentsEnabled = paragraphComments.isEnabled
        if enabled {
            loadParagraphCommentsIfNeeded()
        } else {
            paragraphCommentAnchors = []
            if currentSnapshot != nil { refreshCurrentPage() }
        }
    }

    private func loadParagraphCommentsIfNeeded() {
        guard paragraphComments.isEnabled,
              chapters.indices.contains(currentChapter),
              let content = contents[currentChapter] else { return }
        paragraphComments.load(link: book.remoteLink,
                               bookTitle: book.title,
                               author: book.author,
                               chapterIndex: currentChapter,
                               chapterHref: chapters[currentChapter].href,
                               chapterTitle: chapters[currentChapter].title,
                               includeChapterTitle: settings.showChapterTitle,
                               readerText: content.plainText)
    }

    private func paragraphCommentMarkersForPage(chapter: Int,
                                                pageRange: NSRange,
                                                pageLength: Int) -> [ParagraphCommentMarker] {
        guard paragraphComments.isEnabled,
              let reference = paragraphComments.currentReference,
              chapters.indices.contains(chapter),
              pageLength > 0 else { return [] }
        let chapterTitle = paragraphComments.currentChapterTitle.isEmpty
            ? chapters[chapter].title
            : paragraphComments.currentChapterTitle
        let pageEnd = NSMaxRange(pageRange)
        return paragraphCommentAnchors.compactMap { anchor in
            guard anchor.count > 0, anchor.length > 0 else { return nil }
            let paragraphEnd = anchor.location + anchor.length
            guard paragraphEnd > pageRange.location,
                  paragraphEnd <= pageEnd else { return nil }
            let localStart = max(0, anchor.location - pageRange.location)
            let localEnd = min(pageLength, paragraphEnd - pageRange.location)
            guard localEnd > localStart else { return nil }
            return ParagraphCommentMarker(bookID: book.id,
                                          reference: reference,
                                          segmentID: anchor.segmentID,
                                          localLocation: localStart,
                                          localLength: localEnd - localStart,
                                          paragraphText: anchor.paragraphText,
                                          count: anchor.count,
                                          isHot: anchor.isHot,
                                          chapterTitle: chapterTitle)
        }
    }

    /// 滚动模式直接渲染整章富文本，段评锚点与章节坐标一致。
    var chapterParagraphCommentMarkers: [ParagraphCommentMarker] {
        guard paragraphComments.isEnabled,
              let reference = paragraphComments.currentReference,
              chapters.indices.contains(currentChapter) else { return [] }
        let chapterTitle = paragraphComments.currentChapterTitle.isEmpty
            ? chapters[currentChapter].title
            : paragraphComments.currentChapterTitle
        return paragraphCommentAnchors.filter { $0.count > 0 && $0.length > 0 }.map {
            ParagraphCommentMarker(bookID: book.id,
                                   reference: reference,
                                   segmentID: $0.segmentID,
                                   localLocation: $0.location,
                                   localLength: $0.length,
                                   paragraphText: $0.paragraphText,
                                   count: $0.count,
                                   isHot: $0.isHot,
                                   chapterTitle: chapterTitle)
        }
    }

    /// 重新读取规则并应用到原始正文。返回规则指纹是否发生变化。
    @discardableResult
    private func refreshPurificationRules(force: Bool = false) -> Bool {
        guard let context else { return false }
        let payloads = purificationEnabled
            ? ReplacementRuleStore.enabledPayloads(bookID: book.id, context: context)
            : []
        let token = purificationEnabled ? ReplacementRuleStore.versionToken(payloads) : "disabled"
        guard force || token != purificationVersion else { return false }
        purificationVersion = token
        guard let document else { return false }
        if payloads.isEmpty {
            document.setTextPurifier(nil)
        } else {
            let engine = TextPurifierEngine(rules: payloads)
            document.setTextPurifier { text in engine.apply(to: text).text }
        }
        return true
    }

    /// 阅读页更多菜单中的「替换净化」开关：全局生效，并从原始内容重新排版。
    func setPurificationEnabled(_ enabled: Bool) {
        guard enabled != purificationEnabled else { return }
        purificationEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: Self.purificationEnabledKey)
        let anchor = currentPageRange?.location ?? pendingAnchor
        refreshPurificationRules(force: true)
        invalidatePagination(clearContent: true)
        layoutSignature = ""
        pendingAnchor = anchor
        if settings.readingMode == .paged, availableSize.width > 1 {
            let generation = layoutGeneration
            Task { await relayout(anchor: anchor, chapter: currentChapter, generation: generation) }
        }
    }

    /// 规则增删改后调用：从原始内容重新净化，并尽量停留在原章节与相近位置。
    func reloadPurification() {
        let anchor = currentPageRange?.location ?? pendingAnchor
        guard refreshPurificationRules() else { return }
        invalidatePagination(clearContent: true)
        layoutSignature = ""
        pendingAnchor = anchor
        guard settings.readingMode == .paged, availableSize.width > 1 else { return }
        let generation = layoutGeneration
        Task { await relayout(anchor: anchor, chapter: currentChapter, generation: generation) }
    }

    // MARK: - 批注

    func loadAnnotations() {
        guard let context else { return }
        let bookID = book.id
        highlights = (try? context.fetch(FetchDescriptor<Highlight>(predicate: #Predicate { $0.bookID == bookID }))) ?? []
        bookmarks = (try? context.fetch(FetchDescriptor<Bookmark>(predicate: #Predicate { $0.bookID == bookID }))) ?? []
        bookmarks.sort { $0.createdAt > $1.createdAt }
    }

    func addHighlight(localRange: NSRange, text: String, note: String = "") {
        guard let context, let pageRange = currentPageRange else { return }
        let global = NSRange(location: pageRange.location + localRange.location, length: localRange.length)
        let chapterText = contents[currentChapter]?.plainText as NSString?
        let selected = chapterText?.substring(with: global) ?? text
        LibraryStore.addHighlight(book: book,
                                  chapterIndex: currentChapter,
                                  location: global.location,
                                  length: global.length,
                                  text: selected,
                                  colorHex: theme.accent.hexString,
                                  note: note,
                                  context: context)
        loadAnnotations()
        refreshCurrentPage()
        showToast("已高亮")
    }

    func addBookmark() {
        guard let context, let snapshot = currentSnapshot, let pageRange = currentPageRange else { return }
        if bookmarks.contains(where: { $0.chapterIndex == currentChapter && abs($0.location - pageRange.location) < 2 }) {
            showToast("当前页已添加书签")
            return
        }
        let preview = snapshot.attributed.string
            .replacingOccurrences(of: "\n", with: " ")
            .trimmed
            .prefix(60)
        LibraryStore.addBookmark(book: book,
                                 chapterIndex: currentChapter,
                                 pageIndex: currentPage,
                                 location: pageRange.location,
                                 chapterTitle: snapshot.chapterTitle,
                                 preview: String(preview),
                                 context: context)
        loadAnnotations()
        showToast("已添加书签")
    }

    func deleteBookmark(_ bookmark: Bookmark) {
        guard let context else { return }
        context.delete(bookmark)
        try? context.save()
        loadAnnotations()
    }

    func deleteHighlight(_ highlight: Highlight) {
        guard let context else { return }
        context.delete(highlight)
        try? context.save()
        loadAnnotations()
        refreshCurrentPage()
    }

    func showToast(_ message: String) {
        toast = message
        toastTask?.cancel()
        toastTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 1_600_000_000)
            guard !Task.isCancelled else { return }
            self?.toast = nil
        }
    }

    // 滚动模式进度（由 ScrollReader 回写）
    var scrollRatio: Double = 0

    func updateScrollProgress(chapter: Int, ratio: Double) {
        scrollRatio = ratio
        currentChapter = min(max(chapter, 0), max(chapters.count - 1, 0))
        preserveStoredChapterKey = false
        let chapterCount = max(chapters.count, 1)
        let overall = (Double(currentChapter) + ratio) / Double(chapterCount)
        progress = min(max(overall, 0), 1)
        saveProgress(immediate: false)
    }

    // MARK: - 搜索

    func search(_ query: String, progress: @escaping (Double) -> Void) async -> [SearchResult] {
        guard let document else { return [] }
        return await document.search(query: query, progress: progress)
    }
}
