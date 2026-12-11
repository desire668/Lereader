import SwiftUI
import UIKit

/// 书架列表视图单元格：左侧封面，右侧书名、作者、当前章节、最后一章与真实阅读进度。
struct BookListRow: View {
    let book: Book
    let chapterInfo: LibraryChapterInfoStore.Info?
    let isLoadingChapters: Bool
    let chapterLoadFailed: Bool
    /// 管理模式下的选中状态：在封面上描一圈强调色，与圆形选择框配合。
    var isSelected: Bool = false
    /// 按压态：只放大左侧封面，右侧书名、作者、章节与进度保持原位不动。
    var isPressed: Bool = false

    @EnvironmentObject private var appSettings: AppSettings

    private var progress: Double {
        min(max(book.totalProgress, 0), 1)
    }

    /// 远程书籍的来源书源是否已被删除（或地址已不匹配）。
    private var remoteSourceMissing: Bool {
        guard book.isRemote, let link = book.remoteLink else { return false }
        return link.source(in: BookSourceStore.shared.sources) == nil
    }

    /// 是否漫画书（用于标题旁的标识与「话」单位）。
    private var isComic: Bool {
        guard book.isRemote, let link = book.remoteLink else { return false }
        return link.resolvedIsComic(sources: BookSourceStore.shared.sources)
    }

    private var percentText: String {
        "\(Int((progress * 100).rounded()))%"
    }

    private var currentChapterText: String {
        guard book.hasStarted else { return "尚未开始阅读" }
        // 每次渲染都根据最新 lastReadChapter 取标题，阅读后返回书架即可立即更新。
        if let info = chapterInfo, info.titles.indices.contains(book.lastReadChapter) {
            return "当前阅读：\(info.titles[book.lastReadChapter])"
        }
        if isLoadingChapters { return "当前阅读：正在获取…" }
        return "当前阅读：第 \(book.lastReadChapter + 1) 章"
    }

    private var lastChapterText: String {
        if let title = chapterInfo?.lastTitle, !title.isEmpty {
            return "最后一章：\(title)"
        }
        // 远程书籍不在书架里拉目录，用上次阅读时记录的章数，避免「暂无目录」的误导。
        if book.isRemote, book.remoteChapterCount > 0 {
            return "共 \(book.remoteChapterCount) 章"
        }
        if isLoadingChapters { return "最后一章：正在获取目录…" }
        return chapterLoadFailed ? "最后一章：暂无目录" : "最后一章：等待加载"
    }

    /// 书名遵循阅读设置中的标题字体配置；缺失字体时由 FontProvider 回退系统字体。
    private var bookTitleFont: Font {
        let title = appSettings.defaults.chapterTitle
        let size: CGFloat = 16.5
        let font: UIFont
        if title.followsBodyFont {
            font = FontProvider.font(settings: appSettings.defaults, size: size, weight: .semibold)
        } else {
            font = FontProvider.font(fontID: title.resolvedTitleFontID,
                                     customFontPostScriptName: title.titleCustomFontPostScriptName,
                                     size: size,
                                     weight: .semibold)
        }
        return Font(font)
    }

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            BookCoverView(book: book, compact: true)
                .frame(width: 76, height: 108)
                .fixedSize()
                .overlay {
                    if isSelected {
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .strokeBorder(Color(hex: appSettings.appAccentHex), lineWidth: 2.5)
                    }
                }
                // 只对封面做原地缩放：scaleEffect 不参与布局，右侧文字与进度完全不受影响。
                .scaleEffect(isPressed ? 1.07 : 1)
                .shadow(color: .black.opacity(isPressed ? 0.18 : 0), radius: 10, y: 5)
                .zIndex(isPressed ? 1 : 0)

            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(book.title)
                        .font(bookTitleFont)
                        .foregroundStyle(.primary)
                        // 与网格一致固定单行，超长书名省略，不挤占作者与进度。
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .multilineTextAlignment(.leading)
                    if book.isFavorite {
                        Image(systemName: "star.fill")
                            .font(.system(size: 9))
                            .foregroundStyle(Color(hex: "#C7A24B"))
                    }
                    // 漫画标识：与小说共用同一行，只加一个极小图标，不改变布局高度。
                    if isComic {
                        Image(systemName: "photo.on.rectangle.angled")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .accessibilityLabel("漫画")
                    }
                }

                Text("作者：\(book.displayAuthor)")
                    .font(.system(size: 12.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)

                if remoteSourceMissing {
                    // 书源被删除后书籍仍保留，但必须让用户知道为什么打不开。
                    Text("书源已删除，重新导入书源后即可继续阅读")
                        .font(.system(size: 11))
                        .foregroundStyle(Color.orange)
                        .lineLimit(1)
                }

                Text(currentChapterText)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)

                Text(lastChapterText)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)

                Spacer(minLength: 4)

                HStack(spacing: 8) {
                    GeometryReader { proxy in
                        ZStack(alignment: .leading) {
                            Capsule()
                                .fill(Color.primary.opacity(0.10))
                            Capsule()
                                .fill(Color(hex: appSettings.appAccentHex))
                                .frame(width: max(0, proxy.size.width * progress))
                        }
                    }
                    .frame(height: 4)

                    Text(percentText)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                        .frame(width: 38, alignment: .trailing)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .frame(minHeight: 128, alignment: .center)
        .background(Color.clear)
        .contentShape(Rectangle())
    }
}
