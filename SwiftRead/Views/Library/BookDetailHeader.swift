import SwiftUI

/// 书籍详情页顶部：左侧封面，右侧书名、作者、来源状态、简介与类型选择。
///
/// 本地书与远程书共用这一份布局，差异数据由调用方传入；
/// 类型选择控件只由远程书提供，本地书没有对应的既有控件。
struct BookDetailHeader<TypeControl: View>: View {
    let book: Book
    let statusText: String
    var formatText: String?
    let summary: String?
    var isLoadingSummary = false
    let accent: Color
    let themeText: Color
    @Binding var summaryExpanded: Bool
    @ViewBuilder var typeControl: () -> TypeControl

    private let coverWidth: CGFloat = 108
    private let summaryLineLimit = 3

    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            cover

            VStack(alignment: .leading, spacing: 8) {
                Text(book.title)
                    .font(.system(size: 20, weight: .semibold))
                    .lineSpacing(2)
                    .fixedSize(horizontal: false, vertical: true)

                HStack(spacing: 6) {
                    Text(book.displayAuthor)
                        .font(.system(size: 12.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)

                    if let formatText, !formatText.isEmpty {
                        Text(formatText)
                            .font(.system(size: 11))
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                    }
                }

                Text(statusText)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(themeText)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(accent.opacity(0.14), in: Capsule())

                summaryBlock
                typeControl()
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassSurface(corner: 18)
    }

    /// 原始封面按比例完整展示；没有封面时复用书架默认占位图。
    private var cover: some View {
        Group {
            if let image = CoverImageCache.image(for: book) {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
            } else {
                BookCoverView(book: book)
                    .frame(width: coverWidth, height: coverWidth * 1.45)
            }
        }
        .frame(width: coverWidth)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .shadow(color: .black.opacity(0.14), radius: 8, y: 4)
    }

    private var summaryBlock: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("简介")
                .font(.system(size: 12, weight: .semibold))

            if let summary, !summary.isEmpty {
                Text(summary)
                    .font(.system(size: 12.5))
                    .foregroundStyle(.secondary)
                    .lineSpacing(3)
                    .lineLimit(summaryExpanded ? nil : summaryLineLimit)
                    .animation(.easeInOut(duration: 0.2), value: summaryExpanded)

                if summary.count > 90 {
                    Button {
                        withAnimation(.easeInOut(duration: 0.22)) {
                            summaryExpanded.toggle()
                        }
                    } label: {
                        HStack(spacing: 3) {
                            Text(summaryExpanded ? "收起" : "展开")
                            Image(systemName: summaryExpanded ? "chevron.up" : "chevron.down")
                                .font(.system(size: 9, weight: .semibold))
                        }
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(accent)
                    }
                    .buttonStyle(.plain)
                }
            } else if isLoadingSummary {
                Text("正在读取…")
                    .font(.system(size: 12))
                    .foregroundStyle(.tertiary)
            } else {
                Text(BookDetailInfo.noSummary)
                    .font(.system(size: 12.5))
                    .foregroundStyle(.secondary)
            }
        }
    }
}
