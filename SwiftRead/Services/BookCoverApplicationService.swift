import Foundation
import SwiftData

enum BookCoverDownloadResult: Sendable {
    case data(Data)
    case failure(String)
}

enum BookCoverApplyOutcome: Equatable, Sendable {
    case success
    case cancelled
    case failure(String)
}

struct BookCoverApplicationService {
    typealias Downloader = @Sendable (BookCoverCandidate) async -> BookCoverDownloadResult
    typealias Saver = @Sendable (Data, UUID) -> String?
    typealias Remover = @Sendable (String) -> Bool

    let downloader: Downloader
    let saver: Saver
    let remover: Remover

    @MainActor
    func apply(_ candidate: BookCoverCandidate,
               to book: Book,
               context: ModelContext) async -> BookCoverApplyOutcome {
        guard isPresent(book, in: context) else { return .failure("书籍已删除") }
        let previous = book.customCoverFileName

        let downloaded = await downloader(candidate)
        guard !Task.isCancelled else { return .cancelled }
        guard isPresent(book, in: context) else { return .failure("书籍已删除") }

        let data: Data
        switch downloaded {
        case .data(let value):
            data = value
        case .failure(let message):
            return .failure(message)
        }

        guard !Task.isCancelled else { return .cancelled }
        guard let fileName = saver(data, book.id) else {
            return .failure("封面保存失败")
        }

        book.customCoverFileName = fileName
        do {
            try context.save()
        } catch {
            book.customCoverFileName = previous
            if fileName != previous {
                _ = remover(fileName)
            }
            return .failure("封面保存失败")
        }

        return .success
    }

    @MainActor
    func restoreOriginal(for book: Book, context: ModelContext) -> BookCoverApplyOutcome {
        guard isPresent(book, in: context) else { return .failure("书籍已删除") }
        guard let previous = book.customCoverFileName, !previous.isEmpty else {
            return .success
        }

        book.customCoverFileName = nil
        do {
            try context.save()
        } catch {
            book.customCoverFileName = previous
            return .failure("封面保存失败")
        }

        return .success
    }

    @MainActor
    private func isPresent(_ book: Book, in context: ModelContext) -> Bool {
        let id = book.id
        let descriptor = FetchDescriptor<Book>(predicate: #Predicate { $0.id == id })
        return (try? context.fetch(descriptor))?.contains { $0 === book } ?? false
    }
}
