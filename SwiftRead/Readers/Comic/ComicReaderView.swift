import SwiftUI
import SwiftData

/// 漫画阅读器。
///
/// 与小说阅读器的关系：**完全独立**。小说阅读器（`ReaderContainerView` / 分页 / PageCurl）
/// 一行都不改，漫画有自己的视图、手势与进度体系，二者只在书架入口处分流。
struct ComicReaderView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var context
    @Environment(\.colorScheme) private var colorScheme
    @EnvironmentObject private var appSettings: AppSettings
    /// 与小说阅读器共用同一套主题与玻璃外观：工具栏底色、描边、前景色
    /// 必须和正文工具栏完全一致，否则同一本书两种阅读器的观感会割裂。
    @EnvironmentObject private var themeManager: ThemeManager

    @StateObject private var vm: ComicReaderViewModel
    @State private var showChrome = true
    @State private var showCatalog = false
    @State private var showSettings = false
    @State private var showSourceSwitch = false
    @State private var hideTask: Task<Void, Never>?
    @State private var toast: String?
    /// 底栏进度条值（0...1），拖动期间与 vm 解耦，松手才跳转。
    @State private var sliderValue: Double = 0
    @State private var isSliding = false
    /// 换源 Sheet 收起后才重载，避免在弹层动画期间重建阅读状态。
    @State private var pendingSourceReload = false
    /// 滚动保护：滚动中与停止后 300ms 内的点击不切换工具栏。
    @State private var scrollGuard = ComicScrollGuard()

    init(book: Book,
         link: RemoteBookLink,
         source: BookSource,
         startChapter: Int? = nil,
         startChapterKey: String? = nil) {
        _vm = StateObject(wrappedValue: ComicReaderViewModel(book: book,
                                                             link: link,
                                                             source: source,
                                                             startChapterKey: startChapterKey))
        self.startChapter = startChapter
        self.startChapterKey = startChapterKey
    }

    private let startChapter: Int?
    private let startChapterKey: String?

    var body: some View {
        GeometryReader { proxy in
            // 整页 ignoresSafeArea 后 proxy.safeAreaInsets 会被清零，
            // 必须像小说阅读器一样从 window 直接取真实安全区，否则工具栏
            // 要么压到状态栏、要么浮在屏幕中间。
            let insets = stableInsets(fallback: proxy.safeAreaInsets)
            ZStack {
                // 漫画以图为主，背景固定深色：浅色底会在长图边缘露白，破坏沉浸感。
                Color.black.ignoresSafeArea()

                // 单击切换工具栏由各阅读器内部的 `ComicScrollTapBridge`
                // 挂到滚动视图上（见 ComicTapGesture.swift），内容层不再挂
                // 覆盖全屏的 SwiftUI 点击手势：滚动、惯性减速不会被判成点击，
                // 工具栏按钮也不受影响。
                content(size: proxy.size, insets: insets)

                if showChrome {
                    chrome(insets: insets)
                        .transition(.opacity)
                }

                if let toast {
                    toastView(toast)
                }
            }
            .onAppear {
                vm.attach(context: context)
                UIApplication.shared.isIdleTimerDisabled = true
                Task {
                    await vm.load()
                    // 稳定 ID 已在 load() 中定位；ID 对不上（目录已变化）或只传了索引时，
                    // 再按索引补一次跳章，避免退回上次阅读位置。
                    if let startChapter {
                        let matchedKey = startChapterKey.map { key in
                            vm.chapters.indices.contains(vm.currentChapter)
                                && vm.chapters[vm.currentChapter].id == key
                        } ?? false
                        if !matchedKey {
                            await vm.jump(to: startChapter, restart: true)
                        }
                    }
                    #if DEBUG
                    // 免点击调试入口：截图验证设置面板用。
                    if UserDefaults.standard.bool(forKey: "debugComicSettingsOpen") {
                        showSettings = true
                    }
                    #endif
                    scheduleAutoHide()
                }
            }
            .onDisappear {
                hideTask?.cancel()
                scrollGuard.cancel()
                vm.flushProgress()
                // 关书时停掉预取：否则退出阅读器后还在后台下图片。
                vm.stopPrefetch()
                UIApplication.shared.isIdleTimerDisabled = false
            }
            .onChange(of: showChrome) { _, visible in
                // 工具栏收起时面板一并关掉：否则面板会留在「展开」状态，
                // 下次唤出工具栏时突然又弹出来，看起来像 bug。
                if !visible { showSettings = false }
                scheduleAutoHide(visible: visible)
            }
        }
        // 与小说阅读器一致：整页忽略安全区（图片要铺满），
        // 但把 insets 显式传给工具栏自己加内边距 —— 这样顶栏不会压到状态栏，
        // 底栏也不会浮在屏幕中间。
        .ignoresSafeArea()
        .statusBarHidden(!showChrome)
        .sheet(isPresented: $showCatalog) {
            ComicCatalogSheet(chapters: vm.chapters,
                              currentIndex: vm.currentChapter) { index in
                showCatalog = false
                Task { await vm.jump(to: index) }
            }
            .environmentObject(appSettings)
        }
        .sheet(isPresented: $showSourceSwitch, onDismiss: {
            Task { await reloadAfterSourceSwitch() }
        }) {
            RemoteBookSourceSearchSheet(book: vm.book) {
                pendingSourceReload = true
            }
            .environmentObject(appSettings)
        }
        .tint(Color(hex: appSettings.appAccentHex))
    }

    /// 当前阅读主题：与小说阅读器同一套解析规则
    /// （夜间计划 → 跟随系统 → 手动选择），保证两边工具栏配色一致。
    private var theme: ReadingTheme {
        let id = appSettings.resolvedThemeID(for: appSettings.defaults,
                                             systemIsDark: colorScheme == .dark)
        return themeManager.theme(withID: id)
    }

    /// 工具栏玻璃外观（底色 / 描边 / 前景色），与小说正文工具栏同源。
    private var glass: ReaderGlassAppearance { theme.glassAppearance }

    /// 真实安全区。
    ///
    /// 外层 `.ignoresSafeArea()` 会把 `proxy.safeAreaInsets` 清零，
    /// 所以这里优先读 key window 的实际安全区，取不到才退回 proxy 值。
    /// 与 `ReaderContainerView.resolvedInsets` 同一策略。
    private func stableInsets(fallback: EdgeInsets) -> EdgeInsets {
        guard let window = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .flatMap({ $0.windows })
            .first(where: { $0.isKeyWindow }) else {
            return fallback
        }
        let insets = window.safeAreaInsets
        return EdgeInsets(top: max(insets.top, fallback.top),
                          leading: max(insets.left, fallback.leading),
                          bottom: max(insets.bottom, fallback.bottom),
                          trailing: max(insets.right, fallback.trailing))
    }

    // MARK: - 内容分流

    @ViewBuilder
    private func content(size: CGSize, insets: EdgeInsets) -> some View {
        if vm.isLoadingCatalog && vm.chapters.isEmpty {
            stateView(icon: "hourglass", message: "正在加载目录…")
        } else if let error = vm.errorMessage, vm.imageURLs.isEmpty {
            errorView(message: error)
        } else if vm.isLocked && !vm.previewUnlocked {
            lockedView
        } else if vm.isLoadingChapter && vm.imageURLs.isEmpty {
            stateView(icon: "photo.on.rectangle.angled", message: "正在加载本章图片…")
        } else if vm.imageURLs.isEmpty {
            stateView(icon: "photo", message: "本章没有可显示的图片")
        } else {
            switch vm.mode {
            case .vertical:
                ComicVerticalReader(vm: vm, size: size, insets: insets,
                                    scrollGuard: scrollGuard, onTap: toggleChrome)
                    .id(vm.chapterCacheKey)
            case .single:
                ComicPagedReader(vm: vm, horizontal: false, size: size, insets: insets,
                                 scrollGuard: scrollGuard, onTap: toggleChrome)
                    .id(vm.chapterCacheKey)
            case .horizontal:
                ComicPagedReader(vm: vm, horizontal: true, size: size, insets: insets,
                                 scrollGuard: scrollGuard, onTap: toggleChrome)
                    .id(vm.chapterCacheKey)
            }
        }
    }

    // MARK: - 状态页

    private func stateView(icon: String, message: String) -> some View {
        VStack(spacing: 14) {
            Image(systemName: icon)
                .font(.system(size: 34, weight: .light))
                .foregroundStyle(.white.opacity(0.7))
            Text(message)
                .font(.system(size: 14))
                .foregroundStyle(.white.opacity(0.8))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(Rectangle())
        // 加载 / 错误 / 受限状态没有滚动视图：点击仍按原规则切换工具栏，
        // 否则工具栏自动隐藏后无法唤出。
        .onTapGesture { toggleChrome() }
    }

    private func errorView(message: String) -> some View {
        VStack(spacing: 16) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 34, weight: .light))
                .foregroundStyle(.orange)
            Text(message)
                .font(.system(size: 13.5))
                .foregroundStyle(.white.opacity(0.85))
                .multilineTextAlignment(.center)
                .padding(.horizontal, 36)
            HStack(spacing: 12) {
                Button("重试") { Task { await vm.retryCurrentChapter() } }
                    .buttonStyle(.borderedProminent)
                Button("返回") { dismiss() }
                    .buttonStyle(.bordered)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(Rectangle())
        .onTapGesture { toggleChrome() }
    }

    /// VIP / 阅币受限章节：给出明确说明与重试入口，不做无意义自动重试。
    private var lockedView: some View {
        VStack(spacing: 16) {
            Image(systemName: "lock.fill")
                .font(.system(size: 34, weight: .light))
                .foregroundStyle(.orange)
            Text(vm.lockedNotice ?? ComicContentService.defaultLockedNotice)
                .font(.system(size: 13.5))
                .foregroundStyle(.white.opacity(0.85))
                .multilineTextAlignment(.center)
                .padding(.horizontal, 36)
            // 试看图存在时仍允许查看已解锁的部分。
            if !vm.imageURLs.isEmpty {
                Button("查看试看内容") {
                    vm.clearLockedStateForPreview()
                }
                .buttonStyle(.bordered)
            }
            Button("返回") { dismiss() }
                .font(.system(size: 13))
                .foregroundStyle(.white.opacity(0.7))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(Rectangle())
        .onTapGesture { toggleChrome() }
    }

    // MARK: - 工具栏

    /// 工具栏布局对齐小说阅读器：
    /// - 顶栏与底栏各自贴安全区边缘，只在玻璃外留 12pt 边距；
    /// - 玻璃圆角、底色、描边全部走 `readerGlass`，与正文工具栏同源。
    private func chrome(insets: EdgeInsets) -> some View {
        VStack(spacing: 0) {
            topBar(insets: insets)
            if showSettings {
                settingsPanel
                    .padding(.top, 10)
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }
            Spacer(minLength: 0)
            bottomBar(insets: insets)
        }
    }

    /// 顶栏：返回、目录、居中书名/章节、右侧封面按钮（点开设置面板）。
    private func topBar(insets: EdgeInsets) -> some View {
        HStack(alignment: .center, spacing: 12) {
            barButton("chevron.left") { dismiss() }
                .accessibilityLabel("返回")

            barButton("list.bullet") { showCatalog = true }
                .accessibilityLabel("目录")

            Spacer(minLength: 6)

            VStack(spacing: 1) {
                Text(vm.book.title)
                    .font(.system(size: 15, weight: .semibold))
                    .lineLimit(1)
                Text(vm.chapterTitle)
                    .font(.system(size: 11))
                    .foregroundStyle(glass.secondaryForeground)
                    .lineLimit(1)
            }

            Spacer(minLength: 6)

            Button {
                withAnimation(.easeInOut(duration: 0.22)) { showSettings = true }
                hideTask?.cancel()
            } label: {
                coverThumb
            }
            .buttonStyle(.plain)
            .accessibilityLabel("阅读设置")
        }
        .foregroundStyle(glass.foreground)
        .padding(.horizontal, 16)
        .frame(height: 54)
        .readerGlass(in: RoundedRectangle(cornerRadius: 18, style: .continuous), appearance: glass)
        .padding(.horizontal, 12)
        .padding(.top, insets.top + 6)
        .animation(.easeInOut(duration: 0.24), value: glass)
    }

    /// 顶栏按钮：与小说工具栏同尺寸、同交互。
    private func barButton(_ icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 16, weight: .semibold))
                .frame(width: 34, height: 34)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    /// 右上角封面缩略图：圆形小图，点击展开设置面板。
    private var coverThumb: some View {
        Group {
            if let image = CoverImageCache.image(for: vm.book) {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                Color.black.opacity(0.55)
                    .overlay {
                        Image(systemName: "photo")
                            .font(.system(size: 13, weight: .light))
                            .foregroundStyle(glass.secondaryForeground)
                    }
            }
        }
        .frame(width: 34, height: 34)
        .clipShape(Circle())
        .overlay {
            Circle().strokeBorder(glass.border, lineWidth: 1)
        }
        .contentShape(Circle())
    }

    // MARK: - 设置面板

    /// 右上角封面按钮展开的设置面板：书籍信息 + 刷新 / 刷新目录 / 换源 / 翻页模式。
    ///
    /// 刻意不含「登录」：当前架构没有网页登录能力，放一个点不动的按钮只会误导用户。
    private var settingsPanel: some View {
        VStack(alignment: .leading, spacing: 16) {
            infoCard
            actionRow
            modeSection
        }
        .foregroundStyle(glass.foreground)
        .padding(16)
        // 面板必须按内容自适应高度：外层是 VStack + Spacer 布局，
        // 不加 fixedSize 会被拉伸到占满剩余空间，中间出现大片空白。
        .fixedSize(horizontal: false, vertical: true)
        // 与顶栏/底栏同一套玻璃：白天的浅色主题下自动变成浅色玻璃，
        // 不再固定写死深色底，避免和正文工具栏两种观感。
        .readerGlass(in: RoundedRectangle(cornerRadius: 22, style: .continuous), appearance: glass)
        .padding(.horizontal, 12)
        .animation(.easeInOut(duration: 0.24), value: glass)
    }

    /// 书籍信息卡：封面 + 书名 / 作者 / 配置 / 模式 / 进度。
    private var infoCard: some View {
        HStack(alignment: .top, spacing: 13) {
            Group {
                if let image = CoverImageCache.image(for: vm.book) {
                    Image(uiImage: image).resizable().scaledToFill()
                } else {
                    glass.border
                        .overlay {
                            Image(systemName: "photo")
                                .font(.system(size: 18, weight: .light))
                                .foregroundStyle(glass.secondaryForeground)
                        }
                }
            }
            .frame(width: 66, height: 90)
            .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))

            VStack(alignment: .leading, spacing: 6) {
                Text(vm.book.title)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(glass.foreground)
                    .lineLimit(1)
                Text(vm.book.displayAuthor)
                    .font(.system(size: 12))
                    .foregroundStyle(glass.secondaryForeground)
                    .lineLimit(1)

                infoTag(icon: "person.text.rectangle", text: "配置 \(vm.source.name)")
                infoTag(icon: "rectangle.on.rectangle", text: "模式 \(vm.mode.displayTitle)")
                infoTag(icon: "chart.bar", text: "进度 \(vm.currentChapter + 1) / \(vm.chapters.count)")
            }
            Spacer(minLength: 0)
        }
    }

    private func infoTag(icon: String, text: String) -> some View {
        HStack(spacing: 5) {
            Image(systemName: icon).font(.system(size: 9.5, weight: .medium))
            Text(text).font(.system(size: 11)).lineLimit(1)
        }
        .foregroundStyle(glass.secondaryForeground)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(glass.border, in: Capsule())
    }

    /// 四个动作：刷新本章 / 刷新目录 / 换源 / 目录。
    private var actionRow: some View {
        HStack(spacing: 0) {
            panelAction("arrow.clockwise", "刷新") {
                Task {
                    await vm.refreshChapter()
                    showToast("已刷新本章")
                }
            }
            panelAction("list.bullet.indent", "刷新目录") {
                Task {
                    if await vm.refreshCatalog() {
                        showToast("目录已更新")
                    } else {
                        showToast(vm.errorMessage ?? "刷新目录失败")
                    }
                }
            }
            panelAction("arrow.2.squarepath", "换源") {
                withAnimation(.easeInOut(duration: 0.18)) { showSettings = false }
                showSourceSwitch = true
            }
            panelAction("list.bullet", "目录") {
                withAnimation(.easeInOut(duration: 0.18)) { showSettings = false }
                showCatalog = true
            }
        }
    }

    private func panelAction(_ icon: String, _ title: String,
                             action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 7) {
                Image(systemName: icon)
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(glass.foreground)
                    .frame(width: 38, height: 38)
                    .background(glass.border, in: Circle())
                Text(title)
                    .font(.system(size: 11))
                    .foregroundStyle(glass.foreground)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    /// 翻页模式：三种模式横向排列，当前项高亮。
    private var modeSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("翻页模式")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(glass.secondaryForeground)

            HStack(spacing: 8) {
                ForEach(ComicReadingMode.allCases) { mode in
                    Button {
                        withAnimation(.easeInOut(duration: 0.18)) { vm.mode = mode }
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: mode.icon)
                                .font(.system(size: 12.5, weight: .medium))
                            Text(mode.displayTitle)
                                .font(.system(size: 12, weight: mode == vm.mode ? .semibold : .medium))
                        }
                        .foregroundStyle(mode == vm.mode ? glass.tint : glass.secondaryForeground)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 9)
                        .background(
                            mode == vm.mode
                                ? AnyShapeStyle(glass.foreground.opacity(0.16))
                                : AnyShapeStyle(glass.border),
                            in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                        )
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    /// 底栏：章节名 + 页码、进度条、左右翻页。
    ///
    /// 布局与配色对齐小说阅读器：贴安全区底部、玻璃圆角与底色同源，
    /// 不再固定写死深色卡片。
    private func bottomBar(insets: EdgeInsets) -> some View {
        VStack(spacing: 12) {
            HStack {
                Text(vm.chapterTitle)
                    .font(.system(size: 12, weight: .medium))
                    .lineLimit(1)
                Spacer(minLength: 8)
                Text(vm.pageIndicator)
                    .font(.system(size: 11))
                    .foregroundStyle(glass.secondaryForeground)
                    .monospacedDigit()
            }
            .foregroundStyle(glass.foreground)

            HStack(spacing: 10) {
                Button {
                    Task { await vm.turnPage(-1) }
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(glass.secondaryForeground)
                        .frame(width: 32, height: 32)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .opacity(canTurnBack ? 1 : 0.35)
                .disabled(!canTurnBack)
                .accessibilityLabel("上一张")

                // 进度条：拖动即跳到对应图片。单页/左右与纵向共用同一套页码。
                Slider(value: Binding(get: { sliderValue },
                                      set: { sliderValue = $0 }),
                       in: 0...1,
                       onEditingChanged: { editing in
                           isSliding = editing
                           if !editing { applySlider() }
                       })
                    .tint(theme.accent)

                Button {
                    Task { await vm.turnPage(1) }
                } label: {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(glass.secondaryForeground)
                        .frame(width: 32, height: 32)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .opacity(canTurnForward ? 1 : 0.35)
                .disabled(!canTurnForward)
                .accessibilityLabel("下一张")
            }
        }
        .foregroundStyle(glass.foreground)
        .padding(.horizontal, 18)
        .padding(.top, 14)
        .padding(.bottom, 10)
        .readerGlass(in: RoundedRectangle(cornerRadius: 22, style: .continuous), appearance: glass)
        .padding(.horizontal, 12)
        .padding(.bottom, insets.bottom + 6)
        .animation(.easeInOut(duration: 0.24), value: glass)
        .onChange(of: vm.currentImage) { _, _ in syncSlider() }
        .onChange(of: vm.imageURLs.count) { _, _ in syncSlider() }
        .onChange(of: vm.currentChapter) { _, _ in
            isSliding = false
            syncSlider()
        }
        .onAppear { syncSlider() }
    }

    private var canTurnBack: Bool {
        vm.currentImage > 0 || vm.hasPreviousChapter
    }

    private var canTurnForward: Bool {
        vm.currentImage < vm.imageURLs.count - 1 || vm.hasNextChapter
    }

    private func syncSlider() {
        guard !isSliding else { return }
        let count = vm.imageURLs.count
        sliderValue = count > 1 ? Double(vm.currentImage) / Double(count - 1) : 0
    }

    private func applySlider() {
        let count = vm.imageURLs.count
        guard count > 1 else { return }
        let target = Int((sliderValue * Double(count - 1)).rounded())
        vm.jumpToImage(min(max(target, 0), count - 1))
    }

    // MARK: - 交互

    private func toggleChrome() {
        // 设置面板展开时，点正文先收起面板而不是整条工具栏。
        if showSettings {
            withAnimation(.easeInOut(duration: 0.18)) { showSettings = false }
            return
        }
        withAnimation(.easeInOut(duration: 0.2)) { showChrome.toggle() }
    }

    /// 换源成功后按新来源重载。
    ///
    /// `RemoteBookSourceSearchSheet` 已经把 `book.remoteLinkData` 改写为目标书源，
    /// 这里用新的 link / source 重建阅读器状态并重新取目录与正文。
    private func reloadAfterSourceSwitch() async {
        guard pendingSourceReload else { return }
        pendingSourceReload = false
        guard let newLink = vm.book.remoteLink,
              let newSource = newLink.source(in: BookSourceStore.shared.sources) else {
            showToast("换源后找不到目标书源")
            return
        }
        await vm.switchSource(link: newLink, source: newSource)
        showToast("已换源：\(newSource.name)")
    }

    private func scheduleAutoHide(visible: Bool = true) {
        hideTask?.cancel()
        // 设置面板展开时不自动隐藏：用户正在面板里操作，收起工具栏会连面板一起消失。
        guard visible, !showSettings else { return }
        hideTask = Task {
            // 漫画阅读常要停下来看细节，工具栏比小说留得久一些。
            #if DEBUG
            // 截图验证用：开启后工具栏不自动隐藏。
            if UserDefaults.standard.bool(forKey: "debugComicChromeStay") { return }
            #endif
            try? await Task.sleep(nanoseconds: 6_000_000_000)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                hideChromeIfIdle()
            }
        }
    }

    /// 收起工具栏；滚动保护期内不收起，等这一轮滚动结束再重新计时，
    /// 保证滚动不会改变工具栏的显示状态。
    private func hideChromeIfIdle() {
        guard !showSettings else { return }
        guard !scrollGuard.isProtected else {
            scrollGuard.onSettle = { [self] in scheduleAutoHide(visible: showChrome) }
            return
        }
        withAnimation(.easeInOut(duration: 0.2)) { showChrome = false }
    }

    private func showToast(_ text: String) {
        withAnimation(.easeInOut(duration: 0.15)) { toast = text }
        Task {
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            await MainActor.run {
                withAnimation(.easeInOut(duration: 0.2)) { toast = nil }
            }
        }
    }

    private func toastView(_ text: String) -> some View {
        VStack {
            Spacer()
            Text(text)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.white)
                .padding(.horizontal, 16)
                .padding(.vertical, 9)
                .background(.black.opacity(0.72), in: Capsule())
                .padding(.bottom, 140)
        }
        .allowsHitTesting(false)
    }
}

// MARK: - 目录

/// 漫画目录：与小说目录同源（`RemoteChapter`），单独一个轻量面板。
private struct ComicCatalogSheet: View {
    let chapters: [RemoteChapter]
    let currentIndex: Int
    let onSelect: (Int) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @EnvironmentObject private var appSettings: AppSettings

    private var entries: [CatalogEntry] {
        DetailCatalogLoader.entries(from: chapters)
    }

    private var currentKey: String? {
        chapters.indices.contains(currentIndex) ? chapters[currentIndex].id : nil
    }

    private var accent: Color {
        Color(hex: appSettings.appAccentHex).legibleOnDark(colorScheme == .dark)
    }

    var body: some View {
        NavigationStack {
            CatalogList(entries: entries,
                        currentKey: currentKey,
                        currentIndex: currentIndex,
                        accent: accent,
                        cachedChapterIndexes: nil,
                        searchPrompt: "筛选章节") { entry in
                if let index = entry.chapterIndex {
                    onSelect(index)
                }
            }
            .navigationTitle("共 \(chapters.count) 话")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("关闭") { dismiss() }
                }
            }
        }
    }
}
