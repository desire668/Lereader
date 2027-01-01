import SwiftUI
import UIKit

/// 长按选中文字后的操作菜单。
struct ReaderSelectionMenuBar: View {
    let theme: ReadingTheme
    let dictionaryEnabled: Bool
    let onAction: (ReaderSelectionMenuAction) -> Void

    /// 与顶部 / 底部工具栏共用同一套「跟随阅读主题」的玻璃外观。
    private var glass: ReaderGlassAppearance { theme.glassAppearance }

    var body: some View {
        HStack(spacing: 0) {
            item(icon: "doc.on.doc", title: "复制") { onAction(.copy) }
            if dictionaryEnabled {
                item(icon: "character.book.closed", title: "查字典") { onAction(.dictionary) }
            }
            item(icon: "character.bubble", title: "翻译") { onAction(.translate) }
            item(icon: "magnifyingglass", title: "搜索") { onAction(.search) }
            item(icon: "square.and.arrow.up", title: "分享") { onAction(.share) }
            item(icon: "wand.and.stars", title: "替换净化") { onAction(.purify) }
        }
        .frame(height: 64)
        .contentShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .readerGlass(in: RoundedRectangle(cornerRadius: 18, style: .continuous), appearance: glass)
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .animation(.easeInOut(duration: 0.24), value: glass)
    }

    private func item(icon: String, title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.system(size: 16, weight: .regular))
                    .frame(height: 18)
                Text(title)
                    .font(.system(size: 10.5))
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
            }
            .frame(minWidth: 44, maxWidth: .infinity)
            .frame(height: 64)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(glass.foreground.opacity(0.92))
        .accessibilityLabel(title)
    }
}

/// 长按菜单可执行的操作。
enum ReaderSelectionMenuAction {
    case copy
    case dictionary
    case translate
    case search
    case share
    case purify
}
