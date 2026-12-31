import Combine
import Foundation

@MainActor
final class ParagraphCommentDetailModel: ObservableObject {
    @Published private(set) var comments: [ParagraphComment] = []
    @Published private(set) var isLoading = false
    @Published private(set) var isLoadingMore = false
    @Published private(set) var canLoadMore = false
    @Published private(set) var total = 0
    @Published private(set) var errorMessage: String?

    let marker: ParagraphCommentMarker

    private let cache: ParagraphCommentCache
    private let service: QidianCommentService
    private let pageSize: Int
    private var currentPage = 0
    private var currentCursor: String?
    private var hasLoaded = false
    private var loadTask: Task<Void, Never>?

    init(marker: ParagraphCommentMarker,
         cache: ParagraphCommentCache = .shared,
         service: QidianCommentService = .shared,
         configuration: ParagraphCommentConfiguration = .standard) {
        self.marker = marker
        self.cache = cache
        self.service = service
        self.pageSize = max(1, configuration.pageSize)
    }

    func loadIfNeeded() {
        guard !hasLoaded else { return }
        hasLoaded = true
        start(page: 1, replacing: true)
    }

    func retry() {
        let nextPage = comments.isEmpty ? 1 : max(1, currentPage) + 1
        start(page: nextPage, replacing: comments.isEmpty)
    }

    func loadMore() {
        guard canLoadMore, !isLoadingMore else { return }
        start(page: currentPage + 1, replacing: false)
    }

    func cancel() {
        loadTask?.cancel()
        loadTask = nil
        isLoading = false
        isLoadingMore = false
        let reference = marker.reference
        let segmentID = marker.segmentID
        let page = max(1, currentPage)
        let pageSize = self.pageSize
        let cursor = currentCursor
        let service = self.service
        Task {
            await service.cancelComments(reference,
                                         segmentID: segmentID,
                                         page: page,
                                         pageSize: pageSize,
                                         cursor: cursor)
        }
    }

    private func start(page: Int, replacing: Bool) {
        loadTask?.cancel()
        errorMessage = nil
        if replacing {
            isLoading = true
        } else {
            isLoadingMore = true
        }

        let marker = self.marker
        let cache = self.cache
        let service = self.service
        let pageSize = self.pageSize
        let cursor = replacing ? nil : currentCursor
        loadTask = Task { [weak self] in
            if let cached = await cache.load(bookID: marker.bookID,
                                             reference: marker.reference)?.snapshot,
               let pageValue = cached.page(segmentID: marker.segmentID, page: page) {
                guard !Task.isCancelled else { return }
                self?.apply(pageValue, pageNumber: page, replacing: replacing)
                return
            }

            do {
                let result = try await service.loadComments(marker.reference,
                                                            segmentID: marker.segmentID,
                                                            page: page,
                                                            pageSize: pageSize,
                                                            cursor: cursor)
                try Task.checkCancellation()
                await cache.updatePage(result,
                                       bookID: marker.bookID,
                                       reference: marker.reference,
                                       segmentID: marker.segmentID,
                                       pageNumber: page)
                guard !Task.isCancelled else { return }
                self?.apply(result, pageNumber: page, replacing: replacing)
            } catch is CancellationError {
                self?.finishCancelled()
            } catch {
                guard !Task.isCancelled else { return }
                self?.finish(error: error, replacing: replacing)
            }
        }
    }

    private func apply(_ result: ParagraphCommentPage,
                       pageNumber: Int,
                       replacing: Bool) {
        if replacing {
            comments = result.comments
        } else {
            var seen = Set(comments.map(\.id))
            for comment in result.comments where seen.insert(comment.id).inserted {
                comments.append(comment)
            }
        }
        currentPage = pageNumber
        currentCursor = result.nextCursor
        total = max(result.total, comments.count)
        canLoadMore = !result.isEnd && !result.comments.isEmpty
        isLoading = false
        isLoadingMore = false
        errorMessage = nil
    }

    private func finish(error: Error, replacing: Bool) {
        isLoading = false
        isLoadingMore = false
        if replacing || comments.isEmpty {
            errorMessage = (error as? LocalizedError)?.errorDescription
                ?? error.localizedDescription
        } else {
            errorMessage = (error as? LocalizedError)?.errorDescription
                ?? error.localizedDescription
        }
    }

    private func finishCancelled() {
        isLoading = false
        isLoadingMore = false
    }
}
