import SwiftUI
import SwiftData
import UIKit

struct BookCoverSearchView: View {
    @Bindable var book: Book

    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var context
    @EnvironmentObject private var appSettings: AppSettings
    @Environment(\.colorScheme) private var colorScheme
    @StateObject private var store = BookSourceStore.shared
    @StateObject private var searchVM = MultiSourceSearchViewModel()

    @State private var searchSources: [BookSource] = []
    @State private var didStartInitialSearch = false
    @State private var applyingID: String?
    @State private var applyTask: Task<Void, Never>?
    @State private var searchedKeyword = ""
    @State private var errorMessage: String?
    @State private var toastText: String?
    @State private var toastTask: Task<Void, Never>?
    @State private var showRestoreConfirmation = false
    @State private var visibleLimit = 24

    private var accent: Color { Color(hex: appSettings.appAccentHex) }
    private var themeText: Color { accent.legibleOnDark(colorScheme == .dark) }
    private var candidates: [BookCoverCandidate] {
        BookCoverSearchPolicy.candidates(from: searchVM.results,
                                         keyword: searchedKeyword)
    }
    private var visibleCandidates: [BookCoverCandidate] {
        Array(candidates.prefix(visibleLimit))
    }
    private var failedSources: [RemoteSearchSourceResult] {
        searchVM.failedResults.filter { $0.failure != .cancelled }
    }
    private var trimmedKeyword: String {
        searchVM.keyword.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    private var canSearch: Bool {
        !trimmedKeyword.isEmpty && !searchSources.isEmpty
    }
    private var hasCustomCover: Bool {
        guard let name = book.customCoverFileName else { return false }
        return !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        NavigationStack {
            ZStack {
                Color(uiColor: .systemGroupedBackground).ignoresSafeArea()

                VStack(spacing: 0) {
                    currentCoverHeader
                    searchBar
                    statusSection
                    Divider().opacity(0.3)
                    content
                }
            }
            .navigationTitle("更换封面")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") {
                        searchVM.cancel()
                        applyTask?.cancel()
                        dismiss()
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        startSearch()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .disabled(!canSearch)
                    .accessibilityLabel("重新搜索")
                }
            }
            .task {
                refreshSearchSources()
                guard !didStartInitialSearch else { return }
                didStartInitialSearch = true
                if trimmedKeyword.isEmpty {
                    searchVM.keyword = book.title
                }
                startSearch()
            }
            .onChange(of: store.sources) { _, _ in
                refreshSearchSources()
            }
            .onDisappear {
                searchVM.cancel()
                applyTask?.cancel()
                toastTask?.cancel()
            }
            .confirmationDialog("恢复原始封面？",
                                isPresented: $showRestoreConfirmation,
                                titleVisibility: .visible) {
                Button("恢复", role: .destructive) { restoreOriginal() }
                Button("取消", role: .cancel) {}
            }
            .alert("更换封面失败",
                   isPresented: Binding(get: { errorMessage != nil },
                                        set: { if !$0 { errorMessage = nil } })) {
                Button("好") { errorMessage = nil }
            } message: {
                Text(errorMessage ?? "")
            }
            .overlay(alignment: .bottom) {
                if let toastText {
                    Text(toastText)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .background(.black.opacity(0.80), in: Capsule())
                        .padding(.bottom, 22)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
        }
        .tint(accent)
    }

    // MARK: - 顶部

    private var currentCoverHeader: some View {
        HStack(alignment: .top, spacing: 14) {
            BookCoverView(book: book)
                .frame(width: 86, height: 125)

            VStack(alignment: .leading, spacing: 9) {
                Text(book.title)
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)

                if hasCustomCover {
                    Button {
                        showRestoreConfirmation = true
                    } label: {
                        Label("恢复原封面", systemImage: "arrow.uturn.backward")
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(themeText)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.top, 3)

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 18)
        .padding(.top, 14)
        .padding(.bottom, 12)
    }

    private var searchBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.secondary)

            TextField("书名", text: $searchVM.keyword)
                .font(.system(size: 14.5))
                .submitLabel(.search)
                .onSubmit { startSearch() }

            Button("搜索") {
                startSearch()
            }
            .font(.system(size: 13.5, weight: .semibold))
            .foregroundStyle(canSearch ? themeText : Color.secondary)
            .disabled(!canSearch)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .glassSurface(corner: 14)
        .padding(.horizontal, 18)
    }

    // MARK: - 状态

    @ViewBuilder
    private var statusSection: some View {
        if searchVM.phase == .searching {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("搜索中 \(searchVM.completedCount)/\(max(searchVM.totalCount, searchSources.count))")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                Spacer(minLength: 8)
                Button("取消") { searchVM.cancel() }
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(themeText)
            }
            .padding(.horizontal, 18)
            .padding(.top, 10)
            .padding(.bottom, 8)
        } else if !candidates.isEmpty {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Text("\(candidates.count) 个结果")
                        .font(.system(size: 12, weight: .medium))
                    if !failedSources.isEmpty {
                        Text("\(failedSources.count) 个书源失败")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                }
                if let failureSummary {
                    Text(failureSummary)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                }
            }
            .padding(.horizontal, 18)
            .padding(.top, 10)
            .padding(.bottom, 8)
        }
    }

    private var failureSummary: String? {
        guard !failedSources.isEmpty else { return nil }
        let items = failedSources.prefix(3).map { result in
            "\(result.sourceName)：\(result.failure?.label ?? "未知错误")"
        }
        let extra = failedSources.count > 3 ? " 等" : ""
        return items.joined(separator: "；") + extra
    }

    // MARK: - 结果

    @ViewBuilder
    private var content: some View {
        if candidates.isEmpty {
            emptyContent
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 104, maximum: 148),
                                             spacing: 16,
                                             alignment: .top)],
                          alignment: .leading,
                          spacing: 18) {
                    ForEach(visibleCandidates) { candidate in
                        Button {
                            apply(candidate)
                        } label: {
                            candidateCell(candidate)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 18)
                .padding(.top, 14)

                if visibleLimit < candidates.count {
                    Button("加载更多") {
                        visibleLimit += 24
                    }
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(themeText)
                    .padding(.vertical, 10)
                    .padding(.horizontal, 18)
                    .glassSurface(corner: 12)
                    .padding(.bottom, 96)
                }
                if visibleLimit >= candidates.count {
                    Color.clear.frame(height: 96)
                }
            }
        }
    }

    private var emptyContent: some View {
        VStack(spacing: 8) {
            if searchVM.phase == .searching {
                ProgressView()
            } else {
                Image(systemName: "photo.on.rectangle.angled")
                    .font(.system(size: 24, weight: .light))
                    .foregroundStyle(.tertiary)
                Text(emptyMessage)
                    .font(.system(size: 13.5, weight: .medium))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                if let detail = emptyDetail {
                    Text(detail)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.tertiary)
                        .multilineTextAlignment(.center)
                        .lineLimit(4)
                }
            }
        }
        .padding(.horizontal, 30)
    }

    private var emptyMessage: String {
        if searchSources.isEmpty {
            return "没有已启用的小说书源"
        }
        if trimmedKeyword.isEmpty {
            return "输入书名"
        }
        return "没有找到可用封面"
    }

    private var emptyDetail: String? {
        guard !failedSources.isEmpty, searchVM.phase != .searching else { return nil }
        return failureSummary
    }

    private func candidateCell(_ candidate: BookCoverCandidate) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            ZStack {
                RemoteCoverView(urlString: candidate.coverURL,
                                sourceID: candidate.hit.sourceID,
                                referer: candidate.referer)
                    .aspectRatio(2.0 / 3.0, contentMode: .fit)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .shadow(color: .black.opacity(0.14), radius: 4, y: 2)

                if applyingID == candidate.id {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color.black.opacity(0.36))
                    ProgressView()
                        .tint(.white)
                }
            }

            Text(candidate.hit.book.name)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(.primary)
                .lineLimit(2)
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)

            Text(candidate.hit.book.displayAuthor)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)

            Text(candidate.hit.sourceName)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(themeText)
                .lineLimit(1)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(accent.opacity(0.12), in: Capsule())
        }
        .contentShape(Rectangle())
    }

    // MARK: - 操作

    private func refreshSearchSources() {
        searchSources = BookCoverSearchPolicy.novelSources(
            store.sources,
            kindStore: BookSourceContentKindStore.shared)
    }

    private func startSearch() {
        refreshSearchSources()
        visibleLimit = 24
        guard canSearch else {
            searchVM.cancel()
            return
        }
        searchedKeyword = trimmedKeyword
        searchVM.search(sources: searchSources)
    }

    private func apply(_ candidate: BookCoverCandidate) {
        if applyingID == candidate.id { return }
        applyTask?.cancel()
        applyingID = candidate.id

        applyTask = Task { @MainActor in
            let outcome = await BookCoverApplicationService.live.apply(
                candidate,
                to: book,
                context: context)
            guard !Task.isCancelled else { return }
            applyingID = nil

            switch outcome {
            case .success:
                CoverImageCache.clear()
                showToast("封面已更换")
            case .cancelled:
                break
            case .failure(let message):
                errorMessage = message
            }
        }
    }

    private func restoreOriginal() {
        applyTask?.cancel()
        applyingID = nil
        let outcome = BookCoverApplicationService.live.restoreOriginal(for: book, context: context)
        switch outcome {
        case .success:
            CoverImageCache.clear()
            showToast("已恢复原始封面")
        case .cancelled:
            break
        case .failure(let message):
            errorMessage = message
        }
    }

    private func showToast(_ text: String) {
        toastTask?.cancel()
        withAnimation(.easeOut(duration: 0.18)) {
            toastText = text
        }
        toastTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard !Task.isCancelled else { return }
            withAnimation(.easeIn(duration: 0.18)) {
                toastText = nil
            }
        }
    }
}

private extension BookCoverApplicationService {
    static var live: BookCoverApplicationService {
        BookCoverApplicationService(
            downloader: { candidate in
                let result = await BookSourceImageLoader.shared.load(
                    urlString: candidate.coverURL,
                    sourceID: candidate.hit.sourceID,
                    referer: candidate.referer,
                    useCache: true)
                guard let image = result.image else {
                    return .failure(downloadFailureMessage(result))
                }
                guard let data = image.jpegData(compressionQuality: 0.9) else {
                    return .failure("图片格式无法转换")
                }
                return .data(data)
            },
            saver: { data, bookID in
                BookFileStore.saveCustomCoverData(data, bookID: bookID)
            },
            remover: { name in
                BookFileStore.deleteCustomCover(named: name)
            })
    }

    static func downloadFailureMessage(_ result: BookSourceImageLoader.Result) -> String {
        if result.statusCode == 403 {
            return "图片访问被拒绝（HTTP 403）"
        }
        switch result.failure {
        case .emptyURL?, .badURL?:
            return "图片地址无效"
        case .http?:
            return result.statusCode > 0
                ? "图片服务器返回 HTTP \(result.statusCode)"
                : "图片服务器返回错误"
        case .antiLeech?:
            return "图片地址返回了网页内容"
        case .decode?:
            return "图片数据损坏或格式不支持"
        case .timeout?:
            return "图片下载超时"
        case .transport?:
            return "图片下载中断"
        case nil:
            return "图片数据无法读取"
        }
    }
}
