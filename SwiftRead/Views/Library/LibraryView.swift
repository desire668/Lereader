import SwiftUI
import SwiftData
import UniformTypeIdentifiers
import os

struct LibraryView: View {
    @Environment(\.modelContext) private var context
    @EnvironmentObject private var themeManager: ThemeManager
    @EnvironmentObject private var appSettings: AppSettings
    @EnvironmentObject private var openCenter: ExternalOpenCenter
    @Query(sort: \Book.addedDate, order: .reverse) private var books: [Book]

    @StateObject private var vm = LibraryViewModel()
    @StateObject private var chapterInfoStore = LibraryChapterInfoStore()
    /// 管理模式的全部选择状态（网格 / 列表共用一份）。
    @StateObject private var selection = LibrarySelectionModel()
    @State private var selectedBook: Book?
    @State private var showUIKitImporter = false
    @State private var deleteTarget: Book?
    @State private var renameTarget: Book?
    @State private var renameText = ""
    /// 下拉刷新是否正在进行（防止重复触发）。
    @State private var isRefreshingCatalogs = false
    /// 下拉刷新的进度（边完成边更新，让用户看到在动）。
    @State private var refreshProgress: RemoteCatalogBatchSummary?
    @State private var showBatchDeleteConfirm = false
    @State private var batchErrorMessage: String?
    @State private var isBatchBusy = false
    /// 当前被按住的书籍：只用于封面原地放大，松手即回弹。
    @State private var pressedBookID: UUID?
    /// 当前长按菜单对应的书籍。SwiftUI 复用网格/列表单元时，菜单闭包里的
    /// 旧书籍标识会残留，动作必须按本次真正按住的书来执行。
    @State private var contextMenuBookID: UUID?
    /// 详情页展示请求。每次打开都生成新令牌，避免 Sheet 复用上次书籍内容。
    @State private var detailRoute: BookDetailRoute?

    private var visibleBooks: [Book] { vm.visibleBooks(from: books) }

    /// 已选中的真实书籍对象（直接从全量书籍里按 ID 取，排序变化不影响）。
    private var selectedBooks: [Book] { books.filter { selection.selectedIDs.contains($0.id) } }

    private var accent: Color { Color(hex: appSettings.appAccentHex) }

    var body: some View {
        NavigationStack {
            ZStack {
                background.ignoresSafeArea()
                content
                if vm.isImporting { importOverlay }
            }
            // 底部批量操作栏用 safeAreaInset 固定：滚动内容会自动让出这块空间，
            // 不会遮挡书架最后一本书，同时自动适配 Home Indicator。
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if selection.isManaging {
                    batchBar
                }
            }
            .navigationTitle(selection.isManaging ? "书籍管理" : "闲阅")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { toolbarContent }
            // 管理模式下让出底部整条空间给批量操作栏，避免与 Tab 栏叠成两层。
            .toolbar(selection.isManaging ? .hidden : .visible, for: .tabBar)
            // 固定为常显抽屉：`.automatic` 会在切回本 Tab 时沿用一个「已收起」的偏移量，
            // 表现为搜索栏消失、必须下拉才重新出现（TabView 复用 NavigationStack 时的已知行为）。
            .searchable(text: $vm.searchText, placement: .navigationBarDrawer(displayMode: .always), prompt: "搜索书名、作者")
            // 证书签名 IPA 下 SwiftUI fileImporter 选择文件后回调不触发，
            // 改用 UIKit 原生选择器；文件先复制进沙盒再交给导入服务。
            // 暂存文件由选择器封装延迟清理，这里不能手动删（会与导入任务竞争）。
            .sheet(isPresented: $showUIKitImporter) {
                UIKitDocumentPicker(types: UIKitDocumentPicker.supportedTypes(),
                                    allowMultiple: true,
                                    onPick: { files in
                                        showUIKitImporter = false
                                        let urls = files.map(\.url)
                                        Task { await vm.importFiles(urls, context: context) }
                                    },
                                    onCancel: { showUIKitImporter = false })
            }
            .fullScreenCover(item: $selectedBook) { book in
                // 统一入口：漫画进漫画阅读器，小说仍走原来的 ReaderContainerView。
                ReaderLauncher(book: book)
                    .environmentObject(themeManager)
                    .environmentObject(appSettings)
                    .onDisappear {
                        for visibleBook in visibleBooks where visibleBook.isRemote {
                            chapterInfoStore.reload(for: visibleBook)
                        }
                    }
            }
            .sheet(item: $detailRoute) { route in
                BookDetailSheet(bookID: route.bookID)
                    .id(route.id)
                    .environmentObject(appSettings)
            }
            // 标题不写死：这个弹窗同时承载「导入结果」与「目录刷新结果」，
            // 固定成「导入提示」会让下拉刷新后的结果看起来像导入错误。
            .alert(vm.alertTitle, isPresented: Binding(get: { vm.alertMessage != nil },
                                                 set: { if !$0 { vm.alertMessage = nil } })) {
                Button("好") { vm.alertMessage = nil }
            } message: {
                Text(vm.alertMessage ?? "")
            }
            .alert("重命名", isPresented: Binding(get: { renameTarget != nil },
                                               set: { if !$0 { renameTarget = nil } })) {
                TextField("书名", text: $renameText)
                Button("保存") {
                    if let book = renameTarget {
                        LibraryStore.rename(book, to: renameText, context: context)
                    }
                    renameTarget = nil
                }
                Button("取消", role: .cancel) { renameTarget = nil }
            }
            .confirmationDialog(deleteTarget.map { "删除《\($0.title)》？" } ?? "删除",
                                isPresented: Binding(get: { deleteTarget != nil },
                                                     set: { if !$0 { deleteTarget = nil } }),
                                titleVisibility: .visible) {
                Button("删除书籍与阅读记录", role: .destructive) {
                    if let book = deleteTarget {
                        CoverImageCache.clear()
                        LibraryStore.delete(book, context: context)
                    }
                    deleteTarget = nil
                }
                Button("取消", role: .cancel) { deleteTarget = nil }
            } message: {
                Text("此操作不可撤销，书籍文件也会一并删除。")
            }
            .alert("删除所选书籍？", isPresented: $showBatchDeleteConfirm) {
                Button("取消", role: .cancel) {}
                Button("删除", role: .destructive) { performBatchDelete() }
            } message: {
                Text("确定删除已选择的 \(selection.count) 本书籍吗？删除后将无法在书架中继续阅读。")
            }
            .alert("操作失败", isPresented: Binding(get: { batchErrorMessage != nil },
                                                 set: { if !$0 { batchErrorMessage = nil } })) {
                Button("好") { batchErrorMessage = nil }
            } message: {
                Text(batchErrorMessage ?? "")
            }
            // 外部文件（文件 App「打开方式」、系统分享）统一由 ExternalOpenCenter 投递，
            // 无论当前停留在哪个 Tab，最终都走同一个导入服务。
            .task {
                await processPendingExternalFiles()
                await RemoteShelfService.repairNavigationTitles(books: books,
                                                                context: context)
                #if DEBUG
                // 两个免点击入口互斥：同时触发会让阅读器全屏页与详情 Sheet
                // 争抢同一个展示入口，表现为目录页和正文来回跳转。
                // 漫画入口：模拟器无法注入点击时，直接打开第一本漫画，
                // 用于验证漫画阅读器工具栏与设置面板。仅在启动参数开启时生效。
                if UserDefaults.standard.bool(forKey: "debugOpenFirstComic"),
                   let comic = books.first(where: {
                       $0.isRemote && ($0.remoteLink?.resolvedIsComic(
                           store: BookSourceStore.shared) ?? false)
                   }) {
                    selectedBook = comic
                } else if UserDefaults.standard.bool(forKey: "debugOpenRemoteDetail"),
                   let remote = books.first(where: { $0.isRemote }) {
                    // 远程详情入口：验证类型兜底控件。
                    detailRoute = BookDetailRoute(bookID: remote.id)
                }
                #endif
            }
            .onChange(of: openCenter.pending.count) { _, _ in
                Task { await processPendingExternalFiles() }
            }
            // 搜索 / 只看收藏会改变「当前展示范围」，选中集合随之收敛，
            // 保证批量操作的始终是用户眼前这些书。
            .onChange(of: vm.searchText) { _, _ in selection.prune(keeping: visibleBooks) }
            .onChange(of: vm.onlyFavorites) { _, _ in selection.prune(keeping: visibleBooks) }
            .onChange(of: books.count) { _, _ in selection.prune(keeping: visibleBooks) }
        }
        .tint(Color(hex: appSettings.appAccentHex))
    }

    /// 处理系统投递进来的文件：字体走字体注册，TXT/EPUB 走统一导入服务。
    private func processPendingExternalFiles() async {
        let files = openCenter.drain()
        guard !files.isEmpty else { return }
        for file in files {
            defer { file.remove() }
            await handleExternalFile(file.url)
        }
    }

    private func handleExternalFile(_ url: URL) async {        let ext = url.pathExtension.lowercased()
        if ["ttf", "otf", "ttc", "otc"].contains(ext) {
            if FontRegistry.shared.importFont(from: url) {
                vm.alertMessage = "字体已导入，可在阅读设置 → 排版 → 字体中选择"
            } else {
                vm.alertMessage = "字体导入失败，请确认文件为有效的 TTF/OTF 字体"
            }
            return
        }
        guard let book = await vm.importExternalFile(url, context: context) else { return }
        if let current = selectedBook {
            // 正在阅读同一本书时不打断；否则先关闭当前阅读再打开新书。
            if current.id == book.id { return }
            selectedBook = nil
            try? await Task.sleep(nanoseconds: 350_000_000)
        }
        open(book)
    }

    // MARK: - 内容

    /// 书架使用与设置页一致的系统分组背景，深色模式下为纯黑，不随阅读主题变化。
    private var background: some View {
        Color(uiColor: .systemGroupedBackground)
    }

    @ViewBuilder
    private var content: some View {
        if books.isEmpty {
            emptyState
        } else if visibleBooks.isEmpty {
            VStack(spacing: 12) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 28, weight: .light))
                    .foregroundStyle(.secondary)
                Text(vm.onlyFavorites ? "还没有收藏的书籍" : "没有找到匹配的书籍")
                    .font(.system(size: 14))
                    .foregroundStyle(.secondary)
            }
        } else if vm.layout == .grid {
            gridContent
        } else {
            listContent
        }
    }

    private var gridContent: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 104, maximum: 148), spacing: 22, alignment: .top)],
                      alignment: .leading,
                      spacing: 26) {
                ForEach(visibleBooks, id: \.id) { book in
                    gridCell(book)
                        .id(book.id)
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 6)
            .padding(.bottom, 40)
        }
        .refreshable { await refreshRemoteCatalogs() }
    }

    /// 远程书籍的来源书源是否已被删除。删除书源不删书，但要让用户看到原因。
    private func remoteSourceMissing(_ book: Book) -> Bool {
        guard book.isRemote, let link = book.remoteLink else { return false }
        return BookSourceStore.shared.source(url: link.sourceURL) == nil
    }

    /// 是否漫画书（书架网格给一个角标，不改变布局）。
    private func isComicBook(_ book: Book) -> Bool {
        guard book.isRemote, let link = book.remoteLink else { return false }
        return link.resolvedIsComic(store: BookSourceStore.shared)
    }

    private func gridCell(_ book: Book) -> some View {        let selected = selection.isSelected(book)
        let pressed = pressedBookID == book.id
        return VStack(alignment: .leading, spacing: 7) {
            BookCoverView(book: book)
                .aspectRatio(2.0 / 3.0, contentMode: .fit)
                .overlay {
                    if selection.isManaging && selected {
                        RoundedRectangle(cornerRadius: 11, style: .continuous)
                            .strokeBorder(accent, lineWidth: 2.5)
                    }
                }
                // 漫画角标：叠在封面右下角，不占用书名/作者/进度的布局空间。
                .overlay(alignment: .bottomTrailing) {
                    if isComicBook(book) {
                        Image(systemName: "photo.on.rectangle.angled")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(.white)
                            .padding(4)
                            .background(.black.opacity(0.45), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                            .padding(5)
                    }
                }
                // 原地放大只作用于封面：scaleEffect 不改变布局，
                // 下方书名、作者、进度不会被推着一起变大或位移。
                .scaleEffect(pressed ? 1.07 : 1)
                .shadow(color: .black.opacity(pressed ? 0.20 : 0), radius: 12, y: 6)
                .zIndex(pressed ? 1 : 0)
                // 长按菜单只挂在封面上：抬起预览只有封面，书名/作者/进度不跟着抬起。
                .contextMenu(if: !selection.isManaging) { bookContextMenu(book.id) }
            Text(book.title)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.primary)
                // 书名固定单行：两行会把作者与进度推下去，同一行书目的基线会错开。
                .lineLimit(1)
                .truncationMode(.tail)
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 4) {
                Text(book.displayAuthor)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 0)
                if remoteSourceMissing(book) {
                    Text("书源已删除")
                        .font(.system(size: 9.5))
                        .foregroundStyle(Color.orange)
                        .lineLimit(1)
                } else if book.hasStarted {
                    Text(book.progressLabel)
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
            }
        }
        .contentShape(Rectangle())
        .overlay(alignment: .topLeading) {
            if selection.isManaging {
                selectionBadge(selected)
                    .padding(6)
            }
        }
        .bookPressable(enabled: !selection.isManaging,
                       onChange: { setPressed(book, $0) })
        .onTapGesture { handleTap(book) }
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(.isButton)
        .animation(.easeOut(duration: 0.18), value: selected)
        .animation(.easeOut(duration: 0.18), value: selection.isManaging)
    }

    private var listContent: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                ForEach(visibleBooks, id: \.id) { book in
                    let selected = selection.isSelected(book)
                    let pressed = pressedBookID == book.id
                    BookListRow(book: book,
                                chapterInfo: chapterInfoStore.info(for: book.id),
                                isLoadingChapters: chapterInfoStore.isLoading(book.id),
                                chapterLoadFailed: chapterInfoStore.hasFailed(book.id),
                                isSelected: selection.isManaging && selected,
                                isPressed: pressed)
                        .id(book.id)
                        .background(selection.isManaging && selected ? accent.opacity(0.07) : Color.clear)
                        .overlay(alignment: .bottom) {
                            Rectangle()
                                .fill(Color(uiColor: .separator).opacity(0.5))
                                .frame(height: 0.5)
                                .padding(.leading, 104)
                        }
                        .overlay(alignment: .topLeading) {
                            if selection.isManaging {
                                selectionBadge(selected)
                                    .padding(.leading, 20)
                                    .padding(.top, 14)
                            }
                        }
                        .contentShape(Rectangle())
                        .bookPressable(enabled: !selection.isManaging,
                                       onChange: { setPressed(book, $0) })
                        .contextMenu(if: !selection.isManaging) { bookContextMenu(book.id) }
                        .onTapGesture { handleTap(book) }
                        .accessibilityAddTraits(.isButton)
                        .animation(.easeOut(duration: 0.18), value: selected)
                        .task { chapterInfoStore.load(for: book) }
                }
            }
            .padding(.top, 4)
            .padding(.bottom, 40)
        }
        .refreshable { await refreshRemoteCatalogs() }
    }

    // MARK: - 远程目录刷新

    /// 书架下拉刷新：检查所有远程小说与漫画是否有新章节。
    ///
    /// 只刷目录，不下载正文、不下载漫画图片 —— 实际取数走 M17 的
    /// `RemoteCatalogRefreshService`，这里只负责调度与结果反馈。
    private func refreshRemoteCatalogs() async {
        guard !isRefreshingCatalogs else { return }
        isRefreshingCatalogs = true
        refreshProgress = nil
        defer {
            isRefreshingCatalogs = false
            refreshProgress = nil
        }

        let summary = await RemoteCatalogBatchRefresh.run(books: books,
                                                          context: context,
                                                          onProgress: { partial in
            refreshProgress = partial
        })
        // 刷新完成后让书架的章节信息（章数 / 最新章节）跟着更新。
        for book in books where book.isRemote {
            chapterInfoStore.reload(for: book)
        }

        vm.alertTitle = "更新提示"
        vm.alertMessage = summary.message
        if !summary.failures.isEmpty {
            // 失败明细进日志，不堆在弹窗里（几十本失败会撑爆界面）。
            let detail = summary.failures.compactMap(\.failureDetail).joined(separator: "\n")
            Logger(subsystem: "com.swiftread.app", category: "CatalogRefresh")
                .error("批量目录刷新失败明细：\n\(detail, privacy: .public)")
        }
    }

    /// 单本刷新：不打开对比页，成功后直接提交并刷新书架章节信息。
    private func refreshRemoteCatalog(_ book: Book) async {
        do {
            let outcome = try await RemoteCatalogRefreshCoordinator.refresh(
                book: book,
                context: context
            )
            chapterInfoStore.reload(for: book)
            vm.alertTitle = "目录已更新"
            vm.alertMessage = "共 \(outcome.commit.chapterCount) 章"
        } catch let error as RemoteCatalogRefreshError {
            if case .cancelled = error { return }
            vm.alertTitle = "刷新目录失败"
            vm.alertMessage = error.errorDescription ?? "刷新失败"
        } catch is CancellationError {
            return
        } catch {
            vm.alertTitle = "刷新目录失败"
            vm.alertMessage = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
    }

    /// 管理模式下的圆形选择框：选中为强调色实心 + 白色勾选，未选中为中性描边。
    private func selectionBadge(_ selected: Bool) -> some View {
        ZStack {
            Circle()
                .fill(selected ? accent : Color.black.opacity(0.20))
            Circle()
                .strokeBorder(selected ? Color.white.opacity(0.95) : Color.white.opacity(0.9),
                              lineWidth: 1.4)
            if selected {
                Image(systemName: "checkmark")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(.white)
            }
        }
        .frame(width: 23, height: 23)
        .shadow(color: .black.opacity(0.22), radius: 2, y: 1)
        .transition(.scale.combined(with: .opacity))
    }

    // MARK: - 按压反馈与书籍菜单

    /// 按下用较高的刚度快速顶起，松手用较低阻尼回弹，做出图标按压的「弹一下」。
    private func setPressed(_ book: Book, _ pressing: Bool) {
        if pressing {
            contextMenuBookID = book.id
            withAnimation(.interpolatingSpring(stiffness: 360, damping: 26)) {
                pressedBookID = book.id
            }
        } else {
            guard pressedBookID == book.id else { return }
            withAnimation(.interpolatingSpring(stiffness: 240, damping: 15)) {
                pressedBookID = nil
            }
        }
    }

    /// 长按菜单用系统 contextMenu（动画与系统菜单一致，系统自带「取消」）。
    @ViewBuilder
    private func bookContextMenu(_ bookID: UUID) -> some View {
        let targetID = contextMenuBookID ?? bookID
        if let book = currentBook(targetID) {
            Button {
                guard let target = currentBook(contextMenuBookID ?? bookID) else { return }
                openDetail(target)
            } label: {
                Label("书籍详情", systemImage: "info.circle")
            }
            Button {
                guard let target = currentBook(contextMenuBookID ?? bookID) else { return }
                LibraryStore.toggleFavorite(target, context: context)
            } label: {
                Label(book.isFavorite ? "取消收藏" : "收藏",
                      systemImage: book.isFavorite ? "star.slash" : "star")
            }
            Button {
                guard let target = currentBook(contextMenuBookID ?? bookID) else { return }
                renameText = target.title
                renameTarget = target
            } label: {
                Label("重命名", systemImage: "pencil")
            }
            if book.isRemote {
                // 只有远程书籍能换源；TXT / EPUB 没有来源可换。
                Button {
                    guard let target = currentBook(contextMenuBookID ?? bookID) else { return }
                    Task { await refreshRemoteCatalog(target) }
                } label: {
                    Label("刷新目录", systemImage: "arrow.clockwise")
                }
            }
            Divider()
            Button(role: .destructive) {
                guard let target = currentBook(contextMenuBookID ?? bookID) else { return }
                deleteTarget = target
            } label: {
                Label("删除", systemImage: "trash")
            }
        }
    }

    private func currentBook(_ id: UUID) -> Book? {
        books.first { $0.id == id }
    }

    private var emptyState: some View {
        VStack(spacing: 18) {
            ZStack {
                RoundedRectangle(cornerRadius: 26, style: .continuous)
                    .fill(Color(hex: appSettings.appAccentHex).opacity(0.08))
                    .frame(width: 108, height: 108)
                Image(systemName: "books.vertical")
                    .font(.system(size: 44, weight: .ultraLight))
                    .foregroundStyle(Color(hex: appSettings.appAccentHex))
            }
            VStack(spacing: 6) {
                Text("书架还是空的")
                    .font(.system(size: 19, weight: .semibold))
                Text("从「文件」App 导入 TXT 或 EPUB 电子书\n开始一段安静的阅读")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .lineSpacing(3)
            }
            VStack(spacing: 10) {
                Button {
                    beginImport()
                } label: {
                    Label("导入电子书", systemImage: "plus")
                        .font(.system(size: 15, weight: .semibold))
                        .frame(width: 220)
                        .padding(.vertical, 13)
                        .background(Color(hex: appSettings.appAccentHex), in: Capsule())
                        .foregroundStyle(.white)
                }
                .buttonStyle(.plain)
            }
            .padding(.top, 4)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var importOverlay: some View {
        ZStack {
            Color.black.opacity(0.22).ignoresSafeArea()
            VStack(spacing: 14) {
                ProgressView(value: min(max(vm.importProgress, 0), 1))
                    .tint(Color(hex: appSettings.appAccentHex))
                    .frame(width: 200)
                Text(vm.importStatus)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(width: 200)
            }
            .padding(24)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .shadow(color: .black.opacity(0.18), radius: 20, y: 8)
        }
        .transition(.opacity)
    }

    // MARK: - 顶部工具栏

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        if selection.isManaging {
            ToolbarItem(placement: .topBarLeading) {
                Button {
                    exitManagement()
                } label: {
                    Text("完成")
                        .font(.system(size: 15, weight: .medium))
                }
            }

            // 管理模式仍保留视图切换，网格 / 列表共用同一份选中集合。
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    withAnimation(.easeInOut(duration: 0.25)) {
                        vm.layout = vm.layout == .grid ? .list : .grid
                    }
                } label: {
                    Image(systemName: vm.layout == .grid ? "list.bullet" : "square.grid.2x2")
                        .font(.system(size: 15, weight: .semibold))
                        .frame(width: 34, height: 34)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel(vm.layout == .grid ? "切换为列表视图" : "切换为网格视图")
            }

            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    withAnimation(.easeOut(duration: 0.18)) {
                        selection.toggleSelectAll(in: visibleBooks)
                    }
                } label: {
                    Text(selection.allSelected(in: visibleBooks) ? "取消全选" : "全选")
                        .font(.system(size: 15, weight: .medium))
                }
                .disabled(visibleBooks.isEmpty)
            }
        } else {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    withAnimation(.easeInOut(duration: 0.25)) {
                        vm.layout = vm.layout == .grid ? .list : .grid
                    }
                } label: {
                    Image(systemName: vm.layout == .grid ? "list.bullet" : "square.grid.2x2")
                        .font(.system(size: 15, weight: .semibold))
                        .frame(width: 34, height: 34)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel(vm.layout == .grid ? "切换为列表视图" : "切换为网格视图")
            }

            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Section("书架排序") {
                        ForEach(BookSortOrder.allCases) { order in
                            Button {
                                vm.sortOrder = order
                            } label: {
                                if vm.sortOrder == order {
                                    Label(order.title, systemImage: "checkmark")
                                } else {
                                    Text(order.title)
                                }
                            }
                        }
                    }

                    Section {
                        Button {
                            vm.onlyFavorites.toggle()
                        } label: {
                            Label(vm.onlyFavorites ? "显示全部书籍" : "只看收藏",
                                  systemImage: vm.onlyFavorites ? "star.slash" : "star")
                        }
                        Button {
                            beginImport()
                        } label: {
                            Label("导入书籍", systemImage: "square.and.arrow.down")
                        }
                        Button {
                            enterManagement()
                        } label: {
                            Label("书籍管理", systemImage: "checkmark.circle")
                        }
                        .disabled(books.isEmpty)
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 16, weight: .semibold))
                        .frame(width: 34, height: 34)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("展开书架菜单")
            }
        }
    }

    // MARK: - 底部批量操作栏

    private enum FavoriteBatchState: Equatable {
        /// 所选全部未收藏 → 执行「收藏」。
        case allUnfavorited
        /// 所选全部已收藏 → 执行「取消收藏」。
        case allFavorited
        /// 有收藏也有未收藏 → 明确提示「收藏所选」会把全部设为收藏。
        case mixed

        var title: String {
            switch self {
            case .allUnfavorited: return "收藏"
            case .allFavorited: return "取消收藏"
            case .mixed: return "收藏所选"
            }
        }

        var icon: String {
            switch self {
            case .allUnfavorited: return "star"
            case .allFavorited: return "star.slash"
            case .mixed: return "star"
            }
        }

        /// 该操作最终要把所选书籍设成什么状态。
        var target: Bool {
            self != .allFavorited
        }
    }

    private var favoriteBatchState: FavoriteBatchState {
        let selected = selectedBooks
        guard !selected.isEmpty else { return .allUnfavorited }
        let favorited = selected.filter(\.isFavorite).count
        if favorited == 0 { return .allUnfavorited }
        if favorited == selected.count { return .allFavorited }
        return .mixed
    }

    private var batchBar: some View {
        VStack(spacing: 0) {
            Divider()
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(selection.hasSelection ? "已选 \(selection.count) 本" : "未选择书籍")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.primary)
                    if let hint = batchHint {
                        Text(hint)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                batchButton(title: favoriteBatchState.title,
                            systemImage: favoriteBatchState.icon,
                            tint: accent,
                            enabled: selection.hasSelection && !isBatchBusy) {
                    applyFavoriteToSelection()
                }

                batchButton(title: "删除",
                            systemImage: "trash",
                            tint: .red,
                            enabled: selection.hasSelection && !isBatchBusy) {
                    showBatchDeleteConfirm = true
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 10)
            .padding(.bottom, 10)
        }
        .background(.regularMaterial, ignoresSafeAreaEdges: .bottom)
        .transition(.move(edge: .bottom).combined(with: .opacity))
    }

    private var batchHint: String? {
        guard selection.hasSelection else { return "点击书籍进行选择" }
        let selected = selectedBooks
        let favorited = selected.filter(\.isFavorite).count
        switch favoriteBatchState {
        case .mixed:
            return "其中 \(selected.count - favorited) 本未收藏，将全部收藏"
        case .allFavorited:
            return "所选均已收藏"
        case .allUnfavorited:
            return "所选均未收藏"
        }
    }

    private func batchButton(title: String,
                             systemImage: String,
                             tint: Color,
                             enabled: Bool,
                             action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: systemImage)
                    .font(.system(size: 12.5, weight: .semibold))
                Text(title)
                    .font(.system(size: 13, weight: .medium))
                    .lineLimit(1)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .background(tint.opacity(enabled ? 0.14 : 0.07), in: Capsule())
            .foregroundStyle(enabled ? tint : Color.secondary)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
    }

    // MARK: - 操作

    /// 唯一的导入入口：中间按钮与右上角菜单都调用它，
    /// 走 UIKit 选择器 + 沙盒复制 + 同一套导入服务。
    private func beginImport() {
        showUIKitImporter = true
    }

    private func open(_ book: Book) {
        selectedBook = book
    }

    /// 「书籍详情」入口。C1 只落菜单项，详情页在 C2 接入，
    /// 这里不打开阅读器，避免把「看详情」误当成「继续阅读」。
    private func openDetail(_ book: Book) {
        detailRoute = BookDetailRoute(bookID: book.id)
    }

    /// 管理模式点击书籍只切换选择，不进入阅读。
    private func handleTap(_ book: Book) {
        guard selection.isManaging else {
            open(book)
            return
        }
        withAnimation(.easeOut(duration: 0.16)) {
            selection.toggle(book)
        }
    }

    private func enterManagement() {
        withAnimation(.easeInOut(duration: 0.22)) {
            selection.enter()
        }
    }

    private func exitManagement() {
        withAnimation(.easeInOut(duration: 0.22)) {
            selection.exit()
        }
    }

    private func applyFavoriteToSelection() {
        let targets = selectedBooks
        guard !targets.isEmpty, !isBatchBusy else { return }
        isBatchBusy = true
        defer { isBatchBusy = false }

        let target = favoriteBatchState.target
        // 与单本收藏走同一个持久化入口，直接修改 Book.isFavorite 并保存。
        if !LibraryStore.setFavorite(target, for: targets, context: context) {
            batchErrorMessage = "收藏状态保存失败，请重试。"
        }
    }

    private func performBatchDelete() {
        let targets = selectedBooks
        guard !targets.isEmpty, !isBatchBusy else { return }
        isBatchBusy = true
        defer { isBatchBusy = false }

        let ids = Set(targets.map(\.id))
        CoverImageCache.clear()
        let saved = LibraryStore.delete(targets, context: context)

        // 正在阅读的书被删除时，一并关闭阅读界面，避免留下无效引用。
        if let current = selectedBook, ids.contains(current.id) {
            selectedBook = nil
        }
        // 统一行为：删除后退出管理模式并清空临时选择。
        exitManagement()

        if !saved {
            batchErrorMessage = "删除未能写入本地存储，请重试。"
        }
    }

}

private struct BookDetailRoute: Identifiable {
    let id = UUID()
    let bookID: UUID
}

/// 书籍详情 Sheet 的唯一入口。
///
/// 不把 SwiftData 模型直接交给 `sheet(item:)`：展示层只保存不可变路由，
/// 每次展示再用书籍 ID 读取当前记录，防止系统复用上次 Sheet 内容。
private struct BookDetailSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Query private var matches: [Book]

    init(bookID: UUID) {
        let targetID = bookID
        _matches = Query(filter: #Predicate<Book> { $0.id == targetID })
    }

    var body: some View {
        if let book = matches.first {
            Group {
                if book.isRemote {
                    RemoteShelfDetailView(book: book)
                } else {
                    BookDetailView(book: book)
                }
            }
            .id(book.id)
        } else {
            Color.clear
                .onAppear { dismiss() }
        }
    }
}

/// 按下即反馈、松手回弹；长按菜单由系统 contextMenu 负责。
private struct BookPressable: ViewModifier {
    let enabled: Bool
    let onChange: (Bool) -> Void

    func body(content: Content) -> some View {
        if enabled {
            // minimumDuration 设为无限：只取按下/松手状态，永远不会触发完成回调，
            // 与 contextMenu 的长按手势不冲突。
            content.onLongPressGesture(minimumDuration: .infinity,
                                       maximumDistance: 10,
                                       pressing: onChange,
                                       perform: {})
        } else {
            content
        }
    }
}

private extension View {
    func bookPressable(enabled: Bool,
                       onChange: @escaping (Bool) -> Void) -> some View {
        modifier(BookPressable(enabled: enabled, onChange: onChange))
    }

    /// 条件挂 contextMenu：管理模式下长按不弹书籍菜单。
    @ViewBuilder
    func contextMenu(if condition: Bool,
                     @ViewBuilder items: () -> some View) -> some View {
        if condition {
            self.contextMenu(menuItems: items)
        } else {
            self
        }
    }
}
