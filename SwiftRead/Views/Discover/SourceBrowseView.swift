import SwiftUI
import SwiftData

/// 单个书源的分类浏览页。
///
/// 分类、书籍、分页全部来自 `SourceBrowseViewModel`，只属于当前书源；
/// 页面不提供切换书源的入口，换书源要返回发现页重新选。
struct SourceBrowseView: View {
    let source: BookSource

    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var appSettings: AppSettings
    /// 从这里进入搜索时切到全局搜索 Tab，并把当前书源作为搜索范围带过去。
    @EnvironmentObject private var router: TabRouter
    @StateObject private var store = BookSourceStore.shared
    @StateObject private var vm: SourceBrowseViewModel

    @AppStorage("discover.layout") private var storedLayout: String = "grid"
    @State private var detailBook: RemoteBook?
    @State private var showDisabledAlert = false
    @State private var showCategoryPicker = false
    @State private var browserSource: BookSource?

    private var accent: Color { Color(hex: appSettings.appAccentHex) }
    private var isGrid: Bool { storedLayout == "grid" }

    init(source: BookSource) {
        self.source = source
        _vm = StateObject(wrappedValue: SourceBrowseViewModel(source: source))
    }

    var body: some View {
        ZStack {
            Color(uiColor: .systemGroupedBackground).ignoresSafeArea()

            if vm.isUnavailable {
                unavailableState
            } else {
                bookArea
            }
        }
        .navigationTitle(source.name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            // 三个按钮合并进一个 ToolbarItem，用 HStack 精确控制间距，
            // 避免系统默认的工具栏间距把中间的 inline 书源标题挤没。
            ToolbarItem(placement: .topBarTrailing) {
                HStack(spacing: 4) {
                    Button {
                        showCategoryPicker = true
                    } label: {
                        Image(systemName: "line.3.horizontal.decrease")
                            .font(.system(size: 15, weight: .semibold))
                            .frame(width: 34, height: 34)
                            .contentShape(Rectangle())
                    }
                    .disabled(vm.categories.isEmpty)
                    .accessibilityLabel("选择分类")
                    .accessibilityValue(vm.selectedCategory?.name ?? "")

                    Button {
                        withAnimation(.easeInOut(duration: 0.22)) {
                            storedLayout = isGrid ? "list" : "grid"
                        }
                    } label: {
                        Image(systemName: isGrid ? "list.bullet" : "square.grid.2x2")
                            .font(.system(size: 15, weight: .semibold))
                            .frame(width: 34, height: 34)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel(isGrid ? "切换为列表视图" : "切换为网格视图")

                    Button {
                        // 进入全局搜索，并默认只搜当前书源（用户可在搜索页改成全部书源）。
                        router.openSearch(scopedTo: source)
                    } label: {
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 15, weight: .semibold))
                            .frame(width: 34, height: 34)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel("在《\(source.name)》中搜索")
                }
            }
        }
        .task { await vm.start() }
        .onChange(of: store.sources) { _, _ in
            // 书源被禁用或删除：停止在途请求，提示并退回发现页。
            guard let live = store.source(id: source.id), live.enabled else {
                vm.markSourceUnavailable()
                showDisabledAlert = true
                return
            }
        }
        .alert("书源已停用", isPresented: $showDisabledAlert) {
            Button("返回发现页") { dismiss() }
        } message: {
            Text("《\(source.name)》已被停用或删除，已停止加载，不会自动重新启用。")
        }
        .sheet(item: $detailBook) { book in
            RemoteBookDetailView(book: book, source: source)
                .environmentObject(appSettings)
        }
        .sheet(isPresented: $showCategoryPicker) {
            categoryPickerSheet
        }
        .sheet(item: $browserSource) { source in
            SourceBrowserSheet(source: source)
        }
        .tint(accent)
    }

    // MARK: - 分类

    /// 分类选择面板：右上角按钮弹出，支持搜索，分类多也能快速定位。
    private var categoryPickerSheet: some View {
        SourceCategoryPickerSheet(categories: vm.categories,
                                  selectedName: vm.selectedCategory?.name,
                                  accent: accent,
                                  onSelect: { category in
                                      Task { await vm.select(category) }
                                  },
                                  onValueSelect: { category, value in
                                      Task { await vm.selectValue(category, value: value) }
                                  })
        .presentationDetents([.medium, .large])
    }

    // MARK: - 书籍

    @ViewBuilder
    private var bookArea: some View {
        if vm.categoriesLoading && vm.books.isEmpty {
            VStack(spacing: 12) {
                ProgressView().tint(accent)
                Text("正在读取分类…")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if vm.categories.isEmpty {
            if vm.categoriesFailed {
                VStack(spacing: 12) {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.system(size: 28, weight: .light))
                        .foregroundStyle(.orange)
                    Text("分类加载失败")
                        .font(.system(size: 15, weight: .medium))
                    Button("重试") {
                        Task { await vm.start() }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(accent)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                VStack(spacing: 10) {
                    Image(systemName: "square.grid.2x2")
                        .font(.system(size: 30, weight: .light))
                        .foregroundStyle(.secondary)
                    Text("该书源没有可用分类")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        } else if vm.isLoading && vm.books.isEmpty {
            VStack(spacing: 12) {
                ProgressView().tint(accent)
                Text("正在加载书籍…")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let message = vm.errorMessage, vm.books.isEmpty {
            errorState(message)
        } else if vm.books.isEmpty {
            emptyState
        } else if isGrid {
            gridView
        } else {
            listView
        }
    }

    private var gridView: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 104, maximum: 148), spacing: 22, alignment: .top)],
                      alignment: .leading,
                      spacing: 22) {
                ForEach(vm.books) { book in
                    Button {
                        detailBook = book
                    } label: {
                        VStack(alignment: .leading, spacing: 6) {
                            RemoteCoverView(urlString: book.coverURL,
                                            sourceID: book.sourceID,
                                            referer: book.bookURL)
                                .aspectRatio(2.0 / 3.0, contentMode: .fit)
                            Text(book.name)
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            Text(book.intro.isEmpty ? book.author : book.intro)
                                .font(.system(size: 10.5))
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                                .multilineTextAlignment(.leading)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    .buttonStyle(.plain)
                    .onAppear { vm.loadMoreIfNeeded(near: book) }
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 12)
            .padding(.bottom, 96)
            pagingFooter
        }
        .refreshable { await vm.reload() }
    }

    private var listView: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                ForEach(vm.books) { book in
                    Button {
                        detailBook = book
                    } label: {
                        HStack(alignment: .top, spacing: 12) {
                            RemoteCoverView(urlString: book.coverURL, compact: true,
                                            sourceID: book.sourceID, referer: book.bookURL)
                                .frame(width: 68, height: 96)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(book.name)
                                    .font(.system(size: 15, weight: .semibold))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                Text(book.displayAuthor)
                                    .font(.system(size: 12))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                if !book.kind.isEmpty {
                                    Text(book.kind)
                                        .font(.system(size: 11))
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                                Text(book.intro.isEmpty ? "暂无简介" : book.intro)
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)
                                    .multilineTextAlignment(.leading)
                                    .padding(.top, 1)
                            }
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 12)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .onAppear { vm.loadMoreIfNeeded(near: book) }

                    Divider().padding(.leading, 96)
                }
            }
            .padding(.top, 4)
            .padding(.bottom, 96)
            pagingFooter
        }
        .refreshable { await vm.reload() }
    }

    /// 分页底部状态：加载中一个小指示器，失败给重试；
    /// 没有更多时什么都不显示，不再发请求。
    @ViewBuilder
    private var pagingFooter: some View {
        if !vm.books.isEmpty && vm.hasMore {
            if vm.isLoadingMore {
                ProgressView()
                    .tint(accent)
                    .frame(maxWidth: .infinity)
                    .padding(.top, 18)
            } else if vm.nextPageError != nil {
                Button {
                    Task { await vm.retryNextPage() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 13, weight: .semibold))
                        .frame(width: 44, height: 28)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.bordered)
                .tint(accent)
                .frame(maxWidth: .infinity)
                .padding(.top, 12)
                .accessibilityLabel("重试加载下一页")
            }
        }
    }

    private func errorState(_ message: String) -> some View {
        VStack(spacing: 12) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 28, weight: .light))
                .foregroundStyle(.orange)
            Text("加载失败")
                .font(.system(size: 15, weight: .medium))
            Text(message)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
            Button("重试") {
                Task { await vm.reload() }
            }
            .buttonStyle(.borderedProminent)
            .tint(accent)
            if vm.browserVerificationSuggested {
                Button("打开源网址") {
                    browserSource = source
                }
                .buttonStyle(.bordered)
                .tint(accent)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var emptyState: some View {
        VStack(spacing: 10) {
            Image(systemName: "books.vertical")
                .font(.system(size: 30, weight: .light))
                .foregroundStyle(.secondary)
            Text("这个分类暂时没有书籍")
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
            Button("刷新") {
                Task { await vm.reload() }
            }
            .font(.system(size: 13))
            .foregroundStyle(accent)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var unavailableState: some View {
        VStack(spacing: 12) {
            Image(systemName: "antenna.radiowaves.left.and.right.slash")
                .font(.system(size: 30, weight: .light))
                .foregroundStyle(.secondary)
            Text(vm.sourceUnavailableReason ?? "该书源已不可用")
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
            Button("返回发现页") { dismiss() }
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(accent)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// 单个书源的分类选择面板。
///
/// 每个分组标题独立成卡片容器，组内固定四列展示分类按钮；
/// 分类较多时顶部出现搜索框，按名称即时过滤。
private struct SourceCategoryPickerSheet: View {
    let categories: [BookSourceCategory]
    let selectedName: String?
    let accent: Color
    let onSelect: (BookSourceCategory) -> Void
    let onValueSelect: (BookSourceCategory, String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var textCategory: BookSourceCategory?
    @State private var textValue = ""

    /// 分类足够多才显示搜索框，少量分类不值得多一层。
    private var showsSearch: Bool { categories.count > 12 }

    private var filtered: [BookSourceCategory] {
        guard !query.isEmpty else { return categories }
        return categories.filter { $0.name.localizedCaseInsensitiveContains(query) }
    }

    private let gridColumns = Array(
        repeating: GridItem(.flexible(), spacing: 8),
        count: 4
    )

    private var groups: [CategoryGroup] {
        var groups: [CategoryGroup] = []
        var currentTitle: String?
        var currentCategories: [BookSourceCategory] = []

        for category in filtered {
            if category.isGroupHeader {
                if currentTitle != nil || !currentCategories.isEmpty {
                    groups.append(CategoryGroup(id: groups.count,
                                                title: currentTitle,
                                                categories: currentCategories))
                }
                currentTitle = category.name
                currentCategories = []
            } else {
                currentCategories.append(category)
            }
        }

        if currentTitle != nil || !currentCategories.isEmpty {
            groups.append(CategoryGroup(id: groups.count,
                                        title: currentTitle,
                                        categories: currentCategories))
        }
        return groups
    }

    var body: some View {
        NavigationStack {
            Group {
                if showsSearch {
                    groupedGrid
                        .searchable(text: $query, prompt: "搜索分类")
                } else {
                    groupedGrid
                }
            }
            .navigationTitle("选择分类")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }
                }
            }
            .toolbarBackground(.visible, for: .navigationBar)
            .toolbarBackground(Color(uiColor: .systemGroupedBackground), for: .navigationBar)
        }
        .tint(accent)
        .alert(textCategory?.name ?? "",
               isPresented: Binding(get: { textCategory != nil },
                                    set: { if !$0 { textCategory = nil } })) {
            TextField("", text: $textValue)
            Button("取消", role: .cancel) {}
            Button("确定") {
                guard let category = textCategory else { return }
                onValueSelect(category, textValue)
                textCategory = nil
                dismiss()
            }
        }
    }

    private var groupedGrid: some View {
        ScrollView {
            LazyVStack(spacing: 14) {
                ForEach(groups) { group in
                    groupContainer(group)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
        .background(Color(uiColor: .systemGroupedBackground))
        .overlay {
            if filtered.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 30, weight: .light))
                        .foregroundStyle(.secondary)
                    Text("没有匹配的分类")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private func groupContainer(_ group: CategoryGroup) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            if let title = group.title {
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityAddTraits(.isHeader)
            }

            if !group.categories.isEmpty {
                LazyVGrid(columns: gridColumns, spacing: 8) {
                    ForEach(group.categories) { category in
                        categoryButton(category)
                    }
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            Color(uiColor: .secondarySystemGroupedBackground),
            in: RoundedRectangle(cornerRadius: 16, style: .continuous)
        )
    }

    @ViewBuilder
    private func categoryButton(_ category: BookSourceCategory) -> some View {
        switch category.control {
        case .select:
            selectButton(category)
        case .text:
            Button {
                textValue = category.selectedValue ?? ""
                textCategory = category
            } label: {
                categoryTile(category.displayTitle, isSelected: false)
            }
            .buttonStyle(.plain)
        default:
            standardButton(category)
        }
    }

    private func standardButton(_ category: BookSourceCategory) -> some View {
        let isSelected = category.isRequestable && selectedName == category.name
        return Button {
            onSelect(category)
            if category.isRequestable {
                dismiss()
            }
        } label: {
            categoryTile(category.displayTitle, isSelected: isSelected)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private func selectButton(_ category: BookSourceCategory) -> some View {
        Menu {
            ForEach(category.options, id: \.self) { option in
                Button {
                    onValueSelect(category, option)
                    dismiss()
                } label: {
                    if option == category.selectedValue {
                        Label(option, systemImage: "checkmark")
                    } else {
                        Text(option)
                    }
                }
            }
        } label: {
            categoryTile(category.displayTitle,
                         isSelected: false,
                         trailingSystemImage: "chevron.up.chevron.down")
        }
        .buttonStyle(.plain)
    }

    private func categoryTile(_ title: String,
                              isSelected: Bool,
                              trailingSystemImage: String? = nil) -> some View {
        HStack(spacing: 3) {
            Text(title)
                .font(.system(size: 13, weight: isSelected ? .semibold : .regular))
                .foregroundStyle(isSelected ? accent : Color.primary)
                .multilineTextAlignment(.center)
                .lineLimit(2)

            if let trailingSystemImage {
                Image(systemName: trailingSystemImage)
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.secondary)
            } else if isSelected {
                Image(systemName: "checkmark")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(accent)
                    .accessibilityHidden(true)
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, minHeight: 48)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(isSelected
                      ? accent.opacity(0.14)
                      : Color(uiColor: .tertiarySystemFill))
        )
        .overlay {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(isSelected ? accent.opacity(0.65) : Color.clear,
                              lineWidth: 1)
        }
        .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private struct CategoryGroup: Identifiable {
        let id: Int
        let title: String?
        let categories: [BookSourceCategory]
    }
}
