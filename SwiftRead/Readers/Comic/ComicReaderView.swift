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

    init(book: Book, link: RemoteBookLink, source: BookSource, startChapter: Int? = nil) {
        _vm = StateObject(wrappedValue: ComicReaderViewModel(book: book, link: link, source: source))
        self.startChapter = startChapter
    }

    private let startChapter: Int?

    var body: some View {
        GeometryReader { proxy in
            ZStack {
                // 漫画以图为主，背景固定深色：浅色底会在长图边缘露白，破坏沉浸感。
                Color.black.ignoresSafeArea()

                content(size: proxy.size, insets: proxy.safeAreaInsets)

                if showChrome {
                    chrome(insets: proxy.safeAreaInsets)
                        .transition(.opacity)
                }

                if let toast {
                    toastView(toast)
                }
            }
            .onTapGesture { toggleChrome() }
            .onAppear {
                vm.attach(context: context)
                UIApplication.shared.isIdleTimerDisabled = true
                Task {
                    await vm.load()
                    if let startChapter, startChapter != vm.currentChapter {
                        await vm.jump(to: startChapter)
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
                vm.flushProgress()
                UIApplication.shared.isIdleTimerDisabled = false
            }
            .onChange(of: showChrome) { _, visible in
                scheduleAutoHide(visible: visible)
            }
        }
        // 不在这里 ignoresSafeArea：那会把 proxy.safeAreaInsets 清零，
        // 顶栏拿不到刘海/状态栏高度，直接贴到屏幕最上沿并与状态栏重叠。
        // 图片内容自身在各自的阅读视图里 ignoresSafeArea，仍能铺满全屏。
        .statusBarHidden(!showChrome)
        .sheet(isPresented: $showCatalog) {
            ComicCatalogSheet(chapters: vm.chapters,
                              currentIndex: vm.currentChapter) { index in
                showCatalog = false
                Task { await vm.jump(to: index) }
            }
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
                ComicVerticalReader(vm: vm, size: size, insets: insets)
            case .single:
                ComicPagedReader(vm: vm, horizontal: false, size: size, insets: insets)
            case .horizontal:
                ComicPagedReader(vm: vm, horizontal: true, size: size, insets: insets)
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
    }

    // MARK: - 工具栏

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
    ///
    /// 视觉要点（对照参考图）：
    /// - 按钮用实心深灰底，浮在漫画上也清晰可辨，不用极淡的半透明白；
    /// - 书名/章节装在深色胶囊里，避免浅色画面上文字糊掉；
    /// - 上边距比安全区再多留一段，不贴刘海。
    private func topBar(insets: EdgeInsets) -> some View {
        HStack(alignment: .center, spacing: 10) {
            circleButton("chevron.left") { dismiss() }
                .accessibilityLabel("返回")

            circleButton("list.bullet") { showCatalog = true }
                .accessibilityLabel("目录")

            Spacer(minLength: 6)

            VStack(spacing: 1) {
                Text(vm.book.title)
                    .font(.system(size: 14, weight: .semibold))
                    .lineLimit(1)
                Text(vm.chapterTitle)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.white.opacity(0.72))
                    .lineLimit(1)
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 16)
            .padding(.vertical, 5)
            .frame(maxWidth: 190)
            .frame(height: 36)
            .background(
                Capsule().fill(Color.black.opacity(0.55))
                    .overlay(Capsule().strokeBorder(.white.opacity(0.12), lineWidth: 0.6))
            )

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
        .padding(.horizontal, 16)
        .padding(.top, insets.top + 8)
        .padding(.bottom, 8)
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
                            .foregroundStyle(.white.opacity(0.7))
                    }
            }
        }
        .frame(width: 34, height: 34)
        .clipShape(Circle())
        .overlay {
            Circle().strokeBorder(.white.opacity(0.35), lineWidth: 1)
        }
        .contentShape(Circle())
    }

    /// 圆形按钮：实心深灰底 + 白图标，保证在任何画面上都醒目。
    private func circleButton(_ icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 36, height: 36)
                .background(
                    Circle().fill(Color.black.opacity(0.55))
                        .overlay(Circle().strokeBorder(.white.opacity(0.12), lineWidth: 0.6))
                )
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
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
        .padding(16)
        // 面板必须按内容自适应高度：外层是 VStack + Spacer 布局，
        // 不加 fixedSize 会被拉伸到占满剩余空间，中间出现大片空白。
        .fixedSize(horizontal: false, vertical: true)
        .background(
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .fill(.ultraThinMaterial)
                .overlay {
                    RoundedRectangle(cornerRadius: 22, style: .continuous)
                        .fill(Color.black.opacity(0.55))
                }
                .overlay {
                    RoundedRectangle(cornerRadius: 22, style: .continuous)
                        .strokeBorder(.white.opacity(0.18), lineWidth: 0.8)
                }
        )
        .padding(.horizontal, 16)
        .environment(\.colorScheme, .dark)
    }

    /// 书籍信息卡：封面 + 书名 / 作者 / 配置 / 模式 / 进度。
    private var infoCard: some View {
        HStack(alignment: .top, spacing: 13) {
            Group {
                if let image = CoverImageCache.image(for: vm.book) {
                    Image(uiImage: image).resizable().scaledToFill()
                } else {
                    Color.white.opacity(0.12)
                        .overlay {
                            Image(systemName: "photo")
                                .font(.system(size: 18, weight: .light))
                                .foregroundStyle(.white.opacity(0.55))
                        }
                }
            }
            .frame(width: 66, height: 90)
            .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))

            VStack(alignment: .leading, spacing: 6) {
                Text(vm.book.title)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                Text(vm.book.displayAuthor)
                    .font(.system(size: 12))
                    .foregroundStyle(.white.opacity(0.65))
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
        .foregroundStyle(.white.opacity(0.82))
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(.white.opacity(0.12), in: Capsule())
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
                    await vm.refreshCatalog()
                    showToast("目录已更新")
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
                    // 面板底色是深色，主题色直接铺上去常发闷（尤其默认蓝偏暗）。
                    // 统一提亮到可读区间：亮度不足时向白色混合 55%。
                    .foregroundStyle(Self.readableAccent(appSettings.appAccentHex))
                    .frame(width: 38, height: 38)
                    .background(.white.opacity(0.12), in: Circle())
                Text(title)
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.92))
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    /// 深色面板上的图标色。
    ///
    /// 深绿（默认 #2F634F）这类低亮度主题色在深底上几乎看不出颜色，只显得发灰。
    /// 这里把主题色往高亮方向推：亮度不足时混入较多白色，同时保色相，
    /// 既保证可辨识，又不会变成纯灰。
    private static func readableAccent(_ hex: String) -> Color {
        let base = UIColor(Color(hex: hex))
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        guard base.getRed(&r, green: &g, blue: &b, alpha: &a) else { return Color(hex: hex) }
        let luminance = 0.2126 * r + 0.7152 * g + 0.0722 * b
        // 目标亮度约 0.62：深底上清晰但不刺眼。
        guard luminance < 0.62 else { return Color(hex: hex) }
        let ratio = min(0.82, (0.62 - luminance) / max(1 - luminance, 0.01))
        return Color(red: r + (1 - r) * ratio,
                     green: g + (1 - g) * ratio,
                     blue: b + (1 - b) * ratio)
    }

    /// 翻页模式：三种模式横向排列，当前项高亮。
    private var modeSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("翻页模式")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(.white.opacity(0.6))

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
                        .foregroundStyle(mode == vm.mode ? Color.black.opacity(0.88) : Color.white.opacity(0.88))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 9)
                        .background(
                            mode == vm.mode
                                ? AnyShapeStyle(Color.white.opacity(0.95))
                                : AnyShapeStyle(Color.white.opacity(0.14)),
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
    /// 用悬浮圆角卡片而不是贴边渐变：参考图里底栏是一块独立浮起的深色面板，
    /// 与画面有明确边界；贴边渐变在浅色漫画上几乎看不见。
    private func bottomBar(insets: EdgeInsets) -> some View {
        VStack(spacing: 10) {
            HStack {
                Text(vm.chapterTitle)
                    .font(.system(size: 12, weight: .medium))
                    .lineLimit(1)
                Spacer(minLength: 8)
                Text(vm.pageIndicator)
                    .font(.system(size: 11.5))
                    .monospacedDigit()
                    .foregroundStyle(.white.opacity(0.75))
            }
            .foregroundStyle(.white)

            HStack(spacing: 12) {
                Button {
                    Task { await vm.turnPage(-1) }
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 14, weight: .semibold))
                        .frame(width: 34, height: 34)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .opacity(canTurnBack ? 1 : 0.28)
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
                    .tint(.white)

                Button {
                    Task { await vm.turnPage(1) }
                } label: {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 14, weight: .semibold))
                        .frame(width: 34, height: 34)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .opacity(canTurnForward ? 1 : 0.28)
                .disabled(!canTurnForward)
                .accessibilityLabel("下一张")
            }
            .foregroundStyle(.white)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(Color.black.opacity(0.62))
                .overlay {
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .strokeBorder(.white.opacity(0.12), lineWidth: 0.6)
                }
        )
        .padding(.horizontal, 14)
        .padding(.bottom, insets.bottom + 14)
        .onChange(of: vm.currentImage) { _, _ in syncSlider() }
        .onChange(of: vm.imageURLs.count) { _, _ in syncSlider() }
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
            // 漫画阅读常要停下来看细节，工具栏比小说留得久一些；
            // 调试开关 debugComicChromeStay 用于截图验证（不自动隐藏）。
            if UserDefaults.standard.bool(forKey: "debugComicChromeStay") { return }
            try? await Task.sleep(nanoseconds: 6_000_000_000)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard !showSettings else { return }
                withAnimation(.easeInOut(duration: 0.2)) { showChrome = false }
            }
        }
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
    @State private var query = ""

    private var filtered: [(offset: Int, element: RemoteChapter)] {
        let all = Array(chapters.enumerated())
        guard !query.trimmingCharacters(in: .whitespaces).isEmpty else { return all }
        return all.filter { $0.element.name.localizedCaseInsensitiveContains(query) }
    }

    var body: some View {
        NavigationStack {
            List {
                ForEach(filtered, id: \.element.id) { item in
                    Button {
                        onSelect(item.offset)
                    } label: {
                        HStack(spacing: 8) {
                            Text(item.element.name)
                                .font(.system(size: 14, weight: item.offset == currentIndex ? .medium : .regular))
                                .foregroundStyle(.primary)
                                .lineLimit(2)
                            Spacer(minLength: 6)
                            if item.offset == currentIndex {
                                Text("当前")
                                    .font(.system(size: 10))
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(Color.accentColor.opacity(0.15), in: Capsule())
                            }
                        }
                        .contentShape(Rectangle())
                        .padding(.vertical, 2)
                    }
                    .buttonStyle(.plain)
                }
            }
            .listStyle(.plain)
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "筛选章节")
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
