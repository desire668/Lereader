import SwiftUI

struct ParagraphCommentSheet: View {
    @Environment(\.dismiss) private var dismiss
    @StateObject private var model: ParagraphCommentDetailModel
    let theme: ReadingTheme

    init(marker: ParagraphCommentMarker,
         theme: ReadingTheme,
         cache: ParagraphCommentCache = .shared,
         service: QidianCommentService = .shared) {
        self.theme = theme
        _model = StateObject(wrappedValue: ParagraphCommentDetailModel(marker: marker,
                                                                      cache: cache,
                                                                      service: service))
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    Text(model.marker.paragraphText)
                        .font(.system(size: 15))
                        .lineSpacing(4)
                        .foregroundStyle(theme.textColor)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(14)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(theme.accent.opacity(theme.isDark ? 0.16 : 0.08),
                                    in: RoundedRectangle(cornerRadius: 12, style: .continuous))

                    content
                }
                .padding(16)
            }
            .background(theme.background)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    VStack(spacing: 1) {
                        Text("段评")
                            .font(.system(size: 16, weight: .semibold))
                        Text(model.marker.chapterTitle)
                            .font(.system(size: 11))
                            .foregroundStyle(theme.secondaryColor)
                            .lineLimit(1)
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 13, weight: .semibold))
                    }
                    .accessibilityLabel("关闭")
                }
            }
            .tint(theme.accent)
        }
        .task { model.loadIfNeeded() }
        .onDisappear { model.cancel() }
    }

    @ViewBuilder
    private var content: some View {
        if model.isLoading && model.comments.isEmpty {
            ProgressView()
                .frame(maxWidth: .infinity)
                .padding(.vertical, 32)
        } else if let error = model.errorMessage, model.comments.isEmpty {
            VStack(spacing: 12) {
                Text(error)
                    .font(.system(size: 13))
                    .foregroundStyle(theme.secondaryColor)
                    .multilineTextAlignment(.center)
                Button("重试") { model.retry() }
                    .buttonStyle(.bordered)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 28)
        } else if model.comments.isEmpty {
            VStack(spacing: 10) {
                Image(systemName: "text.bubble")
                    .font(.system(size: 24, weight: .light))
                    .foregroundStyle(theme.secondaryColor)
                Text("暂无段评")
                    .font(.system(size: 13))
                    .foregroundStyle(theme.secondaryColor)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 32)
        } else {
            ParagraphCommentList(comments: model.comments, theme: theme)

            if let error = model.errorMessage {
                VStack(spacing: 8) {
                    Text(error)
                        .font(.system(size: 12))
                        .foregroundStyle(theme.secondaryColor)
                    Button("重试") { model.retry() }
                        .buttonStyle(.bordered)
                }
                .frame(maxWidth: .infinity)
            } else if model.canLoadMore {
                Button {
                    model.loadMore()
                } label: {
                    if model.isLoadingMore {
                        ProgressView()
                    } else {
                        Text("加载更多")
                    }
                }
                .buttonStyle(.bordered)
                .disabled(model.isLoadingMore)
                .frame(maxWidth: .infinity)
            }
        }
    }
}
