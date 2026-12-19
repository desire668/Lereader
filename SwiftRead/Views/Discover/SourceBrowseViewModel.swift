import Foundation
import Combine

/// 单个书源的分类 + 书籍浏览状态。
///
/// 每个书源页面一个实例：分类、选中分类、书籍、分页都只属于当前书源。
/// 分页状态按「分类」隔离存放（`pageStates`），切走再切回不丢页码、不重新请求；
/// 同时用代次令牌保证「旧请求不覆盖新页面」。
@MainActor
final class SourceBrowseViewModel: ObservableObject {
    typealias CategoriesLoader = (BookSource) async -> [BookSourceCategory]
    typealias BooksLoader = (BookSourceCategory, BookSource, Int, Bool) async throws -> [RemoteBook]
    typealias CategoryActionRunner = (BookSourceCategory, BookSource) async -> Void
    typealias CategoryValueRunner = (BookSourceCategory, String, BookSource) async -> Void

    /// 单个分类的分页状态：页码、已加载书籍、去重集合与翻页进度。
    ///
    /// 键是分类名（分类 id）；书籍去重用 `RemoteBook.id`（书源 + 地址/名作者），
    /// 不同书源的同名书不会被误伤。
    private struct CategoryPageState {
        var books: [RemoteBook] = []
        var loadedIDs: Set<String> = []
        /// 最后一次成功加载的页码；0 表示还没加载过第一页。
        var currentPage = 0
        var hasMore = true
        /// 下一页加载失败的原因（已有数据保留，等用户重试）。
        var nextPageError: String?
    }

    /// 当前书源（页面打开时的快照；是否仍启用由外部 `markSourceUnavailable()` 通知）。
    let source: BookSource

    @Published private(set) var categories: [BookSourceCategory] = []
    @Published private(set) var selectedCategory: BookSourceCategory?
    /// 当前分类已加载的全部书籍（= 选中分类的分页状态镜像）。
    @Published private(set) var books: [RemoteBook] = []
    @Published private(set) var isLoading = false
    /// 正在加载下一页（列表底部的小指示器）。
    @Published private(set) var isLoadingMore = false
    /// 当前分类是否还有下一页；false 后不再发任何请求。
    @Published private(set) var hasMore = true
    /// 下一页加载失败（已有数据保留，底部给出重试入口）。
    @Published private(set) var nextPageError: String?
    @Published private(set) var errorMessage: String?
    /// 403 只有在明确识别为 Cloudflare 挑战时才建议打开内置浏览器。
    @Published private(set) var browserVerificationSuggested = false
    @Published private(set) var categoriesLoading = false
    /// 分类本身取不到（与「分类下没有书」是两件事）。
    @Published private(set) var categoriesFailed = false
    /// 书源在使用过程中被禁用：停止请求、清空数据，由页面提示并返回。
    @Published private(set) var sourceUnavailableReason: String?

    private let categoriesLoader: CategoriesLoader
    private let booksLoader: BooksLoader
    private let categoryActionRunner: CategoryActionRunner
    private let categoryValueRunner: CategoryValueRunner
    private let defaults: UserDefaults
    /// 分类选择按书源稳定键记住，返回同一书源时恢复。
    private let categoryKey: String
    /// 每个分类一份分页状态，key 为分类名。
    private var pageStates: [String: CategoryPageState] = [:]
    /// 每次加载自增；旧请求回来时代次不符，直接丢弃。
    private var generation = 0

    init(source: BookSource,
         defaults: UserDefaults = .standard,
         categoriesLoader: @escaping CategoriesLoader = { source in
             await BookSourceService.shared.categoriesAsync(for: source)
         },
         booksLoader: @escaping BooksLoader = { category, source, page, force in
             try await BookSourceService.shared.books(in: category,
                                                       source: source,
                                                       page: page,
                                                       forceRefresh: force)
         },
         categoryActionRunner: @escaping CategoryActionRunner = { category, source in
             await BookSourceService.shared.performExploreAction(category.action ?? "",
                                                                   source: source)
         },
         categoryValueRunner: @escaping CategoryValueRunner = { category, value, source in
             await BookSourceService.shared.performExploreAction(
                 category.action ?? "",
                 source: source,
                 infoKey: category.name,
                 infoValue: value)
         }) {
        self.source = source
        self.defaults = defaults
        self.categoriesLoader = categoriesLoader
        self.booksLoader = booksLoader
        self.categoryActionRunner = categoryActionRunner
        self.categoryValueRunner = categoryValueRunner
        self.categoryKey = "discover.category.\(source.dedupeKey)"
    }

    var sourceID: UUID { source.id }
    var isUnavailable: Bool { sourceUnavailableReason != nil }

    // MARK: - 加载

    /// 首次进入：先取分类，再取选中分类的书。
    func start() async {
        guard !isUnavailable else { return }
        generation += 1
        let token = generation
        categoriesLoading = true
        errorMessage = nil
        browserVerificationSuggested = false
        categoriesFailed = false

        let loaded = await categoriesLoader(source)
        guard token == generation, !isUnavailable else { return }
        categoriesLoading = false
        categories = loaded

        guard !loaded.isEmpty else {
            selectedCategory = nil
            books = []
            return
        }
        // 分组标题（url 为空）只作分隔，不能作为请求分类。
        let requestable = loaded.filter(\.isRequestable)
        let storedName = defaults.string(forKey: categoryKey)
        let restored = storedName.flatMap { name in requestable.first { $0.name == name } }
        guard let category = restored ?? requestable.first else {
            selectedCategory = nil
            books = []
            return
        }
        await activate(category)
    }

    /// 分类切换：只换当前分类，不动书源。
    func select(_ category: BookSourceCategory) async {
        guard !isUnavailable else { return }
        switch category.control {
        case .button:
            await runExploreAction(category)
            return
        case .toggle:
            guard let next = nextToggleValue(for: category) else { return }
            await selectValue(category, value: next)
            return
        case .select, .text:
            return
        case .url:
            break
        }
        guard category.isRequestable, selectedCategory?.name != category.name else { return }
        await activate(category)
    }

    /// 选择 `select` 控件的选项或提交 `text` 控件的内容。
    /// 控件值先进入书源的 `infoMap`，再执行控件动作并重新求值分类。
    func selectValue(_ category: BookSourceCategory, value: String) async {
        guard !isUnavailable,
              category.control == .select
                || category.control == .toggle
                || category.control == .text else {
            return
        }
        await runExploreControl(category, alwaysReload: true) {
            await categoryValueRunner(category, value, source)
        }
    }

    private func nextToggleValue(for category: BookSourceCategory) -> String? {
        let values = category.options
        guard !values.isEmpty else { return nil }
        guard let current = category.selectedValue,
              let index = values.firstIndex(of: current) else {
            return values[0]
        }
        return values[(index + 1) % values.count]
    }

    /// 发现脚本里的按钮动作可能切换频道、筛选条件或折叠分组。
    /// 执行后重新求值分类；分类地址没变时保留当前书籍，避免无意义的重新请求。
    private func runExploreAction(_ category: BookSourceCategory) async {
        await runExploreControl(category, alwaysReload: false) {
            await categoryActionRunner(category, source)
        }
    }

    private func runExploreControl(_ category: BookSourceCategory,
                                   alwaysReload: Bool,
                                   operation: () async -> Void) async {
        let previous = selectedCategory
        generation += 1
        let token = generation
        await operation()
        guard token == generation, !isUnavailable else { return }

        let refreshed = await categoriesLoader(source)
        guard token == generation, !isUnavailable else { return }
        categories = refreshed
        let requestable = refreshed.filter(\.isRequestable)
        guard !requestable.isEmpty else {
            selectedCategory = nil
            books = []
            return
        }

        if !alwaysReload,
           let previous,
           let unchanged = requestable.first(where: {
               $0.name == previous.name && $0.url == previous.url
           }) {
            selectedCategory = unchanged
            return
        }

        pageStates.removeAll()
        let storedName = defaults.string(forKey: categoryKey)
        let target = previous.flatMap { previous in
            requestable.first { $0.name == previous.name }
        } ?? storedName.flatMap { name in
            requestable.first { $0.name == name }
        } ?? requestable.first
        if let target {
            await activate(target)
        } else {
            selectedCategory = nil
            books = []
        }
    }

    /// 下拉刷新 / 首页失败重试：重置当前分类的分页状态，强制重拉第一页。
    func reload() async {
        guard !isUnavailable else { return }
        if categories.isEmpty {
            await start()
            return
        }
        guard let category = selectedCategory else { return }
        generation += 1
        pageStates[category.name] = CategoryPageState()
        isLoading = false
        isLoadingMore = false
        nextPageError = nil
        hasMore = true
        await loadFirstPage(force: true)
    }

    /// 切换/恢复到某个分类：有分页状态就整份恢复（不重新请求），没有就加载第一页。
    private func activate(_ category: BookSourceCategory) async {
        guard !isUnavailable else { return }
        generation += 1
        selectedCategory = category
        defaults.set(category.name, forKey: categoryKey)
        isLoading = false
        isLoadingMore = false
        errorMessage = nil
        browserVerificationSuggested = false
        if let state = pageStates[category.name] {
            books = state.books
            hasMore = state.hasMore
            nextPageError = state.nextPageError
        } else {
            pageStates[category.name] = CategoryPageState()
            books = []
            hasMore = true
            nextPageError = nil
            await loadFirstPage(force: false)
        }
    }

    private func loadFirstPage(force: Bool) async {
        guard let category = selectedCategory, !isUnavailable else { return }
        generation += 1
        let token = generation
        isLoading = true
        errorMessage = nil
        browserVerificationSuggested = false

        do {
            let result = try await booksLoader(category, source, 1, force)
            guard token == generation, !isUnavailable else { return }
            isLoading = false
            let (fresh, ids) = Self.deduped(result, excluding: [])
            pageStates[category.name] = CategoryPageState(books: fresh,
                                                          loadedIDs: ids,
                                                          currentPage: 1,
                                                          hasMore: !fresh.isEmpty,
                                                          nextPageError: nil)
            books = fresh
            hasMore = !fresh.isEmpty
        } catch {
            guard token == generation, !isUnavailable else { return }
            isLoading = false
            if categories.isEmpty { categoriesFailed = true }
            errorMessage = error.localizedDescription
            browserVerificationSuggested =
                (error as? BookSourceNetworkError)?.suggestsBrowserVerification == true
        }
    }

    // MARK: - 无限滚动分页

    /// 列表项出现时调用：该项接近列表末尾就自动补拉下一页。
    ///
    /// 阈值取末尾 6 项，快速滑动也能提前触发；重复触发由 `isLoadingMore` 挡掉。
    func loadMoreIfNeeded(near book: RemoteBook) {
        guard hasMore, nextPageError == nil,
              !isLoading, !isLoadingMore, !isUnavailable else { return }
        guard let index = books.firstIndex(where: { $0.id == book.id }) else { return }
        guard index >= books.count - 6 else { return }
        Task { await loadMore() }
    }

    /// 请求下一页并增量追加（去重）。
    ///
    /// - `isLoadingMore` 为 true 时直接返回，不会产生并发重复请求。
    /// - 下一页为空（`emptyResult`）或整页都是已加载过的书 → 判定没有更多。
    /// - 真实失败 → 保留已有书籍，记录原因等用户重试。
    func loadMore() async {
        guard let category = selectedCategory, !isUnavailable else { return }
        guard hasMore, nextPageError == nil, !isLoading, !isLoadingMore else { return }
        guard let state = pageStates[category.name], state.currentPage > 0 else { return }
        let nextPage = state.currentPage + 1

        // 分类地址不随页码变化（没有 {{page}} / <首页,后续页> / JS 页码模板）：
        // 再请求只会拿到同一页，直接判定为单页分类，不发无效请求。
        // 展开后仍含 {{ 的说明是 JS 动态模板（如 {{page == 1 ? ...}}），
        // 实际请求地址会变，交给去重与空结果兜底判停。
        let currentExpanded = BookSourceService.shared.expandPage(category.url, page: state.currentPage, source: source)
        let nextExpanded = BookSourceService.shared.expandPage(category.url, page: nextPage, source: source)
        if nextExpanded == currentExpanded && !nextExpanded.contains("{{") {
            var settled = state
            settled.hasMore = false
            pageStates[category.name] = settled
            hasMore = false
            return
        }

        let token = generation
        isLoadingMore = true
        browserVerificationSuggested = false
        do {
            let result = try await booksLoader(category, source, nextPage, false)
            guard token == generation, !isUnavailable else { return }
            var updated = state
            let (fresh, ids) = Self.deduped(result, excluding: updated.loadedIDs)
            updated.loadedIDs = ids
            updated.books.append(contentsOf: fresh)
            updated.currentPage = nextPage
            // 下一页整页都是已加载过的书（站点重复返回）→ 到头了。
            updated.hasMore = !fresh.isEmpty
            updated.nextPageError = nil
            pageStates[category.name] = updated
            books = updated.books
            hasMore = updated.hasMore
            isLoadingMore = false
        } catch {
            guard token == generation, !isUnavailable else { return }
            isLoadingMore = false
            var updated = state
            if case BookSourceServiceError.emptyResult = error {
                // 下一页为空 = 没有更多，正常收尾，不算错误。
                updated.hasMore = false
                updated.currentPage = nextPage
                pageStates[category.name] = updated
                hasMore = false
            } else {
                // 保留已加载的书籍，只记录失败原因，等用户点重试。
                updated.nextPageError = error.localizedDescription
                pageStates[category.name] = updated
                nextPageError = updated.nextPageError
                browserVerificationSuggested =
                    (error as? BookSourceNetworkError)?.suggestsBrowserVerification == true
            }
        }
    }

    /// 底部重试入口：清掉失败标记后重新请求下一页。
    func retryNextPage() async {
        guard nextPageError != nil else { return }
        nextPageError = nil
        if let name = selectedCategory?.name, var state = pageStates[name] {
            state.nextPageError = nil
            pageStates[name] = state
        }
        await loadMore()
    }

    /// 单页结果去重：跳过 `excluding` 里已有的 id，同时压掉本页内部的重复。
    private static func deduped(_ result: [RemoteBook],
                                excluding loadedIDs: Set<String>) -> ([RemoteBook], Set<String>) {
        var ids = loadedIDs
        var fresh: [RemoteBook] = []
        for book in result where ids.insert(book.id).inserted {
            fresh.append(book)
        }
        return (fresh, ids)
    }

    // MARK: - 书源状态

    /// 书源被禁用或删除：立刻让在途请求失效，不再发送新请求。
    func markSourceUnavailable(reason: String = "该书源已停用，已停止加载。") {
        guard !isUnavailable else { return }
        generation += 1
        sourceUnavailableReason = reason
        isLoading = false
        isLoadingMore = false
        errorMessage = nil
        browserVerificationSuggested = false
        nextPageError = nil
        hasMore = false
        books = []
        categories = []
        selectedCategory = nil
        pageStates = [:]
    }
}
