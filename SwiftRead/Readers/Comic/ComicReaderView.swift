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
    @State private var hideTask: Task<Void, Never>?
    @State private var toast: String?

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
        .ignoresSafeArea()
        .statusBarHidden(!showChrome)
        .sheet(isPresented: $showCatalog) {
            ComicCatalogSheet(chapters: vm.chapters,
                              currentIndex: vm.currentChapter) { index in
                showCatalog = false
                Task { await vm.jump(to: index) }
            }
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
        VStack {
            topBar(insets: insets)
            Spacer()
            bottomBar(insets: insets)
        }
    }

    private func topBar(insets: EdgeInsets) -> some View {
        HStack(spacing: 12) {
            Button { dismiss() } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 16, weight: .semibold))
                    .frame(width: 38, height: 38)
                    .contentShape(Rectangle())
            }
            VStack(alignment: .leading, spacing: 1) {
                Text(vm.book.title)
                    .font(.system(size: 14, weight: .semibold))
                    .lineLimit(1)
                Text(vm.chapterTitle)
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.65))
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
            Menu {
                ForEach(ComicReadingMode.allCases) { mode in
                    Button {
                        vm.mode = mode
                    } label: {
                        Label(mode.title, systemImage: mode == vm.mode ? "checkmark" : mode.icon)
                    }
                }
            } label: {
                Image(systemName: vm.mode.icon)
                    .font(.system(size: 15, weight: .semibold))
                    .frame(width: 38, height: 38)
                    .contentShape(Rectangle())
            }
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 14)
        .padding(.top, insets.top + 4)
        .padding(.bottom, 10)
        .background(.black.opacity(0.55))
    }

    private func bottomBar(insets: EdgeInsets) -> some View {
        VStack(spacing: 10) {
            HStack {
                Text(vm.pageIndicator)
                    .font(.system(size: 11, weight: .medium))
                    .monospacedDigit()
                Spacer()
                Text("\(Int((vm.totalProgress * 100).rounded()))%")
                    .font(.system(size: 11))
                    .monospacedDigit()
            }
            .foregroundStyle(.white.opacity(0.75))

            HStack(spacing: 0) {
                toolButton("chevron.left", "上一章", enabled: vm.hasPreviousChapter) {
                    Task { await vm.goToPreviousChapter() }
                }
                toolButton("list.bullet", "目录", enabled: true) {
                    showCatalog = true
                }
                toolButton("arrow.up.and.down", "模式", enabled: true) {
                    let all = ComicReadingMode.allCases
                    let index = all.firstIndex(of: vm.mode) ?? 0
                    vm.mode = all[(index + 1) % all.count]
                    showToast("\(vm.mode.title)阅读")
                }
                toolButton("chevron.right", "下一章", enabled: vm.hasNextChapter) {
                    Task { await vm.goToNextChapter() }
                }
            }
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 16)
        .padding(.top, 10)
        .padding(.bottom, insets.bottom + 8)
        .background(.black.opacity(0.55))
    }

    private func toolButton(_ icon: String, _ title: String, enabled: Bool,
                            action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 3) {
                Image(systemName: icon).font(.system(size: 16))
                Text(title).font(.system(size: 10))
            }
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .opacity(enabled ? 1 : 0.3)
        .disabled(!enabled)
    }

    // MARK: - 交互

    private func toggleChrome() {
        withAnimation(.easeInOut(duration: 0.2)) { showChrome.toggle() }
    }

    private func scheduleAutoHide(visible: Bool = true) {
        hideTask?.cancel()
        guard visible else { return }
        hideTask = Task {
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            guard !Task.isCancelled else { return }
            await MainActor.run {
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
