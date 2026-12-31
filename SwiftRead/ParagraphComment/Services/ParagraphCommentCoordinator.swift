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
    private let service: ParagraphCommentService
    private let mappingService: any ParagraphCommentBookMappingResolving
    private let fanqieMappingService: any ParagraphCommentBookMappingResolving

    private var activeReference: ParagraphCommentReference?
    private var activeFingerprint = ""
    private var activeChapterTitle = ""
    private var generation = 0
    private var loadTask: Task<Void, Never>?
    private var shouldAnnounceLoad = false

    init(bookID: UUID,
         settings: ParagraphCommentSettingsStore = ParagraphCommentSettingsStore(),
         cache: ParagraphCommentCache = .shared,
         service: ParagraphCommentService = .shared,
         mappingService: any ParagraphCommentBookMappingResolving = QidianBookMappingService.shared,
         fanqieMappingService: any ParagraphCommentBookMappingResolving = FanqieBookMappingService.shared) {
        self.bookID = bookID
        self.settings = settings
        self.cache = cache
        self.service = service
        self.mappingService = mappingService
        self.fanqieMappingService = fanqieMappingService
        self.isEnabled = settings.isEnabled(bookID: bookID)
    }

    var currentReference: ParagraphCommentReference? { activeReference }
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

        loadTask = Task { [weak self] in
            guard let self else { return }
            let candidates = await self.resolveCandidates(
                link: link,
                bookTitle: bookTitle,
                author: author,
                chapterIndex: chapterIndex,
                chapterHref: chapterHref,
                chapterTitle: chapterTitle,
                timeout: 20)
            guard !Task.isCancelled, self.generation == currentGeneration else { return }
            guard !candidates.isEmpty else {
                self.activeReference = nil
                self.setAnchors([])
                self.announce("未找到匹配的起点或番茄章节")
                self.finishLoading(generation: currentGeneration)
                return
            }

            var lastFailure: Error?
            for (index, candidate) in candidates.enumerated() {
                guard !Task.isCancelled, self.generation == currentGeneration else { return }
                do {
                    let attempt = try await self.loadSnapshot(
                        reference: candidate.reference,
                        chapterTitle: chapterTitle,
                        includeChapterTitle: includeChapterTitle,
                        readerText: readerText,
                        generation: currentGeneration,
                        requiresValidation: candidate.requiresValidation,
                        forceRefresh: forceRefresh)
                    guard !Task.isCancelled, self.generation == currentGeneration else { return }
                    let inconclusive = candidate.requiresValidation
                        && (!attempt.hasSummaries || !attempt.result.isReliableMapping)
                    if inconclusive, index + 1 < candidates.count {
                        self.activeReference = nil
                        continue
                    }
                    self.decide(attempt,
                                requiresValidation: candidate.requiresValidation)
                    self.finishLoading(generation: currentGeneration)
                    return
                } catch is CancellationError {
                    self.finishLoading(generation: currentGeneration)
                    return
                } catch {
                    lastFailure = error
                    if index + 1 < candidates.count { continue }
                    self.lastError = (error as? LocalizedError)?.errorDescription
                        ?? error.localizedDescription
                    self.setAnchors([])
                    self.announce(self.lastError ?? "段评加载失败")
                    self.finishLoading(generation: currentGeneration)
                    return
                }
            }
            if let lastFailure {
                self.lastError = (lastFailure as? LocalizedError)?.errorDescription
                    ?? lastFailure.localizedDescription
            } else {
                self.lastError = "未找到匹配的起点或番茄章节"
            }
            self.setAnchors([])
            self.announce(self.lastError ?? "段评加载失败")
            self.finishLoading(generation: currentGeneration)
        }
    }

    private struct Candidate {
        let reference: ParagraphCommentReference
        let requiresValidation: Bool
    }

    private struct SnapshotAttempt {
        let result: ParagraphCommentMatchResult
        let hasSummaries: Bool
    }

    private func resolveCandidates(link: RemoteBookLink?,
                                   bookTitle: String,
                                   author: String,
                                   chapterIndex: Int,
                                   chapterHref: String?,
                                   chapterTitle: String,
                                   timeout: TimeInterval) async -> [Candidate] {
        if let link,
           let direct = ParagraphCommentReference.resolve(link: link,
                                                          chapterHref: chapterHref) {
            return [Candidate(reference: direct, requiresValidation: false)]
        }

        let qidianService = mappingService
        let fanqieService = fanqieMappingService
        async let qidianTask = Self.optionalResolve(qidianService,
                                                    bookTitle: bookTitle,
                                                    author: author,
                                                    chapterTitle: chapterTitle,
                                                    chapterIndex: chapterIndex,
                                                    timeout: timeout)
        async let fanqieTask = Self.optionalResolve(fanqieService,
                                                    bookTitle: bookTitle,
                                                    author: author,
                                                    chapterTitle: chapterTitle,
                                                    chapterIndex: chapterIndex,
                                                    timeout: timeout)
        let (qidian, fanqie) = await (qidianTask, fanqieTask)
        var references: [ParagraphCommentReference] = []
        let hint = hintedProvider(link: link)
        if hint == .fanqie {
            if let fanqie { references.append(fanqie) }
            if let qidian { references.append(qidian) }
        } else {
            if let qidian { references.append(qidian) }
            if let fanqie { references.append(fanqie) }
        }
        var seen = Set<String>()
        return references
            .filter { seen.insert($0.key).inserted }
            .map { Candidate(reference: $0, requiresValidation: true) }
    }

    private nonisolated static func optionalResolve(
        _ service: any ParagraphCommentBookMappingResolving,
        bookTitle: String,
        author: String,
        chapterTitle: String,
        chapterIndex: Int,
        timeout: TimeInterval) async -> ParagraphCommentReference? {
        do {
            try Task.checkCancellation()
            return try await service.resolveChapter(bookTitle: bookTitle,
                                                    author: author,
                                                    chapterTitle: chapterTitle,
                                                    chapterIndex: chapterIndex,
                                                    timeout: timeout)
        } catch is CancellationError {
            return nil
        } catch {
            return nil
        }
    }

    private func hintedProvider(link: RemoteBookLink?) -> ParagraphCommentProvider? {
        guard let link else { return nil }
        for raw in [link.sourceURL, link.bookURL] {
            guard let host = URL(string: raw)?.host?.lowercased() else { continue }
            if host == "qidian.com" || host.hasSuffix(".qidian.com") { return .qidian }
            if host == "fanqienovel.com" || host.hasSuffix(".fanqienovel.com") { return .fanqie }
        }
        if link.sourceName.contains("番茄") { return .fanqie }
        if link.sourceName.contains("起点") { return .qidian }
        return nil
    }

    private func loadSnapshot(reference: ParagraphCommentReference,
                              chapterTitle: String,
                              includeChapterTitle: Bool,
                              readerText: String,
                              generation expectedGeneration: Int,
                              requiresValidation: Bool,
                              forceRefresh: Bool) async throws -> SnapshotAttempt {
        var usedStaleCache = false
        if !forceRefresh,
           let cached = await cache.load(bookID: bookID, reference: reference) {
            usedStaleCache = cached.isExpired
            let attempt = await apply(snapshot: cached.snapshot,
                                      reference: reference,
                                      chapterTitle: chapterTitle,
                                      includeChapterTitle: includeChapterTitle,
                                      readerText: readerText,
                                      generation: expectedGeneration,
                                      requiresValidation: requiresValidation)
            if !cached.isExpired {
                return attempt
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
            return await apply(snapshot: snapshot,
                               reference: reference,
                               chapterTitle: chapterTitle,
                               includeChapterTitle: includeChapterTitle,
                               readerText: readerText,
                               generation: expectedGeneration,
                               requiresValidation: requiresValidation)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            guard generation == expectedGeneration else { throw CancellationError() }
            if !usedStaleCache {
                throw error
            }
            if let cached = await cache.load(bookID: bookID, reference: reference)?.snapshot {
                return await apply(snapshot: cached,
                                   reference: reference,
                                   chapterTitle: chapterTitle,
                                   includeChapterTitle: includeChapterTitle,
                                   readerText: readerText,
                                   generation: expectedGeneration,
                                   requiresValidation: requiresValidation)
            }
            throw error
        }
    }

    private func apply(snapshot: ParagraphCommentSnapshot,
                       reference: ParagraphCommentReference,
                       chapterTitle: String,
                       includeChapterTitle: Bool,
                       readerText: String,
                       generation expectedGeneration: Int,
                       requiresValidation: Bool) async -> SnapshotAttempt {
        let result = await Task.detached(priority: .utility) {
            ParagraphCommentMatcher.matchWithDiagnostics(
                section: snapshot.section,
                sourceParagraphs: snapshot.sourceParagraphs,
                readerText: readerText,
                includeChapterTitle: includeChapterTitle)
        }.value
        let hasSummaries = snapshot.section.enableReview && !snapshot.section.summaries.isEmpty
        guard generation == expectedGeneration else {
            return SnapshotAttempt(result: result, hasSummaries: hasSummaries)
        }
        activeReference = reference
        activeChapterTitle = chapterTitle
        lastError = nil
        if hasSummaries, !requiresValidation || result.isReliableMapping {
            setAnchors(result.anchors)
        } else {
            setAnchors([])
        }
        return SnapshotAttempt(result: result, hasSummaries: hasSummaries)
    }

    private func decide(_ attempt: SnapshotAttempt, requiresValidation: Bool) {
        if !attempt.hasSummaries {
            setAnchors([])
            announce("本章暂无段评")
        } else if requiresValidation && !attempt.result.isReliableMapping {
            setAnchors([])
            announce("未找到匹配的起点或番茄章节")
        } else if attempt.result.anchors.isEmpty {
            setAnchors([])
            announce("本章暂无段评")
        } else {
            setAnchors(attempt.result.anchors)
            announce("已加载 \(attempt.result.anchors.count) 段段评")
        }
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
