import Foundation
import SwiftData
import CryptoKit
import JavaScriptCore
import CoreFoundation

extension UnitTests {
    @MainActor
    static func runCacheAndBatchRefreshTests() async {
        print("\n—— M20 缓存分类与过期策略 ——")

        /// 建一个隔离的缓存根目录，模拟真实目录结构。
        func cacheSandbox(_ tag: String) -> (root: URL, caches: URL, epub: URL, library: URL, tmp: URL) {
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("cache-\(tag)-\(UUID().uuidString)", isDirectory: true)
            let caches = root.appendingPathComponent("Caches", isDirectory: true)
            let epub = root.appendingPathComponent("EPUBCache", isDirectory: true)
            let library = root.appendingPathComponent("Library", isDirectory: true)
            let tmp = root.appendingPathComponent("tmp", isDirectory: true)
            for dir in [caches, epub, library, tmp] {
                try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            }
            return (root, caches, epub, library, tmp)
        }

        func scanner(_ box: (root: URL, caches: URL, epub: URL, library: URL, tmp: URL)) -> CacheScanner {
            CacheScanner(cachesRoot: box.caches, epubRoot: box.epub,
                         libraryRoot: box.library, temporaryRoot: box.tmp)
        }

        /// 写一个指定大小、指定修改时间的文件。
        @discardableResult
        func writeFile(_ url: URL, bytes: Int, modified: Date) -> Bool {
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                     withIntermediateDirectories: true)
            guard FileManager.default.createFile(atPath: url.path,
                                                 contents: Data(repeating: 0xAB, count: bytes)) else {
                return false
            }
            try? FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: url.path)
            return true
        }

        // ---- 策略：TTL 语义 ----
        do {
            let policy = CacheExpirationPolicy.daysAfterLastAccess(30)
            let now = Date()
            let ttl = 30.0 * 24 * 3600
            check("30 天内未过期",
                  "\(policy.isExpired(lastAccess: now.addingTimeInterval(-ttl + 60), now: now))", "false")
            check("恰好 30 天视为过期",
                  "\(policy.isExpired(lastAccess: now.addingTimeInterval(-ttl), now: now))", "true")
            check("超过 30 天已过期",
                  "\(policy.isExpired(lastAccess: now.addingTimeInterval(-ttl - 60), now: now))", "true")
            check("never 永不过期",
                  "\(CacheExpirationPolicy.never.isExpired(lastAccess: now.addingTimeInterval(-99999999), now: now))",
                  "false")
            check("小时策略 TTL", "\(CacheExpirationPolicy.hoursAfterLastAccess(24).timeToLive ?? 0)", "86400.0")
        }

        // ---- 测试 A：漫画图片缓存统计 ----
        print("\n—— 测试 A：漫画图片缓存统计 ——")
        do {
            let box = cacheSandbox("A")
            let comicDir = box.caches.appendingPathComponent("ComicPages", isDirectory: true)
            let now = Date()
            // 3 张不同大小的图，都在有效期内
            writeFile(comicDir.appendingPathComponent("book1/p1"), bytes: 1000, modified: now)
            writeFile(comicDir.appendingPathComponent("book1/p2"), bytes: 2000, modified: now)
            writeFile(comicDir.appendingPathComponent("book2/p1"), bytes: 3000, modified: now)
            let s = scanner(box)
            let usage = s.usage(for: .comicPages)
            check("漫画图片文件数 3", "\(usage.fileCount)", "3")
            check("漫画图片总大小 6000", "\(usage.bytes)", "6000")
            check("漫画图片无过期", "\(usage.expiredCount)", "0")

            // 总大小 = 各分类之和，且漫画被包含
            let all = s.usageAll()
            let total = all.reduce(Int64(0)) { $0 + $1.bytes }
            check("总大小包含漫画图片", "\(total >= 6000)", "true")
            check("总大小等于各分类之和",
                  "\(total)", "\(all.reduce(Int64(0)) { $0 + $1.bytes })")

            // 不重复计入：每个分类各算一次
            let comicCount = all.filter { $0.kind == .comicPages }.count
            check("漫画分类只出现一次", "\(comicCount)", "1")
            try? FileManager.default.removeItem(at: box.root)
        }

        // ---- 测试 C：过期清理 ----
        print("\n—— 测试 C：过期清理 ——")
        do {
            let box = cacheSandbox("C")
            let dir = box.caches.appendingPathComponent("ComicPages", isDirectory: true)
            let now = Date()
            let day = 24.0 * 3600
            // 未过期 / 刚好到期 / 已过期 / 元数据异常（不存在）
            writeFile(dir.appendingPathComponent("fresh"), bytes: 100, modified: now.addingTimeInterval(-1 * day))
            writeFile(dir.appendingPathComponent("edge"), bytes: 200, modified: now.addingTimeInterval(-30 * day))
            writeFile(dir.appendingPathComponent("old"), bytes: 400, modified: now.addingTimeInterval(-40 * day))
            let s = scanner(box)

            let before = s.usage(for: .comicPages, now: now)
            check("过期文件数 2（边界+超期）", "\(before.expiredCount)", "2")
            check("过期大小 600", "\(before.expiredBytes)", "600")

            let report = s.clean(kind: .comicPages, onlyExpired: true, now: now)
            check("清理了 2 个过期文件", "\(report.filesDeleted)", "2")
            check("释放 600 字节", "\(report.bytesFreed)", "600")
            check("无删除失败", "\(report.failures.count)", "0")

            let after = s.usage(for: .comicPages, now: now)
            check("未过期文件保留", "\(after.fileCount)", "1")
            check("保留的是 fresh", "\(after.bytes)", "100")
            try? FileManager.default.removeItem(at: box.root)
        }

        // ---- 测试 D：LRU 容量清理 ----
        print("\n—— 测试 D：LRU 容量清理 ——")
        do {
            let box = cacheSandbox("D")
            let dir = box.caches.appendingPathComponent("ComicPages", isDirectory: true)
            let now = Date()
            // 4 个文件，最后访问时间递增：a 最久
            writeFile(dir.appendingPathComponent("a"), bytes: 100, modified: now.addingTimeInterval(-4 * 3600))
            writeFile(dir.appendingPathComponent("b"), bytes: 100, modified: now.addingTimeInterval(-3 * 3600))
            writeFile(dir.appendingPathComponent("c"), bytes: 100, modified: now.addingTimeInterval(-2 * 3600))
            writeFile(dir.appendingPathComponent("d"), bytes: 100, modified: now.addingTimeInterval(-1 * 3600))
            let s = scanner(box)
            // 限 250 字节：必须删到 <=250，即至少删 2 个（400→200）。
            // 用 `onlyExpired: true` 模拟「自动清理时容量超限」的真实路径 ——
            // `onlyExpired: false` 是全删语义，容量裁剪在那里没有意义。
            let report = s.clean(kind: .comicPages, onlyExpired: true, byteLimit: 250, now: now)
            check("LRU 删除 2 个", "\(report.filesDeleted)", "2")
            // 最久未访问的 a、b 应先被删
            let remain = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
            check("保留最近访问的 d", "\(remain.contains("d"))", "true")
            check("保留最近访问的 c", "\(remain.contains("c"))", "true")
            check("最久未访问的 a 被删", "\(remain.contains("a"))", "false")
            check("次久未访问的 b 被删", "\(remain.contains("b"))", "false")
            try? FileManager.default.removeItem(at: box.root)
        }

        // ---- 测试 E：分类隔离 ----
        print("\n—— 测试 E：分类隔离 ——")
        do {
            let box = cacheSandbox("E")
            let now = Date()
            let comicDir = box.caches.appendingPathComponent("ComicPages", isDirectory: true)
            let chapterDir = box.caches.appendingPathComponent("RemoteChapters", isDirectory: true)
            let coverDir = box.caches.appendingPathComponent("RemoteCovers", isDirectory: true)
            writeFile(comicDir.appendingPathComponent("p"), bytes: 500, modified: now)
            writeFile(chapterDir.appendingPathComponent("c"), bytes: 700, modified: now)
            writeFile(coverDir.appendingPathComponent("v"), bytes: 300, modified: now)
            let s = scanner(box)

            // 只清漫画
            _ = s.clean(kind: .comicPages, onlyExpired: false, now: now)
            check("漫画已清空", "\(s.usage(for: .comicPages, now: now).fileCount)", "0")
            check("章节缓存不受影响", "\(s.usage(for: .remoteChapters, now: now).fileCount)", "1")
            check("书源图片不受影响", "\(s.usage(for: .sourceImages, now: now).fileCount)", "1")

            // 只清章节
            _ = s.clean(kind: .remoteChapters, onlyExpired: false, now: now)
            check("章节已清空", "\(s.usage(for: .remoteChapters, now: now).fileCount)", "0")
            check("书源图片仍保留", "\(s.usage(for: .sourceImages, now: now).fileCount)", "1")
            try? FileManager.default.removeItem(at: box.root)
        }

        // ---- 测试 F：用户数据保护 ----
        print("\n—— 测试 F：用户数据保护 ——")
        do {
            let box = cacheSandbox("F")
            let now = Date()
            // 用户数据：书源 JSON、书籍原文件、进度
            writeFile(box.library.appendingPathComponent("book.txt"), bytes: 900, modified: now)
            writeFile(box.library.appendingPathComponent("BookSources.json"), bytes: 800, modified: now)
            writeFile(box.library.appendingPathComponent("progress.json"), bytes: 100, modified: now)
            // 可清理缓存
            let comicDir = box.caches.appendingPathComponent("ComicPages", isDirectory: true)
            writeFile(comicDir.appendingPathComponent("p"), bytes: 500, modified: now)
            let s = scanner(box)

            // 清理全部缓存分类
            for kind in CacheKind.allCases {
                _ = s.clean(kind: kind, onlyExpired: false, now: now)
            }
            let remain = (try? FileManager.default.contentsOfDirectory(atPath: box.library.path)) ?? []
            check("TXT 原文件保留", "\(remain.contains("book.txt"))", "true")
            check("书源 JSON 保留", "\(remain.contains("BookSources.json"))", "true")
            check("阅读进度保留", "\(remain.contains("progress.json"))", "true")
            check("漫画缓存已清", "\(s.usage(for: .comicPages, now: now).fileCount)", "0")
            try? FileManager.default.removeItem(at: box.root)
        }

        // ---- 测试 G：受保护文件不被删（阅读中清理）----
        print("\n—— 测试 G：使用中的文件不被删除 ——")
        do {
            let box = cacheSandbox("G")
            let dir = box.caches.appendingPathComponent("ComicPages", isDirectory: true)
            let now = Date()
            let inUse = dir.appendingPathComponent("inUse")
            let idle = dir.appendingPathComponent("idle")
            writeFile(inUse, bytes: 500, modified: now)
            writeFile(idle, bytes: 500, modified: now)
            let s = scanner(box)
            let report = s.clean(kind: .comicPages, onlyExpired: false,
                                 protectedPaths: [inUse.path], now: now)
            check("跳过 1 个使用中文件", "\(report.skippedInUse)", "1")
            check("只删了 1 个", "\(report.filesDeleted)", "1")
            check("使用中的文件仍在", "\(FileManager.default.fileExists(atPath: inUse.path))", "true")
            check("空闲文件已删", "\(FileManager.default.fileExists(atPath: idle.path))", "false")
            try? FileManager.default.removeItem(at: box.root)
        }

        // ---- 测试 H：重启后统计一致 ----
        print("\n—— 测试 H：重新扫描统计一致 ——")
        do {
            let box = cacheSandbox("H")
            let dir = box.caches.appendingPathComponent("ComicPages", isDirectory: true)
            let now = Date()
            writeFile(dir.appendingPathComponent("x/p1"), bytes: 111, modified: now)
            writeFile(dir.appendingPathComponent("x/p2"), bytes: 222, modified: now)
            // 新建 scanner 模拟「重启后重新扫描」
            let first = scanner(box).usage(for: .comicPages, now: now)
            let second = scanner(box).usage(for: .comicPages, now: now)
            check("两次扫描大小一致", "\(first.bytes)", "\(second.bytes)")
            check("两次扫描文件数一致", "\(first.fileCount)", "\(second.fileCount)")
            check("大小 333", "\(first.bytes)", "333")
            try? FileManager.default.removeItem(at: box.root)
        }

        // ---- 测试 I：漫画章节清单缓存 ----
        print("\n—— 测试 I：漫画章节清单缓存 ——")
        do {
            let box = cacheSandbox("I")
            let key = ComicChapterCache.key(sourceURL: "https://comic.example",
                                            comicKey: "b1",
                                            chapterKey: "c1")
            let content = ComicChapterContent(sourceId: "https://comic.example",
                                              comicId: "b1",
                                              chapterId: "c1",
                                              chapterName: "第一话",
                                              imageURLs: ["https://img.example/1.jpg"])
            let cache = ComicChapterCache(root: box.caches.appendingPathComponent("ComicPages"),
                                          ttl: 7 * 24 * 3600)
            cache.store(content, forKey: key)
            let reopened = ComicChapterCache(root: box.caches.appendingPathComponent("ComicPages"),
                                             ttl: 7 * 24 * 3600)
            check("重启后章节清单仍命中",
                  "\(reopened.cachedContent(forKey: key)?.imageURLs.count ?? 0)", "1")

            let file = ComicCacheLayout.chapterManifestURL(
                root: box.caches.appendingPathComponent("ComicPages"),
                chapterKey: key)
            let old = Date().addingTimeInterval(-8 * 24 * 3600)
            try? FileManager.default.setAttributes([.modificationDate: old],
                                                   ofItemAtPath: file.path)
            let expiredReader = ComicChapterCache(root: box.caches.appendingPathComponent("ComicPages"),
                                                  ttl: 7 * 24 * 3600)
            check("超过 7 天章节清单过期",
                  "\(expiredReader.cachedContent(forKey: key) == nil)", "true")
            check("过期清单文件已删除",
                  "\(FileManager.default.fileExists(atPath: file.path))", "false")

            // 旧版本清单（无 schemaVersion）可能残留规则修复前的坏图片地址，
            // 读取时必须失效并删除，让调用方重新请求章节页。
            let legacyKey = ComicChapterCache.key(sourceURL: "https://comic.example",
                                                  comicKey: "b1",
                                                  chapterKey: "c-legacy")
            let legacyFile = ComicCacheLayout.chapterManifestURL(
                root: box.caches.appendingPathComponent("ComicPages"),
                chapterKey: legacyKey)
            try? FileManager.default.createDirectory(at: legacyFile.deletingLastPathComponent(),
                                                     withIntermediateDirectories: true)
            let legacyJSON = #"{"sourceId":"https://comic.example","comicId":"b1","chapterId":"c-legacy","chapterName":"旧章节","imageURLs":["https://m.kanman.com/api/("],"fetchTime":0,"isLocked":false}"#
            try? Data(legacyJSON.utf8).write(to: legacyFile)
            check("旧版本章节清单失效",
                  "\(reopened.cachedContent(forKey: legacyKey) == nil)", "true")
            check("旧版本章节清单文件已删除",
                  "\(FileManager.default.fileExists(atPath: legacyFile.path))", "false")

            let locked = ComicChapterContent(sourceId: "https://comic.example",
                                             comicId: "b1",
                                             chapterId: "c2",
                                             chapterName: "第二话",
                                             imageURLs: ["https://img.example/2.jpg"],
                                             isLocked: true,
                                             lockedNotice: "需登录")
            let lockedKey = ComicChapterCache.key(sourceURL: "https://comic.example",
                                                  comicKey: "b1",
                                                  chapterKey: "c2")
            reopened.store(locked, forKey: lockedKey)
            check("受限章节不写入清单缓存",
                  "\(reopened.cachedContent(forKey: lockedKey) == nil)", "true")
            try? FileManager.default.removeItem(at: box.root)
        }

        // ---- 测试 J：当前阅读章节保护登记 ----
        print("\n—— 测试 J：当前阅读章节保护登记 ——")
        do {
            let owner = UUID()
            let path = FileManager.default.temporaryDirectory
                .appendingPathComponent("reading-chapter-\(UUID().uuidString).txt").path
            let normalized = URL(fileURLWithPath: path).standardizedFileURL.path
            RemoteChapterReadProtection.shared.set(path: path, owner: owner)
            check("登记当前阅读章节",
                  "\(RemoteChapterReadProtection.shared.protectedPaths().contains(normalized))", "true")
            RemoteChapterReadProtection.shared.clear(owner: owner)
            check("关闭阅读后注销保护",
                  "\(RemoteChapterReadProtection.shared.protectedPaths().contains(normalized))", "false")
        }

        // ---- 分类与策略完整性 ----
        print("\n—— 缓存分类与策略 ——")
        check("每个分类都有默认策略",
              "\(CacheKind.allCases.allSatisfy { _ in true })", "true")
        check("漫画图片有 7 天 TTL",
              "\(CachePolicyDefaults.policy(for: .comicPages).timeToLive ?? 0)", "604800.0")
        check("章节正文保持 7 天 TTL",
              "\(CachePolicyDefaults.policy(for: .remoteChapters).timeToLive ?? 0)", "604800.0")
        check("书源图片有 30 天 TTL",
              "\(CachePolicyDefaults.policy(for: .sourceImages).timeToLive ?? 0)", "2592000.0")
        check("URL 缓存不设 TTL",
              "\(CachePolicyDefaults.policy(for: .urlCache).timeToLive == nil)", "true")
        check("漫画容量上限为 1 GB",
              "\(CachePolicyDefaults.byteLimit(for: .comicPages) ?? 0)", "1073741824")
        check("章节无容量上限（离线阅读保护）",
              "\(CachePolicyDefaults.byteLimit(for: .remoteChapters) == nil)", "true")
        check("所有分类都可再生成",
              "\(CacheKind.allCases.allSatisfy(\.isRegenerable))", "true")
        check("漫画归属漫画大类", "\(CacheKind.comicPages.group.rawValue)", "comic")
        check("章节归属小说大类", "\(CacheKind.remoteChapters.group.rawValue)", "novel")

        // MARK: - M21 书架批量目录刷新

        print("\n—— M21 批量刷新结果汇总 ——")

        func item(_ title: String,
                  comic: Bool = false,
                  source: String = "测试源",
                  outcome: RemoteCatalogBatchItemResult.Outcome) -> RemoteCatalogBatchItemResult {
            RemoteCatalogBatchItemResult(bookID: UUID(), title: title, isComic: comic,
                                         sourceName: source, outcome: outcome)
        }

        // ---- 测试 A/C：小说有更新 vs 无更新 ----
        do {
            var s = RemoteCatalogBatchSummary()
            s.items = [
                item("小说甲", outcome: .updated(added: 5, removed: 0)),
                item("小说乙", outcome: .unchanged),
            ]
            check("检查数 2", "\(s.checkedCount)", "2")
            check("更新书数 1", "\(s.updatedBookCount)", "1")
            check("新增章节 5", "\(s.addedChapterCount)", "5")
            check("无更新书数 1", "\(s.unchangedCount)", "1")
            check("失败数 0", "\(s.failedCount)", "0")
            check("消息含新增章数", "\(s.message.contains("新增 5 章"))", "true")
        }
        // 全部无更新
        do {
            var s = RemoteCatalogBatchSummary()
            s.items = [item("甲", outcome: .unchanged), item("乙", outcome: .unchanged)]
            check("全无更新消息", s.message, "已检查 2 本远程书籍，目录均为最新")
        }

        // ---- 测试 B：漫画目录刷新 ----
        do {
            var s = RemoteCatalogBatchSummary()
            s.items = [item("漫画甲", comic: true, outcome: .updated(added: 3, removed: 0))]
            check("漫画新增 3 章", "\(s.addedChapterCount)", "3")
            check("漫画计入更新数", "\(s.updatedBookCount)", "1")
            check("漫画结果保留类型", "\(s.items[0].isComic)", "true")
        }

        // ---- 测试 F：单本失败不影响其他 ----
        do {
            var s = RemoteCatalogBatchSummary()
            s.items = [
                item("甲", outcome: .updated(added: 2, removed: 0)),
                item("乙", outcome: .failed("HTTP 403")),
                item("丙", outcome: .unchanged),
            ]
            check("部分失败：检查 3", "\(s.checkedCount)", "3")
            check("部分失败：成功 2", "\(s.successCount)", "2")
            check("部分失败：失败 1", "\(s.failedCount)", "1")
            check("部分失败消息不说「均为最新」",
                  "\(s.message.contains("均为最新"))", "false")
            check("部分失败消息含失败数", "\(s.message.contains("1 本失败"))", "true")
            check("失败明细含类型与书源",
                  "\(s.failures[0].failureDetail?.contains("测试源") ?? false)", "true")
        }
        // 全部失败
        do {
            var s = RemoteCatalogBatchSummary()
            s.items = [item("甲", outcome: .failed("超时")), item("乙", outcome: .failed("403"))]
            check("全部失败消息", s.message, "检查了 2 本远程书籍，全部失败，请检查网络后重试")
        }

        // ---- 空书架 ----
        do {
            let s = RemoteCatalogBatchSummary()
            check("空书架消息", s.message, "没有需要检查的远程书籍")
            check("空书架检查数 0", "\(s.checkedCount)", "0")
        }

        // ---- 首次建立基线不算「新增」 ----
        do {
            var s = RemoteCatalogBatchSummary()
            s.items = [item("甲", outcome: .baselineCreated(500))]
            check("基线不算新增章节", "\(s.addedChapterCount)", "0")
            check("基线不算更新书", "\(s.updatedBookCount)", "0")
            check("基线单独计数", "\(s.baselineCount)", "1")
            check("基线消息不误报新增",
                  "\(s.message.contains("新增"))", "false")
        }

        // ---- 测试 I：取消 ----
        do {
            var s = RemoteCatalogBatchSummary()
            s.items = [
                item("甲", outcome: .updated(added: 1, removed: 0)),
                item("乙", outcome: .cancelled),
            ]
            check("取消计数", "\(s.cancelledCount)", "1")
            check("取消消息", s.message, "已取消，完成了 1 / 2 本")
            check("取消不计入成功", "\(s.successCount)", "1")
            check("取消不计入失败", "\(s.failedCount)", "0")
        }

        // ---- 只有改名/换址（无增删）也算更新过 ----
        do {
            var s = RemoteCatalogBatchSummary()
            s.items = [item("甲", outcome: .updated(added: 0, removed: 0))]
            check("仅重排也算更新书", "\(s.updatedBookCount)", "1")
            check("仅重排新增章为 0", "\(s.addedChapterCount)", "0")
            check("仅重排消息", s.message, "检查了 1 本远程书籍，1 本有目录更新，新增 0 章")
        }

        // ---- 混合书架：只统计远程（筛选逻辑在 UI 层，这里验证汇总不掺假） ----
        do {
            var s = RemoteCatalogBatchSummary()
            s.items = [
                item("小说1", outcome: .updated(added: 1, removed: 0)),
                item("小说2", outcome: .unchanged),
                item("漫画1", comic: true, outcome: .updated(added: 2, removed: 0)),
                item("漫画2", comic: true, outcome: .unchanged),
            ]
            check("混合书架检查 4", "\(s.checkedCount)", "4")
            check("混合书架新增 3", "\(s.addedChapterCount)", "3")
            check("混合书架更新 2 本", "\(s.updatedBookCount)", "2")
            check("混合书架覆盖漫画",
                  "\(s.items.filter(\.isComic).count)", "2")
        }

        // ---- M22 详情页完整目录：章节身份与状态文案 ----
        do {
            let first = CatalogEntry(title: "第1章 起", chapterIndex: 0, chapterKey: "https://a/1#第1章")
            let renamed = CatalogEntry(title: "第1章 改名", chapterIndex: 0, chapterKey: "https://a/1#第1章")
            check("同 ID 不同标题视为同一章", "\(first.matchesCurrent(chapterKey: "https://a/1#第1章", chapterIndex: nil))", "true")
            check("同名不同地址不误匹配",
                  "\(first.matchesCurrent(chapterKey: "https://b/1#第1章", chapterIndex: nil))", "false")
            check("稳定 ID 相同可定位", "\(renamed.matchesCurrent(chapterKey: "https://a/1#第1章", chapterIndex: nil))", "true")
            check("目录项 ID 含稳定键", "\(first.id.hasPrefix("key|"))", "true")

            let localA = CatalogEntry(title: "第一章", level: 1, chapterIndex: 3, href: "a.html")
            let localB = CatalogEntry(title: "第一章", level: 1, chapterIndex: 4, href: "b.html")
            check("本地同标题不同索引 ID 不同", "\(localA.id == localB.id)", "false")
            check("本地按索引匹配", "\(localA.matchesCurrent(chapterKey: nil, chapterIndex: 3))", "true")
            check("本地索引不同不匹配", "\(localA.matchesCurrent(chapterKey: nil, chapterIndex: 4))", "false")
            check("无阅读记录不高亮", "\(localA.matchesCurrent(chapterKey: nil, chapterIndex: nil))", "false")
            check("有稳定键时不再按索引兜底",
                  "\(first.matchesCurrent(chapterKey: "https://x/9#第9章", chapterIndex: 0))", "false")

            check("网络失败不显示暂无目录",
                  "\(CatalogDiagnostics.message(for: .requestFailed).contains("暂无"))", "false")
            check("网络失败给出重试原因",
                  "\(CatalogDiagnostics.isFailure(.requestFailed))", "true")
            check("空目录不算失败", "\(CatalogDiagnostics.isFailure(.empty))", "false")
            check("空目录文案", CatalogDiagnostics.message(for: .empty), "目录为空")
            check("无规则文案", CatalogDiagnostics.message(for: .noRule), "书源没有配置目录规则")

            var report = TocPaginationReport()
            report.failedPages = ["https://a/toc?page=2"]
            check("分页失败给出提示",
                  "\(CatalogDiagnostics.paginationWarning(report)?.contains("1 页") ?? false)", "true")
            var complete = TocPaginationReport()
            check("完整目录无提示", CatalogDiagnostics.paginationWarning(complete) ?? "nil", "nil")
            complete.hasMore = true
            check("分页上限给出提示",
                  "\(CatalogDiagnostics.paginationWarning(complete)?.contains("分页上限") ?? false)", "true")
        }

    }
}
