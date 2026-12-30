import Foundation
import UIKit

@MainActor
protocol BookDocument: AnyObject {
    var bookID: UUID { get }
    var displayTitle: String { get }
    var chapters: [Chapter] { get }
    var format: BookFormat { get }
    var totalCharacters: Int { get }
    /// 书籍简介（EPUB 的 `dc:description`）。本地 TXT 与远程书籍没有时返回 nil。
    var summary: String? { get }
    /// 目录标题：详情页据此挑出首末章。默认与章节标题一致。
    var catalogTitles: [String] { get }

    func content(of chapterIndex: Int, includeChapterTitle: Bool) async throws -> ChapterContent
    /// 强制重新读取指定章节正文。
    /// 远程书绕过正文缓存重新请求书源；本地书丢弃本章解析缓存后重新读取原文件。
    func refreshContent(of chapterIndex: Int, includeChapterTitle: Bool) async throws -> ChapterContent
    func search(query: String, progress: @escaping (Double) -> Void) async -> [SearchResult]
    /// 目录锚点（EPUB）跳转位置。
    func location(forHref href: String) -> (chapterIndex: Int, characterOffset: Int)?
    /// 设置正文净化转换器。传入 nil 表示恢复原始正文。
    /// 实现方需清空已解析章节缓存，保证从原始内容重新应用规则。
    /// 闭包要求 @Sendable：实现方会把它派发到后台线程执行，不在主线程做大量文本处理。
    func setTextPurifier(_ purifier: (@Sendable (String) -> String)?)
    /// 章节的稳定标识（远程书籍用；本地书可为 nil）。
    /// 目录刷新后章节索引可能变化，恢复阅读位置要靠它。
    func stableKey(forChapter index: Int) -> String?
    /// 按稳定标识反查章节索引。
    func chapterIndex(forStableKey key: String) -> Int?
    /// 按资源标识取更高分辨率的插图（全屏查看用）。不支持时返回 nil。
    func image(forResolvedKey key: String, maxPixelSize: Int) async -> UIImage?
    /// 释放全屏查看用的临时图片缓存。
    func releaseFullScreenImages()
    /// 章节预缓存能力：远程书实现，本地书（TXT/EPUB 全文已在本地）默认不支持。
    func preloadChapter(_ index: Int) async -> Bool
    func hasChapterCache(_ index: Int) async -> Bool
    /// 预热：正文已缓存时提前净化，返回净化后文本供排版预热。不支持或未净化返回 nil。
    func purifiedPreview(_ index: Int) async -> String?
    /// 批量查询章节正文缓存状态（目录灰显用）。索引 -> 是否已缓存。
    /// 实现方保证只做内存/文件属性读取，不做网络请求；本地书全部返回 true。
    func chapterCacheStates(for indexes: [Int]) async -> [Int: Bool]
    /// 标记当前正在阅读的章节，供缓存自动清理跳过该章。
    func setActiveReadingChapter(_ index: Int)
    /// 退出阅读器时注销当前章节保护。
    func clearActiveReadingChapter()
}

extension BookDocument {
    func refreshContent(of chapterIndex: Int, includeChapterTitle: Bool) async throws -> ChapterContent {
        try await content(of: chapterIndex, includeChapterTitle: includeChapterTitle)
    }
    var summary: String? { nil }
    var catalogTitles: [String] { chapters.map(\.title) }
    func location(forHref href: String) -> (chapterIndex: Int, characterOffset: Int)? { nil }
    func setTextPurifier(_ purifier: (@Sendable (String) -> String)?) {}
    func stableKey(forChapter index: Int) -> String? { nil }
    func chapterIndex(forStableKey key: String) -> Int? { nil }
    func image(forResolvedKey key: String, maxPixelSize: Int) async -> UIImage? { nil }
    func releaseFullScreenImages() {}
    func preloadChapter(_ index: Int) async -> Bool { false }
    func hasChapterCache(_ index: Int) async -> Bool { true }
    func purifiedPreview(_ index: Int) async -> String? { nil }
    func chapterCacheStates(for indexes: [Int]) async -> [Int: Bool] {
        Dictionary(uniqueKeysWithValues: indexes.map { ($0, true) })
    }
    func setActiveReadingChapter(_ index: Int) {}
    func clearActiveReadingChapter() {}
}
