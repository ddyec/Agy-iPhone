import SwiftUI

/// Subtle atmospheric ambient glow behind hero headers so iOS 26 Liquid Glass
/// toolbars and floating pills refract gentle depth without compromising legibility.
struct AGYAmbientBackdrop: View {
    var height: CGFloat = 280
    var intensity: Double = 1.0
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let baseOpacity = (colorScheme == .dark ? 0.22 : 0.13) * intensity
        ZStack {
            RadialGradient(
                colors: [NativeTheme.heroGlowBlue.opacity(baseOpacity), .clear],
                center: .topLeading,
                startRadius: 10,
                endRadius: 300
            )
            RadialGradient(
                colors: [NativeTheme.heroGlowViolet.opacity(baseOpacity * 0.82), .clear],
                center: .topTrailing,
                startRadius: 10,
                endRadius: 270
            )
            RadialGradient(
                colors: [NativeTheme.heroGlowCyan.opacity(baseOpacity * 0.45), .clear],
                center: .center,
                startRadius: 20,
                endRadius: 240
            )
        }
        .frame(height: height)
        .allowsHitTesting(false)
        .ignoresSafeArea(edges: .top)
    }
}

/// Tactile press-down spring button style for interactive cards.
struct AGYCardPressStyle: ButtonStyle {
    var scale: CGFloat = 0.975

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? scale : 1.0)
            .opacity(configuration.isPressed ? 0.92 : 1.0)
            .animation(.spring(response: 0.22, dampingFraction: 0.78), value: configuration.isPressed)
    }
}

/// Elevated content surface tailored for crisp readability on iOS 26 grouped canvases.
struct AGYCardModifier: ViewModifier {
    var cornerRadius: CGFloat = 20
    var fill: Color = NativeTheme.surface
    var border: Color = NativeTheme.border
    var lineWidth: CGFloat = 0.5
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        content
            .background(fill, in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(border, lineWidth: lineWidth)
            )
            .shadow(
                color: colorScheme == .dark ? .clear : .black.opacity(0.035),
                radius: 10,
                y: 3
            )
    }
}

extension View {
    func agyCard(
        cornerRadius: CGFloat = 20,
        fill: Color = NativeTheme.surface,
        border: Color = NativeTheme.border,
        lineWidth: CGFloat = 0.5
    ) -> some View {
        modifier(AGYCardModifier(cornerRadius: cornerRadius, fill: fill, border: border, lineWidth: lineWidth))
    }
}

/// Clean section header with optional badge and trailing action.
struct AGYSectionHeader: View {
    let title: String
    var badge: String? = nil
    var actionTitle: String? = nil
    var action: (() -> Void)? = nil

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(title)
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.secondary)
                .textCase(nil)

            if let badge, !badge.isEmpty {
                Text(badge)
                    .font(.caption2.weight(.semibold).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(Color(uiColor: .tertiarySystemFill), in: Capsule())
            }

            Spacer(minLength: 4)

            if let actionTitle, let action {
                Button(action: action) {
                    HStack(spacing: 3) {
                        Text(actionTitle)
                        Image(systemName: "chevron.right")
                            .font(.caption2.weight(.semibold))
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(NativeTheme.accent)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 4)
    }
}

/// Live status indicator dot with optional soft halo when active.
struct AGYStatusDot: View {
    let color: Color
    var pulsing: Bool = false
    var size: CGFloat = 7

    var body: some View {
        ZStack {
            if pulsing {
                Circle()
                    .fill(color.opacity(0.28))
                    .frame(width: size * 2.1, height: size * 2.1)
            }
            Circle()
                .fill(color)
                .frame(width: size, height: size)
        }
        .frame(width: size * 2.1, height: size * 2.1)
    }
}

/// Compact semantic badge pill for status, model, and workspace indicators.
struct AGYBadgePill: View {
    let icon: String
    let text: String
    var tint: Color = NativeTheme.accent
    var prominent: Bool = false

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: icon)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(tint)
            Text(text)
                .font(.caption.weight(.medium))
                .foregroundStyle(prominent ? tint : .primary)
                .lineLimit(1)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5.5)
        .background(
            prominent ? tint.opacity(0.14) : Color(uiColor: .tertiarySystemFill),
            in: Capsule()
        )
        .overlay(
            Capsule()
                .strokeBorder(prominent ? tint.opacity(0.26) : .clear, lineWidth: 0.5)
        )
    }
}

/// File-extension-aware SF Symbol + semantic tint icon badge.
struct AGYFileIconBadge: View {
    let name: String
    let isDirectory: Bool
    var size: CGFloat = 34

    private var descriptor: (symbol: String, tint: Color) {
        if isDirectory { return ("folder.fill", NativeTheme.accent) }
        let ext = (name as NSString).pathExtension.lowercased()
        switch ext {
        case "swift": return ("swift", .orange)
        case "py": return ("chevron.left.forwardslash.chevron.right", .blue)
        case "js", "ts", "tsx", "jsx": return ("curlybraces", .yellow)
        case "json", "yaml", "yml", "toml", "plist", "xml": return ("curlybraces.square", .teal)
        case "md", "markdown", "txt", "rtf": return ("doc.plaintext", .indigo)
        case "html", "htm", "css": return ("safari", .cyan)
        case "svg", "png", "jpg", "jpeg", "gif", "webp", "heic": return ("photo", .purple)
        case "pdf": return ("doc.richtext", .red)
        case "zip", "tar", "gz", "7z", "ipa", "apk": return ("archivebox.fill", .brown)
        case "sh", "zsh", "bash": return ("terminal", .green)
        case "mp3", "wav", "m4a": return ("waveform", .pink)
        case "mp4", "mov": return ("film", .pink)
        case "csv", "xls", "xlsx": return ("tablecells", .green)
        case "ppt", "pptx": return ("rectangle.on.rectangle.angled", .orange)
        case "doc", "docx": return ("doc.text.fill", .blue)
        default: return ("doc.text", .secondary)
        }
    }

    var body: some View {
        let info = descriptor
        Image(systemName: info.symbol)
            .font(.system(size: size * 0.44, weight: .semibold))
            .foregroundStyle(info.tint)
            .frame(width: size, height: size)
            .background(info.tint.opacity(0.13), in: RoundedRectangle(cornerRadius: size * 0.28, style: .continuous))
    }
}

/// Smooth rounded quota progress meter with semantic threshold tints.
struct AGYQuotaMeter: View {
    let fraction: Double

    private var clamped: Double { max(0, min(1, fraction)) }

    var tint: Color {
        if clamped < 0.12 { return NativeTheme.danger }
        if clamped < 0.30 { return NativeTheme.warning }
        return NativeTheme.accent
    }

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color(uiColor: .tertiarySystemFill))
                Capsule()
                    .fill(
                        LinearGradient(
                            colors: [tint.opacity(0.85), tint],
                            startPoint: .leading,
                            endPoint: .trailing
                        )
                    )
                    .frame(width: max(clamped > 0 ? 8 : 0, geo.size.width * clamped))
            }
        }
        .frame(height: 8)
        .accessibilityValue("\(Int((clamped * 100).rounded()))%")
    }
}
