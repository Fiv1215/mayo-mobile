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
    /// CAD 选中色（和视口里的高亮一致）
    static let selection = Color(hex: 0xFF951F)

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

extension UIColor {
    convenience init(hex: UInt32, alpha: CGFloat = 1) {
        self.init(
            red: CGFloat((hex >> 16) & 0xFF) / 255,
            green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255,
            alpha: alpha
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

/// 苹果 26 那套「液态玻璃」的近似实现：
/// 一块真正透的材质 + 上缘一薄层提亮 + 0.6pt 镜面高光边 + 极轻的贴地投影。
/// 关键是「少」——以前那版整块发白、还有一条斜向的高光糊痕，看起来像塑料。
struct GlassBackground: ViewModifier {
    var radius: CGFloat = 26
    var strength: Double = 1.0

    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: radius, style: .continuous)
    }

    func body(content: Content) -> some View {
        content
            .background {
                shape
                    .fill(.ultraThinMaterial)
                    .overlay {
                        // 只在上缘铺一层很薄的提亮，模拟光落在玻璃上表面；下面保持透
                        shape
                            .fill(
                                LinearGradient(
                                    stops: [
                                        .init(color: .white.opacity(0.22 * strength), location: 0),
                                        .init(color: .white.opacity(0.06 * strength), location: 0.42),
                                        .init(color: .white.opacity(0.00), location: 0.72)
                                    ],
                                    startPoint: .top, endPoint: .bottom
                                )
                            )
                    }
            }
            .overlay {
                // 镜面高光边：左上最亮、右下微亮，中间收暗 —— 玻璃的“边”才有折射感
                shape
                    .strokeBorder(
                        LinearGradient(
                            stops: [
                                .init(color: .white.opacity(0.96), location: 0.00),
                                .init(color: .white.opacity(0.30), location: 0.28),
                                .init(color: .white.opacity(0.08), location: 0.62),
                                .init(color: .white.opacity(0.42), location: 1.00)
                            ],
                            startPoint: .topLeading, endPoint: .bottomTrailing
                        ),
                        lineWidth: 0.6
                    )
            }
            .compositingGroup()
            .shadow(color: .black.opacity(0.06), radius: 12, x: 0, y: 5)
            .shadow(color: .black.opacity(0.04), radius: 2, x: 0, y: 1)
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
