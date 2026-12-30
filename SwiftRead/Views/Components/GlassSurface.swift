import SwiftUI

/// 统一的玻璃底：系统支持 Liquid Glass 时用系统实现，低版本退回兼容材质。
///
/// iOS 26 走 `glassEffect`（折射、高光由系统负责）；
/// 更低版本用 `Material` + 高光描边模拟，注释与调用方都不把它称作系统 Liquid Glass。
struct GlassSurface: ViewModifier {
    var corner: CGFloat = 18
    var material: Material = .regularMaterial

    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content
                .glassEffect(.regular, in: .rect(cornerRadius: corner))
        } else {
            content
                .background(material, in: RoundedRectangle(cornerRadius: corner, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: corner, style: .continuous)
                        .strokeBorder(
                            LinearGradient(colors: [.white.opacity(0.28), .white.opacity(0.05)],
                                           startPoint: .topLeading,
                                           endPoint: .bottomTrailing),
                            lineWidth: 0.8)
                }
        }
    }
}

extension View {
    /// 玻璃卡片底。`corner` 与调用处圆角保持一致，避免系统玻璃与兼容材质看起来不一样。
    func glassSurface(corner: CGFloat = 18, material: Material = .regularMaterial) -> some View {
        modifier(GlassSurface(corner: corner, material: material))
    }
}

/// 操作按钮的兼容样式：iOS 26 使用系统 Liquid Glass 按钮，
/// 低版本用材质胶囊模拟，配色沿用页面强调色。
struct GlassActionButtonStyle: ButtonStyle {
    var prominent: Bool
    var tint: Color

    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 16, weight: .semibold))
            .padding(.vertical, 13)
            .foregroundStyle(prominent ? Color.white : tint)
            .frame(maxWidth: .infinity)
            .background {
                if prominent {
                    Capsule()
                        .fill(tint)
                        .overlay {
                            Capsule().fill(
                                LinearGradient(colors: [.white.opacity(0.18), .clear],
                                               startPoint: .top,
                                               endPoint: .bottom))
                        }
                } else {
                    Capsule()
                        .fill(.regularMaterial)
                        .overlay {
                            Capsule().strokeBorder(
                                LinearGradient(colors: [.white.opacity(0.45), .white.opacity(0.12)],
                                               startPoint: .topLeading,
                                               endPoint: .bottomTrailing),
                                lineWidth: 0.8)
                        }
                        .shadow(color: .black.opacity(0.05), radius: 3, y: 1)
                }
            }
            .opacity(isEnabled ? (configuration.isPressed ? 0.86 : 1) : 0.45)
            .scaleEffect(configuration.isPressed ? 0.98 : 1)
            .animation(.easeOut(duration: 0.14), value: configuration.isPressed)
    }
}

extension View {
    /// 详情页操作按钮：优先系统 Liquid Glass 按钮，低版本退回材质胶囊。
    @ViewBuilder
    func glassActionButtonStyle(prominent: Bool, tint: Color) -> some View {
        if #available(iOS 26.0, *) {
            if prominent {
                self.buttonStyle(.glassProminent).tint(tint)
            } else {
                self.buttonStyle(.glass).tint(tint)
            }
        } else {
            self.buttonStyle(GlassActionButtonStyle(prominent: prominent, tint: tint))
        }
    }
}
