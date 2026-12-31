import SwiftUI
import SwiftData
import os.log

private struct ReaderBrowserPresentation: Identifiable {
    let id = UUID()
    let source: BookSource
    let startURL: URL?
    let recovery: BrowserVerificationRequest?
}

struct ReaderContainerView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var context
    @Environment(\.colorScheme) private var colorScheme
    @EnvironmentObject private var themeManager: ThemeManager
    @EnvironmentObject private var appSettings: AppSettings

    let book: Book
    @StateObject private var vm: ReaderViewModel
    @StateObject private var sourceStore = BookSourceStore.shared

    @State private var showTOC = false
    @State private var showSearch = false
    @State private var searchSeed = ""
    @State private var showSettings = false
    @State private var showAnnotations = false
    /// 阅读器内的「书籍详情」：复用书架的详情 Sheet。
    @State private var detailRoute: BookDetailRoute?
    @State private var noteDraft: ReaderNoteDraft?
    @State private var purifyRequest: ReaderPurifyRequest?
    @State private var paragraphCommentDetail: ParagraphCommentMarker?
    @State private var selectionMenu: ReaderSelectionMenuState?
    @State private var hideTask: Task<Void, Never>?
    @State private var sliderValue: Double = 0
    @State private var isSliding = false
    @State private var stableInsets = EdgeInsets()
    @State private var lastSize: CGSize = .zero
    @State private var didLoad = false
    @State private var originalBrightness: CGFloat?
    /// 正在全屏查看的插图；非 nil 时阅读器手势被全屏层完全接管。
    @State private var imagePreview: ReaderImagePreview?
    /// 半屏换源 Sheet（与详情页共用同一个界面）。
    @State private var showSourceSwitch = false
    @State private var browserPresentation: ReaderBrowserPresentation?
    @State private var pendingVerificationRetry: BrowserVerificationRequest?
    /// 换源成功后等 Sheet 收起再重开文档，避免在弹层动画期间重排。
    @State private var pendingSourceReload = false

    init(book: Book,
         startChapter: Int? = nil,
         startChapterKey: String? = nil,
         startOffset: Int? = nil) {
        self.book = book
        _vm = StateObject(wrappedValue: ReaderViewModel(book: book,
                                                        startChapter: startChapter,
                                                        startChapterKey: startChapterKey,
                                                        startOffset: startOffset))
    }

    var body: some View {
        GeometryReader { proxy in
            let insets = stableInsets
            let contentSize = CGSize(width: proxy.size.width,
                                     height: max(120, proxy.size.height - insets.top - insets.bottom))
            ZStack {
                ThemeBackgroundView(theme: vm.theme).ignoresSafeArea()

                if let error = vm.errorMessage {
                    errorView(message: error)
                } else {
                    readerContent(size: proxy.size, insets: insets)
                }

                chrome(contentSize: contentSize, insets: insets)
                selectionMenuOverlay(insets: insets)
                toastOverlay
            }
            .onAppear {
                stableInsets = resolvedInsets(fallback: proxy.safeAreaInsets)
                lastSize = proxy.size
                vm.systemIsDark = UITraitCollection.current.userInterfaceStyle == .dark
                UIApplication.shared.isIdleTimerDisabled = vm.settings.keepScreenAwake
                if !didLoad {
                    didLoad = true
                    vm.attach(context: context, themeManager: themeManager, appSettings: appSettings)
                    Task {
                        await vm.load()
                        vm.updateLayout(availableSize: currentContentSize(proxy))
                        sliderValue = vm.progress
                        updateBrightness()
                    }
                } else {
                    vm.updateLayout(availableSize: contentSize)
                }
            }
            .onChange(of: vm.settings.keepScreenAwake) { _, value in
                UIApplication.shared.isIdleTimerDisabled = value
            }
            .onChange(of: vm.theme.id) { _, _ in
                updateBrightness()
            }
            .onChange(of: proxy.size) { _, newValue in
                guard newValue != lastSize else { return }
                lastSize = newValue
                stableInsets = resolvedInsets(fallback: proxy.safeAreaInsets)
                vm.updateLayout(availableSize: currentContentSize(proxy))
            }
            .onChange(of: vm.currentChapter) { _, _ in
                selectionMenu = nil
            }
            .onChange(of: vm.currentPage) { _, _ in
                selectionMenu = nil
            }
            .onChange(of: vm.showChrome) { _, visible in
                scheduleAutoHide(visible: visible)
            }
            .onChange(of: vm.progress) { _, newValue in
                if !isSliding { sliderValue = newValue }
            }
            .onChange(of: colorScheme) { _, _ in
                vm.systemIsDark = UITraitCollection.current.userInterfaceStyle == .dark
                vm.refreshForThemeChange()
            }
        }
        // 工具栏玻璃、菜单等跟随阅读主题明暗，避免系统深色 + 浅色主题时出现发灰的脏质感。
        .environment(\.colorScheme, vm.theme.isDark ? .dark : .light)
        .ignoresSafeArea()
        .statusBarHidden(!vm.showChrome)
        .persistentSystemOverlays(vm.showChrome ? .automatic : .hidden)
        .onChange(of: vm.browserVerificationRequest) { _, request in
            if let request {
                presentBrowserVerification(request)
            }
        }
        .onDisappear {
            hideTask?.cancel()
            vm.close()
            UIApplication.shared.isIdleTimerDisabled = false
            if let originalBrightness {
                UIScreen.main.brightness = originalBrightness
            }
        }
        .sheet(isPresented: $showTOC) {
            TOCSheet(vm: vm) { item in
                showTOC = false
                Task { await vm.jumpToTOCItem(item) }
            }
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $showSearch, onDismiss: { searchSeed = "" }) {
            SearchSheet(vm: vm, initialQuery: searchSeed) { result in
                showSearch = false
                Task { await vm.jump(to: result) }
            }
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
        }
        .fullScreenCover(item: $imagePreview) { preview in
            FullScreenImageViewer(preview: preview,
                                  loadHighResolution: { source in
                                      await vm.fullScreenImage(for: source)
                                  },
                                  onClose: {
                                      imagePreview = nil
                                  })
            .onDisappear {
                // 关闭后释放高清缓存；阅读位置与进度不经过这里，保持原样。
                vm.releaseFullScreenImageCache()
            }
        }
        .sheet(isPresented: $showSettings, onDismiss: {
            // 关闭设置后立即隐藏工具栏，避免遮住正文底部。
            vm.showChrome = false
        }) {
            if let model = vm.prepareSettingsModel() {
                ReaderSettingsSheet(vm: model)
                    .presentationDetents([.height(540), .large])
                    .presentationBackground(model.theme.background)
                    .presentationDragIndicator(.visible)
            }
        }
        .sheet(isPresented: $showAnnotations) {
            AnnotationsSheet(vm: vm, theme: vm.theme) { location in
                showAnnotations = false
                Task { await vm.jumpToLocation(chapter: location.chapter, characterOffset: location.offset) }
            }
            .presentationDetents([.medium, .large])
            .presentationBackground(vm.theme.background)
            .presentationDragIndicator(.visible)
        }
        .sheet(item: $detailRoute) { route in
            BookDetailSheet(bookID: route.bookID)
                .id(route.id)
                .environmentObject(appSettings)
        }
        .sheet(isPresented: $showSourceSwitch, onDismiss: {
            vm.showChrome = false
            guard pendingSourceReload else { return }
            pendingSourceReload = false
            Task { await vm.reloadAfterSourceSwitch() }
        }) {
            RemoteBookSourceSearchSheet(book: book) {
                pendingSourceReload = true
            }
            .environmentObject(appSettings)
        }
        .sheet(item: $browserPresentation, onDismiss: {
            let recovery = pendingVerificationRetry
            pendingVerificationRetry = nil
            if let recovery {
                Task { await vm.retryAfterWebsiteVerification(recovery) }
            }
        }) { presentation in
            SourceBrowserSheet(source: presentation.source,
                               startURL: presentation.startURL) {
                pendingVerificationRetry = presentation.recovery
            }
        }
        .sheet(item: $noteDraft) { draft in
            NoteEditorSheet(draft: draft, theme: vm.theme) { text in
                vm.addHighlight(localRange: draft.range, text: draft.text, note: text)
                noteDraft = nil
            } onCancel: {
                noteDraft = nil
            }
            .presentationDetents([.height(300)])
            .presentationBackground(vm.theme.background)
            .presentationDragIndicator(.visible)
        }
        .sheet(item: $purifyRequest, onDismiss: {
            vm.reloadPurification()
        }) { request in
            ReplacementRuleEditorView(initialFind: request.text,
                                      sampleText: request.text,
                                      defaultScope: .currentBook,
                                      currentBook: book,
                                      theme: vm.theme)
                .presentationDetents([.large])
                .presentationBackground(vm.theme.background)
                .presentationDragIndicator(.visible)
        }
        .sheet(item: $paragraphCommentDetail) { marker in
            ParagraphCommentSheet(marker: marker, theme: vm.theme)
                .presentationDetents([.medium, .large])
                .presentationBackground(vm.theme.background)
                .presentationDragIndicator(.visible)
        }
        .alert(item: $vm.paragraphCommentAlert) { notice in
            Alert(title: Text("提示"),
                  message: Text(notice.message),
                  dismissButton: .default(Text("好")))
        }
    }

    // MARK: - 内容

    @ViewBuilder
    private func readerContent(size: CGSize, insets: EdgeInsets) -> some View {
        let contentSize = CGSize(width: size.width,
                                 height: max(120, size.height - insets.top - insets.bottom))
        if vm.isLoading && vm.currentSnapshot == nil {
            chapterPlaceholder()
        } else if vm.settings.readingMode == .scroll {
            ScrollReaderView(vm: vm,
                             availableSize: contentSize,
                             onPurifyRequest: { text in
                                 purifyRequest = ReaderPurifyRequest(text: text)
                             },
                             onSelectionMenuRequest: { text, range, anchor in
                                 presentSelectionMenu(text: text, range: range, anchor: anchor, canAddNote: false)
                             },
                             onSelectionMenuDismiss: {
                                 if selectionMenu != nil { selectionMenu = nil }
                             },
                             onImageTap: { preview, _ in
                                 presentImage(preview)
                             },
                             onCommentTap: presentParagraphComment)
                .padding(.top, insets.top)
                .padding(.bottom, insets.bottom)
        } else if vm.settings.transitionType == .curl {
            // 仿真翻页：系统 UIPageViewController.pageCurl（Apple Books 同源内核）。
            // 拖动由系统手势负责（无需先唤起工具栏）；点按由页面宿主内的 tap
            // 分发到九宫格，正文与空白区共用同一分发器。
            ZStack {
                PageCurlContainerView(vm: vm,
                                      availableSize: size,
                                      contentInsets: insets,
                                      onNoteRequest: { range, text in
                                          noteDraft = ReaderNoteDraft(range: range, text: text)
                                      },
                                      onPurifyRequest: { text in
                                          purifyRequest = ReaderPurifyRequest(text: text)
                                      },
                                      onSelectionMenuRequest: { text, range, anchor, canAddNote in
                                          presentSelectionMenu(text: text, range: range, anchor: anchor, canAddNote: canAddNote)
                                      },
                                      onSelectionMenuDismiss: {
                                          if selectionMenu != nil { selectionMenu = nil }
                                      },
                                      onImageTap: { preview, _ in
                                          presentImage(preview)
                                      },
                                      onCommentTap: presentParagraphComment,
                                      onTapAction: { point in
                                          handleCurlTap(point, size: size)
                                      })
                // 没有可显示的页时（章节排版失败 / 首次加载）pageCurl 里没有任何页面，
                // 宿主 tap 虽然还在，但读者看不到原因、也没有重试入口；这里用占位页接管。
                if vm.currentSnapshot == nil {
                    chapterPlaceholder()
                }
            }
        } else {
            ReaderPagedView(vm: vm, availableSize: size, contentInsets: insets, onNoteRequest: { range, text in
                noteDraft = ReaderNoteDraft(range: range, text: text)
            }, onPurifyRequest: { text in
                purifyRequest = ReaderPurifyRequest(text: text)
            }, onSelectionMenuRequest: { text, range, anchor, canAddNote in
                presentSelectionMenu(text: text, range: range, anchor: anchor, canAddNote: canAddNote)
            }, onSelectionMenuDismiss: {
                if selectionMenu != nil { selectionMenu = nil }
            }, onImageTap: { preview, _ in
                presentImage(preview)
            }, onCommentTap: presentParagraphComment)
        }
    }

    /// 整屏占位页：加载中 / 本章排版失败 / 本章无可显示正文。
    /// 自带工具栏显隐的点击入口，保证读者停在错误页时仍能退出阅读器。
    @ViewBuilder
    private func chapterPlaceholder() -> some View {
        let loading = vm.isLoading
        let failed = vm.currentChapterState == .failed
        let verification = loading ? nil : vm.currentChapterVerificationRequest
        ReaderPlaceholderView(theme: vm.theme,
                              icon: verification != nil
                                  ? "checkmark.shield"
                                  : (failed ? "exclamationmark.triangle" : "text.book.closed"),
                              isLoading: loading,
                              message: loading
                                  // 文档还没就绪（远程书在取目录）是「加载」；文档就绪后排版才是「排版」。
                                  ? (vm.document == nil ? "正在加载《\(book.title)》" : "正在排版《\(book.title)》")
                                  : (vm.chapterErrorText ?? (failed ? "这一段没有可显示的正文" : "正在准备本章内容…")),
                              primaryTitle: loading
                                  ? nil
                                  : (verification != nil
                                      ? "验证网站"
                                      : (vm.document?.format == .remote ? "重新加载" : "重新排版")),
                              onPrimary: loading ? nil : {
                                  if let verification {
                                      presentBrowserVerification(verification)
                                  } else {
                                      Task { await vm.retryCurrentChapter() }
                                  }
                              },
                              secondaryTitle: (!loading && vm.hasNextChapter) ? "下一章" : nil,
                              onSecondary: (!loading && vm.hasNextChapter)
                                  ? { Task { await vm.jumpToChapter(offset: 1) } }
                                  : nil,
                              onTap: toggleChrome)
    }

    // MARK: - 长按菜单

    @ViewBuilder
    private func selectionMenuOverlay(insets: EdgeInsets) -> some View {
        GeometryReader { geo in
            if let menu = selectionMenu {
                let menuWidth = min(max(300, geo.size.width - 24), 420)
                let menuHeight: CGFloat = 64
                let center = selectionMenuCenter(anchor: menu.anchor,
                                                 origin: geo.frame(in: .global).origin,
                                                 screen: geo.size,
                                                 safeArea: geo.safeAreaInsets,
                                                 insets: insets,
                                                 menuSize: CGSize(width: menuWidth, height: menuHeight))

                ReaderSelectionMenuBar(theme: vm.theme,
                                       dictionaryEnabled: vm.settings.dictionaryEnabled,
                                       canAddNote: menu.canAddNote) { action in
                    handleSelectionAction(action, state: menu)
                }
                .frame(width: menuWidth, height: menuHeight)
                .position(center)
                .id("\(menu.range.location)-\(menu.range.length)-\(menu.text.hashValue)")
                .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.18), value: selectionMenu)
    }

    /// 把选区在窗口中的矩形换算为菜单中心点：优先在选区上方，空间不足时翻到下方并夹紧屏幕边界。
    private func selectionMenuCenter(anchor: CGRect,
                                     origin: CGPoint,
                                     screen: CGSize,
                                     safeArea: EdgeInsets,
                                     insets: EdgeInsets,
                                     menuSize: CGSize) -> CGPoint {
        let local = CGRect(x: anchor.minX - origin.x,
                           y: anchor.minY - origin.y,
                           width: anchor.width,
                           height: anchor.height)
        let hasAnchor = local.width > 1 && local.height > 1
        let gap: CGFloat = 10
        let topLimit = max(insets.top, safeArea.top) + menuSize.height / 2 + 6
        let bottomLimit = screen.height - max(insets.bottom, safeArea.bottom) - menuSize.height / 2 - 6

        var centerY: CGFloat
        if hasAnchor {
            centerY = local.minY - gap - menuSize.height / 2
            if centerY < topLimit {
                centerY = local.maxY + gap + menuSize.height / 2
            }
        } else {
            centerY = screen.height - max(insets.bottom, 10) - 84 - menuSize.height / 2
        }
        centerY = min(max(centerY, topLimit), max(topLimit, bottomLimit))

        let centerX = hasAnchor
            ? min(max(local.midX, menuSize.width / 2 + 12), screen.width - menuSize.width / 2 - 12)
            : screen.width / 2
        return CGPoint(x: centerX, y: centerY)
    }

    private func presentSelectionMenu(text: String, range: NSRange, anchor: CGRect?, canAddNote: Bool) {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        if vm.showChrome { vm.showChrome = false }
        selectionMenu = ReaderSelectionMenuState(text: text,
                                                range: range,
                                                anchor: anchor ?? .zero,
                                                canAddNote: canAddNote)
    }

    private func handleSelectionAction(_ action: ReaderSelectionMenuAction, state: ReaderSelectionMenuState) {
        selectionMenu = nil
        switch action {
        case .copy:
            UIPasteboard.general.string = state.text
        case .dictionary:
            showDictionary(for: state.text)
        case .translate:
            openURL(prefix: "https://fanyi.baidu.com/#auto/zh/", query: state.text)
        case .search:
            openURL(prefix: "https://cn.bing.com/search?q=", query: state.text)
        case .purify:
            purifyRequest = ReaderPurifyRequest(text: state.text)
        case .share:
            presentShareSheet(text: state.text)
        case .note:
            noteDraft = ReaderNoteDraft(range: state.range, text: state.text)
        case .selectAll:
            if let selectAll = ReaderActiveSelection.selectAll {
                selectAll()
            } else {
                ReaderActiveSelection.textView?.selectAll(nil)
            }
        case .find:
            searchSeed = state.text
            showSearch = true
        }
    }

    private func showDictionary(for term: String) {
        if UIReferenceLibraryViewController.dictionaryHasDefinition(forTerm: term) {
            presentUIKit(UIReferenceLibraryViewController(term: term))
        } else {
            let alert = UIAlertController(title: "查字典",
                                          message: "系统词典中未找到“\(term)”的释义。",
                                          preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "好", style: .default))
            presentUIKit(alert)
        }
    }

    private func openURL(prefix: String, query: String) {
        guard let encoded = query.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
              let url = URL(string: prefix + encoded) else { return }
        UIApplication.shared.open(url)
    }

    private func presentShareSheet(text: String) {
        let controller = UIActivityViewController(activityItems: [text], applicationActivities: nil)
        if let popover = controller.popoverPresentationController {
            popover.sourceView = topViewController()?.view
            popover.sourceRect = CGRect(x: 0, y: 0, width: 1, height: 1)
        }
        presentUIKit(controller)
    }

    private func presentUIKit(_ controller: UIViewController) {
        topViewController()?.present(controller, animated: true)
    }

    private func topViewController() -> UIViewController? {
        let window = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap { $0.windows }
            .first(where: { $0.isKeyWindow })
        var controller = window?.rootViewController
        while let presented = controller?.presentedViewController {
            controller = presented
        }
        return controller
    }

    // MARK: - 工具栏

    @ViewBuilder
    private func chrome(contentSize: CGSize, insets: EdgeInsets) -> some View {
        VStack {
            if vm.showChrome {
                topBar
                    .padding(.top, insets.top)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
            Spacer()
            if vm.showChrome {
                bottomBar
                    .padding(.bottom, insets.bottom)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.easeInOut(duration: 0.22), value: vm.showChrome)
    }

    private var topBar: some View {
        // 玻璃明暗与底色跟随阅读主题（不是系统外观），并在系统深色 + 浅色主题时仍保持干净的浅色玻璃。
        let glass = vm.theme.glassAppearance
        return HStack(spacing: 14) {
            barButton(systemName: "chevron.left") {
                vm.close()
                dismiss()
            }
            VStack(alignment: .leading, spacing: 1) {
                Text(book.title)
                    .font(.system(size: 15, weight: .semibold))
                    .lineLimit(1)
                Text(vm.chapterTitle)
                    .font(.system(size: 11))
                    .foregroundStyle(glass.secondaryForeground)
                    .lineLimit(1)
            }
            Spacer()
            barButton(systemName: vm.bookmarks.contains(where: { $0.chapterIndex == vm.currentChapter }) ? "bookmark.fill" : "bookmark") {
                vm.addBookmark()
            }
            Menu {
                Button {
                    detailRoute = BookDetailRoute(bookID: book.id)
                } label: {
                    Label("书籍详情", systemImage: "info.circle")
                }
                // 只有远程书籍有「来源」可换，本地 TXT / EPUB 不显示这一项。
                if book.isRemote {
                    Button {
                        vm.prepareForSourceSwitch()
                        showSourceSwitch = true
                    } label: {
                        Label("换源", systemImage: "arrow.triangle.2.circlepath")
                    }
                    Button {
                        Task { await vm.refreshCurrentChapter() }
                    } label: {
                        Label("刷新", systemImage: "arrow.clockwise")
                    }
                    .disabled(vm.isRefreshingCurrentChapter || vm.isLoading || vm.document == nil)
                    if let source = currentSource {
                        Button {
                            browserPresentation = ReaderBrowserPresentation(
                                source: source,
                                startURL: nil,
                                recovery: nil)
                        } label: {
                            Label("打开源网址", systemImage: "globe")
                        }
                    }
                } else {
                    Button {
                        Task { await vm.refreshCurrentChapter() }
                    } label: {
                        Label("刷新", systemImage: "arrow.clockwise")
                    }
                    .disabled(vm.isRefreshingCurrentChapter || vm.isLoading || vm.document == nil)
                }
                Divider()
                Toggle(isOn: Binding(get: { vm.purificationEnabled },
                                     set: { vm.setPurificationEnabled($0) })) {
                    Label("替换净化", systemImage: "wand.and.stars")
                }
                Button {
                    vm.setParagraphCommentsEnabled(!vm.paragraphCommentsEnabled)
                } label: {
                    Label {
                        Text("段评")
                    } icon: {
                        Image(uiImage: paragraphCommentMenuIcon)
                    }
                }
                .accessibilityValue(vm.paragraphCommentsEnabled ? "已开启" : "已关闭")
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 16, weight: .semibold))
                    .frame(width: 34, height: 34)
                    .contentShape(Rectangle())
            }
        }
        .foregroundStyle(glass.foreground)
        .padding(.horizontal, 16)
        .frame(height: 54)
        .readerGlass(in: RoundedRectangle(cornerRadius: 18, style: .continuous), appearance: glass)
        .padding(.horizontal, 12)
        .padding(.top, 6)
        .animation(.easeInOut(duration: 0.24), value: glass)
    }

    private var paragraphCommentMenuIcon: UIImage {
        let name = vm.paragraphCommentsEnabled ? "text.bubble.fill" : "text.bubble"
        guard let image = UIImage(systemName: name) else { return UIImage() }
        guard vm.paragraphCommentsEnabled else { return image }
        return image.withTintColor(UIColor(vm.theme.accent), renderingMode: .alwaysOriginal)
    }

    private var bottomBar: some View {
        let glass = vm.theme.glassAppearance
        return VStack(spacing: 12) {
            HStack {
                Text(vm.chapterTitle)
                    .font(.system(size: 12, weight: .medium))
                    .lineLimit(1)
                Spacer()
                Text(vm.pageIndicator)
                    .font(.system(size: 11))
                    .foregroundStyle(glass.secondaryForeground)
                    .monospacedDigit()
                Text("·").foregroundStyle(glass.secondaryForeground)
                Text(vm.progressPercentText)
                    .font(.system(size: 11))
                    .foregroundStyle(glass.secondaryForeground)
                    .monospacedDigit()
            }

            HStack(spacing: 10) {
                Button {
                    Task { await vm.jumpToChapter(offset: -1) }
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(glass.secondaryForeground)
                        .frame(width: 32, height: 32)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!vm.hasPreviousChapter)
                .opacity(vm.hasPreviousChapter ? 1 : 0.35)
                .accessibilityLabel("上一章")

                Slider(value: Binding(get: { sliderValue },
                                      set: { sliderValue = $0 }),
                       in: 0...1,
                       onEditingChanged: { editing in
                           isSliding = editing
                           if !editing {
                               let target = sliderValue
                               Task { await vm.jumpToProgress(target) }
                           }
                       })
                    .tint(vm.theme.accent)

                Button {
                    Task { await vm.jumpToChapter(offset: 1) }
                } label: {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(glass.secondaryForeground)
                        .frame(width: 32, height: 32)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!vm.hasNextChapter)
                .opacity(vm.hasNextChapter ? 1 : 0.35)
                .accessibilityLabel("下一章")
            }

            HStack(spacing: 0) {
                bottomTool(icon: "list.bullet", title: "目录", glass: glass) { showTOC = true }
                bottomTool(icon: "magnifyingglass", title: "搜索", glass: glass) { showSearch = true }
                bottomTool(icon: "bookmark", title: "书签", glass: glass) { showAnnotations = true }
                bottomTool(icon: "slider.horizontal.3", title: "设置", glass: glass) { showSettings = true }
            }
        }
        .foregroundStyle(glass.foreground)
        .padding(.horizontal, 18)
        .padding(.top, 14)
        .padding(.bottom, 10)
        .readerGlass(in: RoundedRectangle(cornerRadius: 22, style: .continuous), appearance: glass)
        .padding(.horizontal, 12)
        .padding(.bottom, 6)
        .animation(.easeInOut(duration: 0.24), value: glass)
    }

    private var currentSource: BookSource? {
        guard book.isRemote, let link = book.remoteLink else { return nil }
        return sourceStore.source(url: link.sourceURL)
    }

    private func presentBrowserVerification(_ request: BrowserVerificationRequest) {
        guard browserPresentation == nil, let source = currentSource else { return }
        browserPresentation = ReaderBrowserPresentation(
            source: source,
            startURL: request.url,
            recovery: request)
    }

    private func bottomTool(icon: String,
                            title: String,
                            glass: ReaderGlassAppearance,
                            action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.system(size: 17, weight: .regular))
                Text(title)
                    .font(.system(size: 10))
            }
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(glass.foreground.opacity(0.92))
    }

    private func barButton(systemName: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 16, weight: .semibold))
                .frame(width: 34, height: 34)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func errorView(message: String) -> some View {
        VStack(spacing: 16) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 34, weight: .light))
            Text(message)
                .font(.system(size: 14))
                .multilineTextAlignment(.center)
                .padding(.horizontal, 40)
            Button("返回书架") { dismiss() }
                .buttonStyle(.borderedProminent)
                .tint(vm.theme.accent)
        }
        .foregroundStyle(vm.theme.textColor)
    }

    private var toastOverlay: some View {
        VStack {
            Spacer()
            if vm.isRefreshingCurrentChapter {
                HStack(spacing: 8) {
                    ProgressView()
                        .tint(.white)
                    Text("正在刷新正文")
                        .font(.system(size: 13, weight: .medium))
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 18)
                .padding(.vertical, 10)
                .background(.black.opacity(0.72), in: Capsule())
                .padding(.bottom, 120)
                .transition(.opacity.combined(with: .move(edge: .bottom)))
            } else if let toast = vm.toast {
                Text(toast)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 10)
                    .background(.black.opacity(0.72), in: Capsule())
                    .padding(.bottom, 120)
                    .transition(.opacity.combined(with: .move(edge: .bottom)))
            }
        }
        .animation(.easeInOut(duration: 0.2), value: vm.toast)
        .animation(.easeInOut(duration: 0.2), value: vm.isRefreshingCurrentChapter)
        .allowsHitTesting(false)
    }

    private func toggleChrome() {
        withAnimation(.easeInOut(duration: 0.2)) { vm.showChrome.toggle() }
    }

    /// 仿真翻页的点按分发：容器坐标 → 九宫格区域 → 唯一动作。
    ///
    /// 工具栏可见时，点按钮由控件自身处理（宿主 tap 已排除 UIControl），
    /// 其余位置统一切换显隐——保证「再次点中间隐藏工具栏」可用。
    private func handleCurlTap(_ point: CGPoint, size: CGSize) {
        let log = Logger(subsystem: "com.swiftread.app", category: "PageCurl")
        log.info("tap at \(point.x, privacy: .public),\(point.y, privacy: .public) chrome=\(vm.showChrome, privacy: .public)")
        if vm.showChrome {
            toggleChrome()
            return
        }
        let ratioX = min(max(point.x / max(size.width, 1), 0), 0.999)
        let ratioY = min(max(point.y / max(size.height, 1), 0), 0.999)
        let zone = vm.settings.tapZones.zone(at: ratioX, ratioY: ratioY)
        let action = vm.settings.tapZones.action(for: zone)
        log.info("zone=\(zone.rawValue, privacy: .public) action=\(action.rawValue, privacy: .public)")
        switch action {
        case .previous:
            Task { await vm.turnPage(forward: false) }
        case .next:
            Task { await vm.turnPage(forward: true) }
        case .menu:
            toggleChrome()
        case .none2:
            break
        }
    }

    private func scheduleAutoHide(visible: Bool) {
        hideTask?.cancel()
        guard visible, vm.settings.autoHideToolbar else { return }
        hideTask = Task {
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                withAnimation(.easeInOut(duration: 0.2)) { vm.showChrome = false }
            }
        }
    }

    private func currentContentSize(_ proxy: GeometryProxy) -> CGSize {
        CGSize(width: proxy.size.width,
               height: max(120, proxy.size.height - stableInsets.top - stableInsets.bottom))
    }

    private func resolvedInsets(fallback: EdgeInsets) -> EdgeInsets {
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

    /// 打开全屏插图：先收起工具栏与选区，避免叠在图片上；
    /// 全屏层是独立的模态视图，阅读器的翻页/滑动手势在查看期间不会收到事件。
    private func presentImage(_ preview: ReaderImagePreview) {
        selectionMenu = nil
        if vm.showChrome {
            withAnimation(.easeInOut(duration: 0.18)) { vm.showChrome = false }
        }
        imagePreview = preview
    }

    private func presentParagraphComment(_ marker: ParagraphCommentMarker) {
        selectionMenu = nil
        paragraphCommentDetail = marker
    }

    private func updateBrightness() {        guard vm.settings.brightnessFollowTheme || appSettings.dimBrightnessInDarkTheme else {
            if let originalBrightness { UIScreen.main.brightness = originalBrightness }
            return
        }
        if originalBrightness == nil {
            originalBrightness = UIScreen.main.brightness
        }
        let base = originalBrightness ?? 0.8
        UIScreen.main.brightness = vm.theme.isDark ? 0.42 : base
    }
}

/// 长按菜单发起的替换净化请求，携带当前选中的文字。
struct ReaderPurifyRequest: Identifiable {
    let id = UUID()
    let text: String
}

/// 当前长按菜单对应的选中文字与位置。
struct ReaderSelectionMenuState: Equatable {
    let text: String
    let range: NSRange
    let anchor: CGRect
    let canAddNote: Bool
}
