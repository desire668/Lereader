import SwiftUI

struct ParagraphCommentList: View {
    let comments: [ParagraphComment]
    let theme: ReadingTheme

    var body: some View {
        LazyVStack(alignment: .leading, spacing: 0) {
            ForEach(comments) { comment in
                ParagraphCommentRow(comment: comment, theme: theme)
                if comment.id != comments.last?.id {
                    Divider()
                        .overlay(theme.divider)
                        .padding(.vertical, 12)
                }
            }
        }
    }
}

private struct ParagraphCommentRow: View {
    let comment: ParagraphComment
    let theme: ReadingTheme

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(comment.displayName)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(theme.textColor)
                    .lineLimit(1)
                ForEach(comment.tags, id: \.self) { tag in
                    Text(tag)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(theme.accent)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(theme.accent.opacity(0.12),
                                    in: Capsule())
                }
                Spacer(minLength: 8)
                if let time = comment.timeText?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !time.isEmpty {
                    Text(time)
                        .font(.system(size: 11))
                        .foregroundStyle(theme.secondaryColor)
                        .lineLimit(1)
                }
            }

            Text(comment.content)
                .font(.system(size: 15))
                .foregroundStyle(theme.textColor)
                .fixedSize(horizontal: false, vertical: true)

            if comment.likeCount > 0 || comment.replyCount > 0 {
                HStack(spacing: 12) {
                    if comment.likeCount > 0 {
                        Label("\(comment.likeCount)", systemImage: "hand.thumbsup")
                    }
                    if comment.replyCount > 0 {
                        Label("\(comment.replyCount)", systemImage: "bubble.left")
                    }
                }
                .font(.system(size: 11))
                .foregroundStyle(theme.secondaryColor)
            }
        }
    }
}
