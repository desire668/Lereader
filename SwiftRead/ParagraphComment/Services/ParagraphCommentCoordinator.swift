import Combine
import Foundation

@MainActor
final class ParagraphCommentCoordinator: ObservableObject {
    @Published private(set) var isEnabled: Bool
    @Published private(set) var anchors: [ParagraphCommentAnchor] = []
    @Published private(set) var isLoading = false
    @Published private(set) var lastError: String?
    @Published private(set) var completionNotice: ParagraphCommentLoadNotice?

    private let bookID: UUID
    private let settings: ParagraphCommentSettingsStore
    private let cache: ParagraphCommentCache
    private let service: QidianCommentService
    private let mappingService: any QidianBookMappingResolving

    private var activeReference: QidianChapterReference?
    private var activeFingerprint = ""
    private var activeChapterTitle = ""
    private var generation = 0
    private var loadTask: Task<Void, Never>?
    private var shouldAnnounceLoad = false

    init(bookID: UUID,
         settings: ParagraphCommentSettingsStore = ParagraphCommentSettingsStore(),
         cache: ParagraphCommentCache = .shared,
         service: QidianCommentService = .shared,
         mappingService: any QidianBookMappingResolving = QidianBookMappingService.shared) {
        self.bookID = bookID
        self.settings = settings
        self.cache = cache
        self.service = service
        self.mappingService = mappingService
        self.isEnabled = settings.isEnabled(bookID: bookID)
    }

    var currentReference: QidianChapterReference? { activeReference }
    var currentChapterTitle: String { activeChapterTitle }

    func setEnabled(_ enabled: Bool) {
        guard enabled != isEnabled else { return }
        isEnabled = enabled
        settings.setEnabled(enabled, bookID: bookID)
        completionNotice = nil
        if enabled {
            shouldAnnounceLoad = true
        } else {
            shouldAnnounceLoad = false
            cancelCurrentLoad(clearAnchors: true)
        }
    }

    func resetForSourceChange() {
        cancelCurrentLoad(clearAnchors: true)
    }

    func cancel() {
        cancelCurrentLoad(clearAnchors: false)
    }

    func load(link: RemoteBookLink?,
              bookTitle: String,
              author: String,
              chapterIndex: Int,
              chapterHref: String?,
              chapterTitle: String,
              includeChapterTitle: Bool,
              readerText: String,
              forceRefresh: Bool = false) {
        guard isEnabled else {
            clearMarkers()
            return
        }
        let contextKey = [
            Self.fingerprint(text: readerText, includeChapterTitle: includeChapterTitle),
            "\(chapterIndex)",
            chapterTitle,
            bookTitle,
            author,
            chapterHref ?? ""
        ].joined(separator: "|")
        if !forceRefresh, activeFingerprint == contextKey {
            return
        }

        let previousReference = activeReference
        generation &+= 1
        let currentGeneration = generation
        loadTask?.cancel()
        if let previousReference {
            let service = self.service
            Task { await service.cancelChapter(previousReference) }
        }

        activeReference = nil
        activeFingerprint = contextKey
        activeChapterTitle = chapterTitle
        setAnchors([])
        lastError = nil
        isLoading = true

        if let link,
           let reference = QidianChapterReference.resolve(link: link,
                                                          chapterHref: chapterHref) {
            activeReference = reference
            loadTask = Task { [weak self] in
                await self?.loadSnapshot(reference: reference,
                                         chapterTitle: chapterTitle,
                                         includeChapterTitle: includeChapterTitle,
                                         readerText: readerText,
                                         generation: currentGeneration,
                                         requiresValidation: false,
                                         forceRefresh: forceRefresh)
            }
            return
        }

        let mappingService = self.mappingService
        loadTask = Task { [weak self] in
            do {
                try Task.checkCancellation()
                let reference = try await mappingService.resolveChapter(
                    bookTitle: bookTitle,
                    author: author,
                    chapterTitle: chapterTitle,
                    chapterIndex: chapterIndex,
                    timeout: 20)
                try Task.checkCancellation()
                guard let self, self.generation == currentGeneration else { return }
                guard let reference else {
                    self.activeReference = nil
                    self.setAnchors([])
                    self.announce("未找到匹配的起点章节")
                    self.finishLoading(generation: currentGeneration)
                    return
                }
                self.activeReference = reference
                await self.loadSnapshot(reference: reference,
                                        chapterTitle: chapterTitle,
                                        includeChapterTitle: includeChapterTitle,
                                        readerText: readerText,
                                        generation: currentGeneration,
                                        requiresValidation: true,
                                        forceRefresh: forceRefresh)
            } catch is CancellationError {
                guard let self else { return }
                self.finishLoading(generation: currentGeneration)
            } catch {
                guard let self, self.generation == currentGeneration else { return }
                self.lastError = (error as? LocalizedError)?.errorDescription
                    ?? error.localizedDescription
                self.setAnchors([])
                self.announce(self.lastError ?? "段评加载失败")
                self.finishLoading(generation: currentGeneration)
            }
        }
    }

    private func loadSnapshot(reference: QidianChapterReference,
                              chapterTitle: String,
                              includeChapterTitle: Bool,
                              readerText: String,
                              generation expectedGeneration: Int,
                              requiresValidation: Bool,
                              forceRefresh: Bool) async {
        var usedStaleCache = false
        if !forceRefresh,
           let cached = await cache.load(bookID: bookID, reference: reference) {
            usedStaleCache = cached.isExpired
            await apply(snapshot: cached.snapshot,
                        reference: reference,
                        chapterTitle: chapterTitle,
                        includeChapterTitle: includeChapterTitle,
                        readerText: readerText,
                        generation: expectedGeneration,
                        requiresValidation: requiresValidation)
            if !cached.isExpired {
                finishLoading(generation: expectedGeneration)
                return
            }
        }

        do {
            try Task.checkCancellation()
            let payload = try await service.loadChapter(reference)
            try Task.checkCancellation()
            let snapshot = ParagraphCommentSnapshot(
                reference: reference,
                section: payload.section,
                sourceParagraphs: payload.sourceParagraphs,
                fetchedAt: Date())
            await cache.save(snapshot, bookID: bookID, reference: reference)
            await apply(snapshot: snapshot,
                        reference: reference,
                        chapterTitle: chapterTitle,
                        includeChapterTitle: includeChapterTitle,
                        readerText: readerText,
                        generation: expectedGeneration,
                        requiresValidation: requiresValidation)
            finishLoading(generation: expectedGeneration)
        } catch is CancellationError {
            finishLoading(generation: expectedGeneration)
        } catch {
            guard generation == expectedGeneration else { return }
            if !usedStaleCache {
                lastError = (error as? LocalizedError)?.errorDescription
                    ?? error.localizedDescription
                setAnchors([])
                announce(lastError ?? "段评加载失败")
            }
            finishLoading(generation: expectedGeneration)
        }
    }

    private func apply(snapshot: ParagraphCommentSnapshot,
                       reference: QidianChapterReference,
                       chapterTitle: String,
                       includeChapterTitle: Bool,
                       readerText: String,
                       generation expectedGeneration: Int,
                       requiresValidation: Bool) async {
        let result = await Task.detached(priority: .utility) {
            ParagraphCommentMatcher.matchWithDiagnostics(
                section: snapshot.section,
                sourceParagraphs: snapshot.sourceParagraphs,
                readerText: readerText,
                includeChapterTitle: includeChapterTitle)
        }.value
        guard generation == expectedGeneration,
              activeReference == reference else { return }
        if !snapshot.section.enableReview || snapshot.section.summaries.isEmpty {
            setAnchors([])
            announce("本章暂无段评")
        } else if requiresValidation && !result.isReliableMapping {
            setAnchors([])
            announce("未找到匹配的起点章节")
        } else {
            setAnchors(result.anchors)
            if result.anchors.isEmpty {
                announce("本章暂无段评")
            } else {
                announce("已加载 \(result.anchors.count) 段段评")
            }
        }
        activeChapterTitle = chapterTitle
        lastError = nil
    }

    private func finishLoading(generation expectedGeneration: Int) {
        guard generation == expectedGeneration else { return }
        isLoading = false
        loadTask = nil
    }

    private func cancelCurrentLoad(clearAnchors: Bool) {
        generation &+= 1
        loadTask?.cancel()
        loadTask = nil
        isLoading = false
        if let reference = activeReference {
            let service = self.service
            Task { await service.cancelChapter(reference) }
        }
        activeReference = nil
        activeFingerprint = ""
        if clearAnchors {
            setAnchors([])
            lastError = nil
        }
    }

    private func clearMarkers() {
        setAnchors([])
        lastError = nil
    }

    private func setAnchors(_ newValue: [ParagraphCommentAnchor]) {
        guard anchors != newValue else { return }
        anchors = newValue
    }

    private func announce(_ message: String) {
        guard shouldAnnounceLoad else { return }
        shouldAnnounceLoad = false
        completionNotice = ParagraphCommentLoadNotice(message: message)
    }

    private static func fingerprint(text: String,
                                    includeChapterTitle: Bool) -> String {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in text.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x100000001b3
        }
        return "\(hash)-\(text.utf16.count)-\(includeChapterTitle ? 1 : 0)"
    }
}
