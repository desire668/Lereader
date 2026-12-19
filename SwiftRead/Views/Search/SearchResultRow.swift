import SwiftUI

/// 详情页跳转目标：把「结果来自哪个书源」和书籍本身绑在一起传递。
///
/// 必须带 `BookSource`：详情、目录、正文全部要用这一条书源的规则与请求头，
/// 只传书名会迫使下游重新搜索，容易串到别的书源。
struct SearchDetailTarget: Identifiable {
    let id = UUID()
    let book: RemoteBook
    let source: BookSource
}

/// 多源搜索结果的统一行。
///
/// 全局搜索与 M15-B 的单源/多源搜索共用同一份行样式：封面、书名、作者、
/// 来源书源、最新章节。来源永远可见，同名书不会因为长得一样而被误认为同一本。
struct SearchResultRow: View {
    let hit: RemoteSearchHit
    let accent: Color
    /// 单源搜索面板里还有空间，额外显示两行简介；全局搜索保持紧凑。
    var showsIntro: Bool = false

    @Environment(\.colorScheme) private var colorScheme

    /// 主题色在深色底上会发暗，来源标签必须始终可辨认。
    private var badgeColor: Color { accent.legibleOnDark(colorScheme == .dark) }

    var body: some View {
        HStack(alignment: .top, spacing: 11) {
            RemoteCoverView(urlString: hit.book.coverURL, compact: true,
                            sourceID: hit.sourceID,
                            referer: hit.book.bookURL.isEmpty ? hit.sourceURL : hit.book.bookURL)
                .frame(width: 56, height: 80)

            VStack(alignment: .leading, spacing: 4) {
                Text(hit.book.name)
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)

                Text(hit.book.displayAuthor)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)

                HStack(spacing: 6) {
                    Text(hit.sourceName)
                        .font(.system(size: 10.5))
                        .foregroundStyle(badgeColor)
                        .lineLimit(1)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(badgeColor.opacity(0.12), in: Capsule())

                    if !hit.book.kind.isEmpty {
                        Text(hit.book.kind)
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }

                // 最新章节：书源没给就整行不显示，不留空占位。
                if !hit.book.lastChapter.trimmed.isEmpty {
                    Text("最新 \(hit.book.lastChapter.trimmed)")
                        .font(.system(size: 11))
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                        .multilineTextAlignment(.leading)
                }

                if showsIntro, !hit.book.intro.trimmed.isEmpty {
                    Text(LegadoTextNormalizer.normalizeIntro(hit.book.intro))
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                }
            }

            Spacer(minLength: 0)
        }
        .contentShape(Rectangle())
        .padding(.vertical, 3)
    }
}
