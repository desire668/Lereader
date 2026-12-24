import SwiftUI
import UIKit
import SwiftData
import UniformTypeIdentifiers

enum LibraryLayout: String {
    case grid
    case list
}

@MainActor
final class LibraryViewModel: ObservableObject {
    @Published var searchText = ""
    @Published var sortOrder: BookSortOrder {
        didSet { UserDefaults.standard.set(sortOrder.rawValue, forKey: "swiftread.library.sort") }
    }
    @Published var layout: LibraryLayout {
        didSet { UserDefaults.standard.set(layout.rawValue, forKey: "swiftread.library.layout") }
    }
    @Published var onlyFavorites = false
    @Published var isImporting = false
    @Published var importProgress: Double = 0
    @Published var importStatus = ""
    @Published var alertMessage: String?
    /// 弹窗标题。默认「导入提示」，目录刷新等场景可改成对应标题，
    /// 避免把刷新结果误标成导入错误。
    @Published var alertTitle: String = "导入提示"

    init() {
        let sortRaw = UserDefaults.standard.string(forKey: "swiftread.library.sort") ?? ""
        sortOrder = BookSortOrder(rawValue: sortRaw) ?? .recentRead
        let layoutRaw = UserDefaults.standard.string(forKey: "swiftread.library.layout") ?? ""
        layout = LibraryLayout(rawValue: layoutRaw) ?? .grid
    }

    func visibleBooks(from books: [Book]) -> [Book] {
        var result = books
        if onlyFavorites {
            result = result.filter { $0.isFavorite }
        }
        let query = searchText.trimmed
        if !query.isEmpty {
            result = result.filter {
                $0.title.localizedCaseInsensitiveContains(query) ||
                $0.author.localizedCaseInsensitiveContains(query)
            }
        }
        switch sortOrder {
        case .recentRead:
            result.sort { lhs, rhs in
                let l = lhs.lastReadDate ?? lhs.addedDate
                let r = rhs.lastReadDate ?? rhs.addedDate
                return l > r
            }
        case .recentlyAdded:
            result.sort { $0.addedDate > $1.addedDate }
        case .title:
            result.sort { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        case .progress:
            result.sort { $0.totalProgress > $1.totalProgress }
        }
        return result
    }

    func importFiles(_ urls: [URL], context: ModelContext) async {
        guard !urls.isEmpty else { return }
        isImporting = true
        importProgress = 0
        importStatus = "正在导入…"
        let report = await BookImporter.importFiles(urls, context: context) { [weak self] name, progress in
            self?.importStatus = name
            self?.importProgress = progress
        }
        isImporting = false
        var messages: [String] = []
        if !report.reused.isEmpty {
            let names = report.reused.prefix(3).map { "《\($0.title)》" }.joined(separator: "、")
            messages.append("\(names)已在书架中，未重复导入")
        }
        if !report.failures.isEmpty {
            messages.append(report.failures
                .map { "《\($0.fileName)》\($0.message)" }
                .joined(separator: "\n"))
        }
        if !messages.isEmpty {
            alertTitle = "导入提示"
            alertMessage = messages.joined(separator: "\n")
        }
    }

    /// 外部打开（文件 App / 拖拽 / Open in）时导入并返回可阅读的书籍。
    /// 命中已有内容时直接返回已有书籍，实现去重。
    func importExternalFile(_ url: URL, context: ModelContext) async -> Book? {
        isImporting = true
        importProgress = 0
        importStatus = "正在打开 \(url.lastPathComponent)"
        let report = await BookImporter.importFiles([url], context: context) { [weak self] name, progress in
            self?.importStatus = name
            self?.importProgress = progress
        }
        isImporting = false
        if let failure = report.failures.first {
            alertTitle = "导入提示"
            alertMessage = "《\(failure.fileName)》\(failure.message)"
            return nil
        }
        return report.imported.first ?? report.reused.first
    }
}

enum CoverImageCache {
    private static let cache: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.countLimit = 60
        return cache
    }()

    static func image(for book: Book) -> UIImage? {
        guard let url = BookFileStore.coverURL(for: book) else { return nil }
        let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)?.timeIntervalSince1970 ?? 0
        let key = "\(url.path)-\(Int(modified))" as NSString
        if let cached = cache.object(forKey: key) { return cached }
        guard let image = UIImage(contentsOfFile: url.path) else { return nil }
        cache.setObject(image, forKey: key)
        return image
    }

    static func clear() {
        cache.removeAllObjects()
    }
}

struct BookCoverView: View {
    enum Rendering {
        case flat
        case dimensional
    }

    let book: Book
    var compact: Bool = false
    var rendering: Rendering = .flat

    private var corner: CGFloat {
        switch rendering {
        case .flat:
            return compact ? 6 : 11
        case .dimensional:
            return compact ? 3 : 5.5
        }
    }

    var body: some View {
        Group {
            switch rendering {
            case .flat:
                flatCover
            case .dimensional:
                dimensionalCover
            }
        }
    }

    private var flatCover: some View {
        GeometryReader { proxy in
            coverFace(size: proxy.size)
        }
        .clipShape(RoundedRectangle(cornerRadius: corner, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: corner, style: .continuous)
                .strokeBorder(Color.black.opacity(0.08), lineWidth: 0.6)
        )
        .shadow(color: .black.opacity(0.14), radius: compact ? 3 : 8, x: 0, y: compact ? 1 : 4)
    }

    private var dimensionalCover: some View {
        GeometryReader { proxy in
            let size = proxy.size

            ZStack {
                dimensionalShadow(size: size)

                coverFace(size: size)
                    .overlay { coverLighting }
                    .clipShape(RoundedRectangle(cornerRadius: corner, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: corner, style: .continuous)
                            .strokeBorder(Color.black.opacity(0.12), lineWidth: 0.55)
                    }
            }
            .frame(width: size.width, height: size.height)
        }
    }

    private func coverFace(size: CGSize) -> some View {
        ZStack {
            // 只作为图片解码前的瞬态底色，始终被封面盖住；
            // 不用浅色，避免任何情况下被看成「封面留白」。
            Color(hex: "#1B1F1D")

            if let image = CoverImageCache.image(for: book) {
                // 始终铺满容器：封面四周不允许出现空隙，比例由填满+裁切保证。
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
                    .frame(width: size.width, height: size.height)
                    .clipped()
            } else {
                placeholder
            }

            LinearGradient(colors: [.black.opacity(0.0), .black.opacity(0.16)],
                           startPoint: .center,
                           endPoint: .bottom)
                .allowsHitTesting(false)

            if book.isFavorite {
                VStack {
                    HStack {
                        Spacer()
                        Image(systemName: "star.fill")
                            .font(.system(size: 9))
                            .foregroundStyle(.white.opacity(0.9))
                            .padding(5)
                            .background(.black.opacity(0.28), in: Circle())
                    }
                    Spacer()
                }
                .padding(6)
            }
        }
        .frame(width: size.width, height: size.height)
    }

    private var coverLighting: some View {
        GeometryReader { proxy in
            let size = proxy.size
            let spineWidth = max(compact ? 4.5 : 7, size.width * 0.11)
            let grooveWidth = max(2.2, size.width * 0.026)

            ZStack(alignment: .leading) {
                LinearGradient(
                    stops: [
                        .init(color: .black.opacity(0.30), location: 0),
                        .init(color: .black.opacity(0.18), location: 0.22),
                        .init(color: .black.opacity(0.05), location: 0.64),
                        .init(color: .clear, location: 1)
                    ],
                    startPoint: .leading,
                    endPoint: .trailing
                )
                .frame(width: spineWidth * 0.52)

                LinearGradient(
                    stops: [
                        .init(color: .clear, location: 0),
                        .init(color: .white.opacity(0.05), location: 0.16),
                        .init(color: .white.opacity(0.16), location: 0.5),
                        .init(color: .white.opacity(0.06), location: 0.84),
                        .init(color: .clear, location: 1)
                    ],
                    startPoint: .leading,
                    endPoint: .trailing
                )
                .frame(width: spineWidth * 0.52)

                LinearGradient(
                    stops: [
                        .init(color: .clear, location: 0),
                        .init(color: .black.opacity(0.05), location: 0.26),
                        .init(color: .black.opacity(0.10), location: 0.5),
                        .init(color: .black.opacity(0.05), location: 0.74),
                        .init(color: .clear, location: 1)
                    ],
                    startPoint: .leading,
                    endPoint: .trailing
                )
                .frame(width: grooveWidth + 3)
                .offset(x: spineWidth * 0.48 - 3)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func dimensionalShadow(size: CGSize) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: corner + 1, style: .continuous)
                .fill(Color.black.opacity(compact ? 0.16 : 0.19))
                .frame(width: size.width, height: size.height)
                .blur(radius: compact ? 5 : 11)
                .offset(y: compact ? 3 : 8)

            RoundedRectangle(cornerRadius: corner, style: .continuous)
                .fill(Color.black.opacity(compact ? 0.13 : 0.15))
                .frame(width: size.width, height: size.height)
                .blur(radius: compact ? 1.2 : 2.4)
                .offset(y: compact ? 1.4 : 2.5)
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private var placeholder: some View {
        let palettes: [(Color, Color)] = [
            (Color(hex: "#3E5C50"), Color(hex: "#22342C")),
            (Color(hex: "#3B4A63"), Color(hex: "#1F2838")),
            (Color(hex: "#7A4B3C"), Color(hex: "#472920")),
            (Color(hex: "#5B4560"), Color(hex: "#33263A")),
            (Color(hex: "#8A7448"), Color(hex: "#4E4026"))
        ]
        let palette = palettes[abs(book.title.hashValue) % palettes.count]
        return ZStack {
            LinearGradient(colors: [palette.0, palette.1], startPoint: .topLeading, endPoint: .bottomTrailing)
            VStack(spacing: compact ? 3 : 8) {
                Text(book.title)
                    .font(.custom("Songti SC", size: compact ? 8 : 14))
                    .fontWeight(.semibold)
                    .foregroundStyle(Color(hex: "#F3ECDD"))
                    .multilineTextAlignment(.center)
                    .lineLimit(compact ? 3 : 5)
                    .minimumScaleFactor(0.6)
                    .padding(.horizontal, compact ? 4 : 10)
                if !compact {
                    Rectangle()
                        .fill(Color(hex: "#CFBF9A").opacity(0.5))
                        .frame(width: 22, height: 1)
                    Text(book.displayAuthor)
                        .font(.system(size: 8))
                        .foregroundStyle(Color(hex: "#CFBF9A").opacity(0.85))
                        .lineLimit(1)
                }
            }
            .padding(6)
        }
    }
}
