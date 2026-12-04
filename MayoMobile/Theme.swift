import SwiftUI
import UIKit

/// 统一的视觉标尺：全部取自 iOS / macOS 的系统色，避免出现“自定义色 + 系统控件”混搭的违和感。
enum Theme {
    // 颜色
    static let label = Color(hex: 0x1D1D1F)
    static let secondary = Color(hex: 0x6E6E73)
    static let tertiary = Color(hex: 0x8E8E93)
    static let separator = Color(hex: 0xE5E5EA)
    static let hairline = Color(hex: 0xEBEBF0)
    static let grouped = Color(hex: 0xF5F5F7)
    static let card = Color.white
    static let accent = Color(hex: 0x0071E3)
    static let checkBlue = Color(hex: 0x0A84FF)

    // 圆角：和 iOS 的 continuous corner 保持一致，视觉上比普通圆角更“顺”
    static let radiusCard: CGFloat = 16
    static let radiusControl: CGFloat = 12
    static let radiusPill: CGFloat = 999

    // 字体：直接用系统 SF Pro，中文自动落到苹方，不用额外字体文件
    static func title(_ size: CGFloat) -> Font { .system(size: size, weight: .semibold) }
    static func body(_ size: CGFloat) -> Font { .system(size: size, weight: .regular) }
    static func mono(_ size: CGFloat) -> Font { .system(size: size, weight: .regular, design: .monospaced) }
}

extension Color {
    init(hex: UInt32, alpha: Double = 1) {
        self.init(
            .sRGB,
            red: Double((hex >> 16) & 0xFF) / 255,
            green: Double((hex >> 8) & 0xFF) / 255,
            blue: Double(hex & 0xFF) / 255,
            opacity: alpha
        )
    }
}

/// iOS 上没有 Windows 的发丝线，用 0.5pt 的描边模拟 1px hairline。
struct Hairline: View {
    var color: Color = Theme.hairline
    var body: some View {
        Rectangle()
            .fill(color)
            .frame(height: 1 / UIScreen.main.scale)
    }
}

/// 白色卡片：连续圆角 + 极淡描边 + 很轻的投影，和桌面端那套卡片语言一致。
struct CardBackground: ViewModifier {
    var radius: CGFloat = Theme.radiusCard
    func body(content: Content) -> some View {
        content
            .background(
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .fill(Theme.card)
            )
            .overlay(
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .strokeBorder(Theme.hairline, lineWidth: 1 / UIScreen.main.scale)
            )
            .shadow(color: Color.black.opacity(0.04), radius: 10, x: 0, y: 2)
    }
}

extension View {
    func card(radius: CGFloat = Theme.radiusCard) -> some View {
        modifier(CardBackground(radius: radius))
    }
}

// MARK: - 液态玻璃（Liquid Glass）

/// 苹果 26 那套「液态玻璃」的近似实现：半透明材质 + 高光流动 + 内侧亮边 + 双层柔和投影。
/// 系统 `.glassEffect` 只在 iOS 26 SDK 提供，这里用材质 + 渐变叠出同款质感，iOS 17 也能跑。
struct GlassBackground: ViewModifier {
    var radius: CGFloat = 26
    var strength: Double = 1.0

    func body(content: Content) -> some View {
        content
            .background {
                ZStack {
                    RoundedRectangle(cornerRadius: radius, style: .continuous)
                        .fill(.ultraThinMaterial)
                    // 玻璃厚度：顶部亮、底部暗，模拟光在曲面上折射
                    RoundedRectangle(cornerRadius: radius, style: .continuous)
                        .fill(
                            LinearGradient(
                                stops: [
                                    .init(color: .white.opacity(0.55 * strength), location: 0),
                                    .init(color: .white.opacity(0.10 * strength), location: 0.42),
                                    .init(color: .white.opacity(0.00), location: 0.66),
                                    .init(color: .white.opacity(0.22 * strength), location: 1)
                                ],
                                startPoint: .topLeading, endPoint: .bottomTrailing
                            )
                        )
                    // 液体流动的斜向高光
                    RoundedRectangle(cornerRadius: radius, style: .continuous)
                        .fill(
                            LinearGradient(
                                colors: [.clear, .white.opacity(0.30 * strength), .clear],
                                startPoint: .init(x: 0.05, y: 0), endPoint: .init(x: 0.85, y: 1)
                            )
                        )
                        .blendMode(.plusLighter)
                        .opacity(0.7)
                }
            }
            .overlay {
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .strokeBorder(
                        LinearGradient(
                            colors: [.white.opacity(0.92), .white.opacity(0.30), .white.opacity(0.60)],
                            startPoint: .topLeading, endPoint: .bottomTrailing
                        ),
                        lineWidth: 0.8
                    )
            }
            .compositingGroup()
            .shadow(color: .black.opacity(0.12), radius: 22, x: 0, y: 10)
            .shadow(color: .black.opacity(0.05), radius: 4, x: 0, y: 1)
    }
}

extension View {
    /// 液态玻璃底：radius 传 999 得到胶囊
    func glass(radius: CGFloat = 26, strength: Double = 1.0) -> some View {
        modifier(GlassBackground(radius: radius, strength: strength))
    }
}

/// 按下立刻有反馈：微缩 + 变淡，抬起弹回。配合触感反馈解决「点了没反应」的错觉。
struct GlassPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.93 : 1)
            .opacity(configuration.isPressed ? 0.82 : 1)
            .animation(.spring(response: 0.24, dampingFraction: 0.72), value: configuration.isPressed)
    }
}

/// 轻触感反馈，点一下就有回应
enum Haptics {
    @MainActor static func tap() {
        let generator = UIImpactFeedbackGenerator(style: .soft)
        generator.prepare()
        generator.impactOccurred(intensity: 0.7)
    }
}
