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
