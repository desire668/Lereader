import Foundation

/// 远程阅读链路校验（真实网络，排查/验收用，不参与 App 构建）。
///
/// 用法：readverify <BookSources.json> [书源名关键字] [书名关键字]
/// 校验内容：真实目录 → 首/中/末章正文 → 章节互不串文 → 进度按章节 ID 恢复 → 缓存命中。
@main
struct ReadVerify {
    static func main() async {
        let args = CommandLine.arguments
        guard args.count >= 2 else {
            print("usage: readverify <BookSources.json> [keyword]")
            exit(1)
        }
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: args[1])) else { exit(1) }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let sources = try? decoder.decode([BookSource].self, from: data) else { exit(1) }
        let keyword = args.count >= 3 ? args[2] : ""
        let bookKeyword = args.count >= 4 ? args[3] : ""

        for source in sources where keyword.isEmpty || source.name.contains(keyword) {
            print(String(repeating: "=", count: 78))
            print("\(source.name) | \(source.sourceURL)")
            await verify(source, bookKeyword: bookKeyword)
        }
    }

    static func verify(_ source: BookSource, bookKeyword: String = "") async {
        let service = BookSourceService.shared
        var books: [RemoteBook] = []
        // 指定书籍地址时直接打开该书（用于复验已知的大目录），
        // 指定书名时走真实搜索。
        if bookKeyword.hasPrefix("http") {
            books = [RemoteBook(sourceID: source.id,
                                name: bookKeyword,
                                author: "",
                                kind: "",
                                intro: "",
                                coverURL: "",
                                bookURL: bookKeyword,
                                lastChapter: "")]
        } else if !bookKeyword.isEmpty, !source.searchURL.isEmpty,
           let hits = try? await service.search(keyword: bookKeyword, source: source),
           let hit = hits.first(where: { $0.name.contains(bookKeyword) }) ?? hits.first {
            books = [hit]
        }
        if books.isEmpty {
            for category in (await service.categoriesAsync(for: source)).filter({ !$0.url.isEmpty }).prefix(3) {
                if let list = try? await service.books(in: category, source: source, page: 1, forceRefresh: true),
                   !list.isEmpty { books = list; break }
            }
        }
        if books.isEmpty, !source.searchURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let ruleKeyword = source.ruleDictionary("ruleSearch")["checkKeyWord"]?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let fallbackKeyword = bookKeyword.isEmpty
                ? (ruleKeyword.isEmpty ? "小说" : ruleKeyword)
                : bookKeyword
            if let hits = try? await service.search(keyword: fallbackKeyword, source: source),
               !hits.isEmpty {
                books = hits
            }
        }
        guard let book = books.first else {
            print("  ✗ 列表为空（站点不可达或无书籍）")
            return
        }
        let link = RemoteBookLink(book: book, source: source)
        let provider = DirectProvider(source: source)
        let cacheDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("readverify-\(UUID().uuidString)", isDirectory: true)
        let cache = RemoteChapterCache(provider: provider, directory: cacheDir)

        let started = Date()
        let detail: RemoteBookDetail
        do {
            detail = try await cache.tableOfContents(link: link)
        } catch {
            print("  ✗ 目录失败：\((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)")
            return
        }
        let chapters = detail.chapters
        let ms = Int(Date().timeIntervalSince(started) * 1000)
        print("  书: \(book.name) → \(chapters.count) 章 / 目录 \(ms)ms")
        guard let first = chapters.first, let last = chapters.last else {
            print("  ✗ 目录为空（\(detail.tocIssue?.label ?? "未知")）")
            return
        }
        let middleIndex = chapters.count / 2
        let middle = chapters[middleIndex]
        print("  首章: \(first.name) · 中章: \(middle.name)（#\(middleIndex + 1)） · 末章: \(last.name)")

        var texts: [String: String] = [:]
        for (label, chapter) in [("首章", first), ("中章", middle), ("末章", last)] {
            let t0 = Date()
            do {
                let text = try await cache.text(for: chapter, link: link)
                let cost = Int(Date().timeIntervalSince(t0) * 1000)
                let quality = ContentQuality.evaluate(text, chapterTitle: chapter.name, bookTitle: book.name)
                texts[label] = text
                print("  \(label)正文: \(text.count) 字 · 质量 \(quality.score) · \(cost)ms · 开头：\(text.prefix(26).replacingOccurrences(of: "\n", with: " "))")
                checkQuality(quality, label: label)
            } catch {
                print("  \(label)正文: ✗ \((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)")
            }
        }

        // 不同章节不能复用同一段正文。
        let distinct = Set([texts["首章"], texts["中章"], texts["末章"]].compactMap { $0 }).count
        let expected = texts.count
        print("  正文互不串文: \(distinct == expected ? "是" : "否")（\(distinct)/\(expected) 段不同）")

        // 缓存：再次读取同一章应明显更快且文本一致。
        if let text = texts["中章"] {
            let t0 = Date()
            let again = (try? await cache.text(for: middle, link: link)) ?? ""
            let cost = Int(Date().timeIntervalSince(t0) * 1000)
            print("  缓存命中: \(again == text ? "是" : "否") · \(cost)ms")
        }

        // 进度恢复：目录刷新后按章节 ID 找回原位置。
        let keys = chapters.map(\.id)
        let restored = ChapterLocator.index(preferredKey: middle.id, storedIndex: 0, chapterKeys: keys)
        print("  进度恢复: 章节 ID → 索引 \(restored)（期望 \(middleIndex)）\(restored == middleIndex ? " ✓" : " ✗")")

        // 模拟「目录新增/删除后索引偏移」：ID 仍应命中。
        let shifted = ChapterLocator.index(preferredKey: middle.id, storedIndex: 0,
                                           chapterKeys: keys + ["新增章节"])
        print("  目录变化后恢复: \(shifted)\(shifted == middleIndex ? " ✓" : " ✗")")

        // 松鹤一类逐章 POST：确认章节本身带请求体。
        if let spec = middle.requestSpec {
            print("  逐章请求: \(spec.method) · body \(spec.body?.count ?? 0)B · headers \(spec.headers.count)")
        } else {
            print("  逐章请求: GET（无额外请求体）")
        }

        try? FileManager.default.removeItem(at: cacheDir)
    }

    static func checkQuality(_ quality: ContentQuality, label: String) {
        if quality.verdict == .fail {
            print("    ⚠️ \(label)质量不合格：\(quality.summary)")
        }
    }

    /// 直接用传入的书源取数，避免依赖 App 内的 BookSourceStore（命令行环境没有 UI 生命周期）。
    struct DirectProvider: RemoteChapterProviding {
        let source: BookSource

        func tableOfContents(link: RemoteBookLink) async throws -> RemoteBookDetail {
            try await BookSourceService.shared.detail(for: link.remoteBook, source: source)
        }

        func chapterText(_ chapter: RemoteChapter, link: RemoteBookLink) async throws -> String {
            let content = try await BookSourceService.shared.content(for: chapter,
                                                                     book: link.remoteBook,
                                                                     source: source)
            return content.text
        }
    }
}
