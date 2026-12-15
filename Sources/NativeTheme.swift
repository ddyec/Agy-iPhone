import SwiftUI
import UIKit

/// System-harmonized semantic surfaces, brand accents, and motion tokens for iOS 26 Liquid Glass.
enum NativeTheme {
    static let canvas = Color(uiColor: .systemGroupedBackground)
    static let surface = Color(uiColor: .secondarySystemGroupedBackground)
    static let elevatedSurface = adaptive(light: 0xFFFFFF, dark: 0x222328)
    static let composer = adaptive(light: 0xFFFFFF, dark: 0x1C1D22)
    static let userBubble = adaptive(light: 0xE6F0FF, dark: 0x152A4A)
    static let userBubbleBorder = adaptive(light: 0xBFD7FF, dark: 0x284B7A)
    static let guidanceBubble = adaptive(light: 0xF0EBFF, dark: 0x241B40)
    static let guidanceBubbleBorder = adaptive(light: 0xD5C4FF, dark: 0x45357A)
    static let codeSurface = adaptive(light: 0xF4F6FA, dark: 0x15171C)
    static let codeHeader = adaptive(light: 0xEAEFF7, dark: 0x1D2028)
    static let border = Color(uiColor: .separator).opacity(0.28)
    static let subtleHighlight = adaptive(light: 0xFFFFFF, dark: 0x3A3D47).opacity(0.55)
    static let text = Color(uiColor: .label)
    static let secondaryText = Color(uiColor: .secondaryLabel)

    static let accent = adaptive(light: 0x0A66FF, dark: 0x4DA3FF)
    static let onAccent = adaptive(light: 0xFFFFFF, dark: 0x06162E)
    static let thinking = adaptive(light: 0x7C3AED, dark: 0xB392FF)
    static let success = adaptive(light: 0x16A34A, dark: 0x34D399)
    static let warning = adaptive(light: 0xD97706, dark: 0xFBBF24)
    static let danger = adaptive(light: 0xDC2626, dark: 0xF87171)

    static let inactiveControl = Color(uiColor: .tertiarySystemFill)
    static let inactiveSymbol = Color(uiColor: .tertiaryLabel)

    static let heroGlowBlue = adaptive(light: 0x3B82F6, dark: 0x2563EB)
    static let heroGlowViolet = adaptive(light: 0x8B5CF6, dark: 0x6D28D9)
    static let heroGlowCyan = adaptive(light: 0x06B6D4, dark: 0x0891B2)

    static let cardSpring: Animation = .spring(response: 0.34, dampingFraction: 0.84)
    static let quickSpring: Animation = .spring(response: 0.26, dampingFraction: 0.82)

    private static func adaptive(light: UInt32, dark: UInt32) -> Color {
        Color(uiColor: UIColor { traits in
            let value = traits.userInterfaceStyle == .dark ? dark : light
            return UIColor(
                red: CGFloat((value >> 16) & 255) / 255,
                green: CGFloat((value >> 8) & 255) / 255,
                blue: CGFloat(value & 255) / 255,
                alpha: 1
            )
        })
    }
}
