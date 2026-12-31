import Combine
import Foundation

@MainActor
final class ParagraphCommentCoordinator: ObservableObject {
    @Published private(set) var isEnabled: Bool
    @Published private(set) var anchors: [ParagraphCommentAnchor] = []
    @Published private(set) var isLoading = false
    @Published private(set) var lastError: String?

    private let bookID: UUID
    private let settings: ParagraphCommentSettingsStore
    private let cache: ParagraphCommentCache
    private let service: QidianCommentService

    private var activeReference: QidianChapterReference?
    private var activeFingerprint = ""
    private var activeChapterTitle = ""
    private var generation = 0
    private var loadTask: Task<Void, Never>?

    init(bookID: UUID,
         settings: ParagraphCommentSettingsStore = ParagraphCommentSettingsStore(),
         cache: ParagraphCommentCache = .shared,
         service: QidianCommentService = .shared) {
        self.bookID = bookID
        self.settings = settings
        self.cache = cache
        self.service = service
        self.isEnabled = settings.isEnabled(bookID: bookID)
    }

    var currentReference: QidianChapterReference? { activeReference }
    var currentChapterTitle: String { activeChapterTitle }

    func setEnabled(_ enabled: Bool) {
        guard enabled != isEnabled else { return }
        isEnabled = enabled
        settings.setEnabled(enabled, bookID: bookID)
        if !enabled {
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
        guard let link,
              let reference = QidianChapterReference.resolve(link: link,
                                                             chapterHref: chapterHref) else {
            cancelCurrentLoad(clearAnchors: true)
            activeChapterTitle = chapterTitle
            return
        }

        let fingerprint = Self.fingerprint(text: readerText,
                                           includeChapterTitle: includeChapterTitle)
        if !forceRefresh,
           activeReference == reference,
           activeFingerprint == fingerprint {
            return
        }

        let previousReference = activeReference
        generation &+= 1
        let currentGeneration = generation
        loadTask?.cancel()
        if let previousReference, previousReference != reference {
            let service = self.service
            Task { await service.cancelChapter(previousReference) }
        }

        activeReference = reference
        activeFingerprint = fingerprint
        activeChapterTitle = chapterTitle
        anchors = []
        lastError = nil
        isLoading = true

        let bookID = self.bookID
        let cache = self.cache
        let service = self.service

        loadTask = Task { [weak self] in
            var usedStaleCache = false
            if !forceRefresh,
               let cached = await cache.load(bookID: bookID, reference: reference) {
                usedStaleCache = cached.isExpired
                await self?.apply(snapshot: cached.snapshot,
                                  reference: reference,
                                  chapterTitle: chapterTitle,
                                  includeChapterTitle: includeChapterTitle,
                                  readerText: readerText,
                                  generation: currentGeneration)
                if !cached.isExpired {
                    await MainActor.run {
                        guard let self, self.generation == currentGeneration else { return }
                        self.isLoading = false
                        self.loadTask = nil
                    }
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
                await self?.apply(snapshot: snapshot,
                                  reference: reference,
                                  chapterTitle: chapterTitle,
                                  includeChapterTitle: includeChapterTitle,
                                  readerText: readerText,
                                  generation: currentGeneration)
                await MainActor.run {
                    guard let self, self.generation == currentGeneration else { return }
                    self.isLoading = false
                    self.loadTask = nil
                }
            } catch is CancellationError {
                await MainActor.run {
                    guard let self, self.generation == currentGeneration else { return }
                    self.isLoading = false
                    self.loadTask = nil
                }
            } catch {
                let message = (error as? LocalizedError)?.errorDescription
                    ?? error.localizedDescription
                await MainActor.run {
                    guard let self, self.generation == currentGeneration else { return }
                    self.isLoading = false
                    self.loadTask = nil
                    if !usedStaleCache {
                        self.lastError = message
                        self.anchors = []
                    }
                }
            }
        }
    }

    private func apply(snapshot: ParagraphCommentSnapshot,
                       reference: QidianChapterReference,
                       chapterTitle: String,
                       includeChapterTitle: Bool,
                       readerText: String,
                       generation expectedGeneration: Int) async {
        let matched = await Task.detached(priority: .utility) {
            ParagraphCommentMatcher.match(section: snapshot.section,
                                          sourceParagraphs: snapshot.sourceParagraphs,
                                          readerText: readerText,
                                          includeChapterTitle: includeChapterTitle)
        }.value
        guard generation == expectedGeneration,
              activeReference == reference else { return }
        anchors = matched
        activeChapterTitle = chapterTitle
        lastError = nil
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
            anchors = []
            lastError = nil
        }
    }

    private func clearMarkers() {
        anchors = []
        lastError = nil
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
