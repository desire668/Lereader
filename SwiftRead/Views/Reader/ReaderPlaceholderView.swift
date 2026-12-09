import SwiftUI

/// 正文占位页：加载中、章节排版失败、本章没有可显示正文。
///
/// 独立于正文 UITextView 存在，因此**必须自带工具栏显隐的点击入口**：
/// 之前占位页没有任何手势，读者停在错误页时既唤不出工具栏、也没有别的出口，
/// 只能杀掉 App。这里的全屏点击层与正文页的空白区语义一致（切换工具栏显隐），
/// 按钮位于其上层，各自消费自己的点击。
struct ReaderPlaceholderView: View {
    let theme: ReadingTheme
    /// 非加载状态下显示的图标。
    var icon: String = "text.book.closed"
    /// 加载态：用进度指示替代图标。
    var isLoading: Bool = false
    let message: String
    var primaryTitle: String?
    var onPrimary: (() -> Void)?
    var secondaryTitle: String?
    var onSecondary: (() -> Void)?
    /// 点中空白处（非按钮）时切换工具栏显隐。
    let onTap: () -> Void

    var body: some View {
        ZStack {
            ThemeBackgroundView(theme: theme)

            // 全屏点击层：占位页没有正文 UITextView，这里是唯一的工具栏入口。
            Color.clear
                .contentShape(Rectangle())
                .onTapGesture(perform: onTap)

            VStack(spacing: 14) {
                if isLoading {
                    ProgressView()
                        .tint(theme.secondaryColor)
                } else {
                    Image(systemName: icon)
                        .font(.system(size: 30, weight: .light))
                }
                Text(message)
                    .font(.system(size: 14))
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)
                if let primaryTitle, let onPrimary {
                    HStack(spacing: 10) {
                        Button(primaryTitle, action: onPrimary)
                            .font(.system(size: 13, weight: .medium))
                        if let secondaryTitle, let onSecondary {
                            Button(secondaryTitle, action: onSecondary)
                                .font(.system(size: 13, weight: .medium))
                        }
                    }
                    .padding(.top, 2)
                }
            }
            .foregroundStyle(theme.secondaryColor)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
