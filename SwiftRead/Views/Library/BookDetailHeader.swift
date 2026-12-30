import SwiftUI

/// 书籍详情页顶部：左侧封面，右侧书名、作者、来源状态与类型选择，
/// 简介放在封面和类型选择下方，默认三行，超出时在末尾展开。
///
/// 本地书与远程书共用这一份布局，差异数据由调用方传入；
/// 类型选择控件只由远程书提供，本地书没有对应的既有控件。
enum BookDetailHeaderCover {
    case book(Book)
    case remote(urlString: String, sourceID: UUID?, referer: String?)
}

struct BookDetailHeader<TypeControl: View>: View {
    let cover: BookDetailHeaderCover
    let title: String
    let author: String
    let statusText: String
    var formatText: String?
    let summary: String?
    var isLoadingSummary = false
    let accent: Color
    let themeText: Color
    @Binding var summaryExpanded: Bool
    var onCoverTap: (() -> Void)? = nil
    @ViewBuilder var typeControl: () -> TypeControl

    private let coverWidth: CGFloat = 108

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 14) {
                coverView

                VStack(alignment: .leading, spacing: 8) {
                    Text(title)
                        .font(.system(size: 20, weight: .semibold))
                        .lineSpacing(2)
                        .fixedSize(horizontal: false, vertical: true)

                    HStack(spacing: 6) {
                        Text(author)
                            .font(.system(size: 12.5))
                            .foregroundStyle(.secondary)
                            .lineLimit(2)

                        Text(statusText)
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(themeText)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(accent.opacity(0.14), in: Capsule())
                            .fixedSize()

                        if let formatText, !formatText.isEmpty {
                            Text(formatText)
                                .font(.system(size: 11))
                                .foregroundStyle(.tertiary)
                                .lineLimit(1)
                        }
                    }

                    typeControl()
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            summaryBlock
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassSurface(corner: 18)
    }

    @ViewBuilder
    private var coverView: some View {
        if let onCoverTap {
            Button(action: onCoverTap) {
                coverContent
            }
            .buttonStyle(.plain)
            .accessibilityLabel("更换封面")
        } else {
            coverContent
        }
    }

    /// 原始封面按比例完整展示；没有封面时复用书架默认占位图。
    @ViewBuilder
    private var coverContent: some View {
        switch cover {
        case .book(let book):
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
        case .remote(let urlString, let sourceID, let referer):
            RemoteCoverView(urlString: urlString, sourceID: sourceID, referer: referer)
                .frame(width: coverWidth, height: coverWidth * 1.45)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .shadow(color: .black.opacity(0.14), radius: 8, y: 4)
        }
    }

    private var summaryBlock: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("简介")
                .font(.system(size: 12, weight: .semibold))

            if let summary, !summary.isEmpty {
                CollapsibleSummaryText(text: summary,
                                       accent: accent,
                                       expanded: $summaryExpanded)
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

/// 简介折叠文本：默认最多三行，溢出时把「展开」放在第三行末尾。
///
/// SwiftUI 没有公开的「Text 是否被截断」接口，这里用同样宽度的隐藏文本
/// 测量完整高度，再和可见区域高度比较。只测一段简介，开销可以忽略。
private struct CollapsibleSummaryText: View {
    let text: String
    let accent: Color
    @Binding var expanded: Bool

    @State private var fullHeight: CGFloat = 0
    @State private var visibleHeight: CGFloat = 0
    /// 折叠状态下测得的溢出结果。展开后高度相等，不能再据此判断，
    /// 否则「收起」按钮会在展开的一瞬间消失。
    @State private var isOverflowing = false

    var body: some View {
        HStack(alignment: .bottom, spacing: 5) {
            Text(text)
                .font(.system(size: 12.5))
                .foregroundStyle(.secondary)
                .lineSpacing(3)
                .lineLimit(expanded ? nil : 3)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
                .background {
                    GeometryReader { proxy in
                        Color.clear
                            .preference(key: SummaryVisibleHeightKey.self, value: proxy.size.height)
                    }
                }
                .overlay(alignment: .topLeading) {
                    if !expanded {
                        Text(text)
                            .font(.system(size: 12.5))
                            .lineSpacing(3)
                            .fixedSize(horizontal: false, vertical: true)
                            .hidden()
                            .background {
                                GeometryReader { proxy in
                                    Color.clear
                                        .preference(key: SummaryFullHeightKey.self, value: proxy.size.height)
                                }
                            }
                            .allowsHitTesting(false)
                    }
                }

            if expanded || isOverflowing {
                Button {
                    withAnimation(.easeInOut(duration: 0.22)) {
                        expanded.toggle()
                    }
                } label: {
                    Text(expanded ? "收起" : "展开")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(accent)
                        .padding(.vertical, 2)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .fixedSize()
            }
        }
        .onPreferenceChange(SummaryFullHeightKey.self) { height in
            fullHeight = height
            updateOverflow()
        }
        .onPreferenceChange(SummaryVisibleHeightKey.self) { height in
            visibleHeight = height
            updateOverflow()
        }
    }

    private func updateOverflow() {
        guard !expanded, fullHeight > 0, visibleHeight > 0 else { return }
        isOverflowing = fullHeight > visibleHeight + 0.5
    }
}

private struct SummaryFullHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

private struct SummaryVisibleHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}
