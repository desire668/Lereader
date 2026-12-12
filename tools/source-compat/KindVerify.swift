import Foundation

/// M19 书源内容类型识别 + 漫画正文链路的真实网络验证。
///
/// 用法：kindverify <BookSources.json> [书源名关键字] [搜索关键词]
///
/// 逐书源打印：
///   1. 原始 bookSourceType（必须保持不变）
///   2. 识别出的业务类型 + 依据 + 命中信号
///   3. 搜索命中数（真实网络）
///   4. 详情（真实网络）
///   5. 目录章节数（真实网络，含 JS 动态生成）
///   6. 首章正文：是否进入 ComicContentService、图片张数、顺序
///
/// 每一步都单独报告成功/失败，不用后一步的成功掩盖前一步的失败。
@main
struct KindVerify {
    static func main() async {
        let args = CommandLine.arguments
        guard args.count >= 2 else {
            print("usage: kindverify <BookSources.json> [keyword] [searchKey]")
            exit(1)
        }
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: args[1])) else {
            print("✗ 读不到书源文件：\(args[1])")
            exit(1)
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let sources = try? decoder.decode([BookSource].self, from: data) else {
            print("✗ 书源文件解码失败（需要 App 落库后的 BookSources.json）")
            exit(1)
        }
        let keyword = args.count >= 3 ? args[2] : ""
        let searchKey = args.count >= 4 ? args[3] : "恋爱"

        for source in sources where keyword.isEmpty || source.name.contains(keyword) {
            await verify(source, searchKey: searchKey)
        }
    }

    static func verify(_ source: BookSource, searchKey: String) async {
        print(String(repeating: "=", count: 78))
        print("书源：\(source.name)")
        print("地址：\(source.sourceURL)")

        // ---- 1. 原始类型 ----
        print("\n[1] 原始 bookSourceType = \(source.type)")

        // ---- 2. 类型识别 ----
        let result = BookContentKindDetector.detect(source)
        print("[2] 识别类型 = \(result.kind.rawValue)（\(result.kind.title)）")
        print("    依据 = \(result.evidence.rawValue)（\(result.evidence.title)）")
        print("    信号 = \(result.signals.joined(separator: " / "))")
        guard result.kind == .comic else {
            print("    ⚠ 未识别为漫画，跳过漫画链路验证")
            return
        }

        let service = BookSourceService.shared

        // ---- 3. 搜索 ----
        print("\n[3] 搜索「\(searchKey)」…")
        var books: [RemoteBook] = []
        do {
            books = try await service.search(keyword: searchKey, source: source, page: 1)
            print("    ✓ 命中 \(books.count) 本")
            if let first = books.first {
                print("    首本：\(first.name) | \(first.author)")
                print("    地址：\(first.bookURL)")
            }
        } catch {
            print("    ✗ 搜索失败：\((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)")
            return
        }
        guard let book = books.first else {
            print("    ✗ 搜索无结果，无法继续")
            return
        }

        // ---- 4. 详情 ----
        print("\n[4] 详情…")
        var detail: RemoteBookDetail?
        do {
            let d = try await service.detail(for: book, source: source)
            detail = d
            print("    ✓ 名称：\(d.name)")
            print("    作者：\(d.author)")
            print("    简介：\(d.intro.prefix(60))")
            print("    章节数：\(d.chapters.count)")
        } catch {
            print("    ✗ 详情失败：\((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)")
        }

        // ---- 5. 目录 ----
        print("\n[5] 目录（走原有 JS 规则）…")
        guard let detail, !detail.chapters.isEmpty else {
            print("    ✗ 目录为空")
            return
        }
        print("    ✓ 章节 \(detail.chapters.count) 话")
        for chapter in detail.chapters.prefix(3) {
            print("      · \(chapter.name) → \(chapter.url)")
        }

        // ---- 6. 正文（必须进入 ComicContentService）----
        print("\n[6] 正文（ComicContentService）…")
        let contentService = ComicContentService()
        let firstChapter = detail.chapters[0]
        let outcome = await contentService.content(for: firstChapter,
                                                  book: book,
                                                  source: source)
        if let content = outcome.content {
            print("    ✓ 图片 \(content.imageURLs.count) 张")
            if content.isLocked {
                print("    ⚠ 章节受限：\(content.lockedNotice ?? "")")
            }
            for (i, url) in content.imageURLs.prefix(5).enumerated() {
                print("      [\(i + 1)] \(url)")
            }
            if content.imageURLs.count > 5 {
                print("      … 共 \(content.imageURLs.count) 张")
            }
            // 顺序校验：地址应互不相同（去重后数量一致说明没有重复项被打乱）
            let unique = Set(content.imageURLs)
            print("    去重后 \(unique.count) 张 \(unique.count == content.imageURLs.count ? "（无重复）" : "（存在重复）")")
        } else if let error = outcome.error {
            print("    ✗ 正文失败：\(error.errorDescription ?? "未知错误")")
        } else {
            print("    ✗ 正文为空")
        }
    }
}
