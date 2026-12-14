import SwiftUI
import UIKit

private final class NativeSelectableTextCaches {
    static let shared = NativeSelectableTextCaches()
    let attributed: NSCache<NSString, NSAttributedString> = {
        let c = NSCache<NSString, NSAttributedString>()
        c.countLimit = 512
        return c
    }()
    let sizes: NSCache<NSString, NSValue> = {
        let c = NSCache<NSString, NSValue>()
        c.countLimit = 1024
        return c
    }()
}

/// Read-only UITextView bridge that provides native iOS word/range selection
/// handles instead of SwiftUI's whole-paragraph context-menu highlight.
struct NativeSelectableText: UIViewRepresentable {
    enum Style: Int, Equatable {
        case body, secondaryBody, callout, footnote, caption, monospacedCallout, monospacedCaption, headline, title3, title2

        var baseFont: UIFont {
            switch self {
            case .body, .secondaryBody:
                return UIFont.preferredFont(forTextStyle: .body)
            case .callout:
                return UIFont.preferredFont(forTextStyle: .callout)
            case .footnote:
                return UIFont.preferredFont(forTextStyle: .footnote)
            case .caption:
                return UIFont.preferredFont(forTextStyle: .caption1)
            case .monospacedCallout:
                let size = UIFont.preferredFont(forTextStyle: .callout).pointSize
                let base = UIFont.monospacedSystemFont(ofSize: size, weight: .regular)
                return UIFontMetrics(forTextStyle: .callout).scaledFont(for: base)
            case .monospacedCaption:
                let size = UIFont.preferredFont(forTextStyle: .caption1).pointSize
                let base = UIFont.monospacedSystemFont(ofSize: size, weight: .regular)
                return UIFontMetrics(forTextStyle: .caption1).scaledFont(for: base)
            case .headline:
                return UIFont.preferredFont(forTextStyle: .headline)
            case .title3:
                let desc = UIFontDescriptor.preferredFontDescriptor(withTextStyle: .title3).withSymbolicTraits(.traitBold)
                return desc.map { UIFont(descriptor: $0, size: 0) } ?? UIFont.preferredFont(forTextStyle: .title3)
            case .title2:
                let desc = UIFontDescriptor.preferredFontDescriptor(withTextStyle: .title2).withSymbolicTraits(.traitBold)
                return desc.map { UIFont(descriptor: $0, size: 0) } ?? UIFont.preferredFont(forTextStyle: .title2)
            }
        }
    }

    let text: String
    var style: Style = .body
    var markdown: Bool = true
    var wraps: Bool = true
    var textColor: UIColor? = nil
    var richProse: Bool = false

    @Environment(\.openURL) private var openURL
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.sizeCategory) private var sizeCategory

    func makeCoordinator() -> Coordinator { Coordinator(openURL: openURL) }

    func makeUIView(context: Context) -> UITextView {
        let view = UITextView()
        view.isEditable = false
        view.isSelectable = true
        view.isScrollEnabled = false
        view.backgroundColor = .clear
        view.textContainerInset = .zero
        view.textContainer.lineFragmentPadding = 0
        view.adjustsFontForContentSizeCategory = true
        view.tintColor = UIColor(NativeTheme.accent)
        view.linkTextAttributes = [
            .foregroundColor: UIColor(NativeTheme.accent),
            .underlineStyle: NSUnderlineStyle.single.rawValue
        ]
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        view.setContentHuggingPriority(.required, for: .vertical)
        view.delegate = context.coordinator
        return view
    }

    private func makeCacheKey() -> String {
        let schemeCode = colorScheme == .dark ? "d" : "l"
        let colorTag = textColor == nil ? "0" : "1"
        return "\(style.rawValue)|\(markdown ? 1 : 0)|\(richProse ? 1 : 0)|\(wraps ? 1 : 0)|\(schemeCode)|\(String(describing: sizeCategory))|\(colorTag)|\(text)"
    }

    func updateUIView(_ view: UITextView, context: Context) {
        context.coordinator.openURL = openURL
        let key = RenderKey(text: text, style: style, markdown: markdown, richProse: richProse, wraps: wraps, scheme: colorScheme, sizeCategory: sizeCategory, hasCustomColor: textColor != nil)
        guard context.coordinator.lastKey != key else { return }
        context.coordinator.lastKey = key
        let cacheKey = makeCacheKey()
        context.coordinator.lastCacheKey = cacheKey
        context.coordinator.lastMeasuredWidth = -1
        view.textContainer.widthTracksTextView = wraps
        if !wraps {
            view.textContainer.size = CGSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        }
        view.attributedText = cachedAttributedText(cacheKey: cacheKey)
        view.invalidateIntrinsicContentSize()
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UITextView, context: Context) -> CGSize? {
        if !wraps {
            if let cacheKey = context.coordinator.lastCacheKey {
                let sk = (cacheKey + "|nowrap") as NSString
                if let hit = NativeSelectableTextCaches.shared.sizes.object(forKey: sk) {
                    return hit.cgSizeValue
                }
                let measured = uiView.sizeThatFits(CGSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude))
                let size = CGSize(width: ceil(measured.width), height: ceil(measured.height))
                NativeSelectableTextCaches.shared.sizes.setObject(NSValue(cgSize: size), forKey: sk)
                return size
            }
            let measured = uiView.sizeThatFits(CGSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude))
            return CGSize(width: ceil(measured.width), height: ceil(measured.height))
        }
        let fallbackWidth = UIScreen.main.bounds.width - 64
        let proposedWidth = proposal.width ?? fallbackWidth
        guard proposedWidth.isFinite, proposedWidth > 0 else { return nil }
        let quantizedWidth = Int(proposedWidth.rounded())
        if context.coordinator.lastMeasuredWidth == quantizedWidth, let cached = context.coordinator.lastMeasuredSize {
            return CGSize(width: proposedWidth, height: cached.height)
        }
        if let cacheKey = context.coordinator.lastCacheKey {
            let sk = "\(cacheKey)|w\(quantizedWidth)" as NSString
            if let hit = NativeSelectableTextCaches.shared.sizes.object(forKey: sk) {
                let s = hit.cgSizeValue
                context.coordinator.lastMeasuredWidth = quantizedWidth
                context.coordinator.lastMeasuredSize = s
                return CGSize(width: proposedWidth, height: s.height)
            }
            let measured = uiView.sizeThatFits(CGSize(width: proposedWidth, height: CGFloat.greatestFiniteMagnitude))
            let size = CGSize(width: proposedWidth, height: ceil(measured.height))
            NativeSelectableTextCaches.shared.sizes.setObject(NSValue(cgSize: size), forKey: sk)
            context.coordinator.lastMeasuredWidth = quantizedWidth
            context.coordinator.lastMeasuredSize = size
            return size
        }
        let measured = uiView.sizeThatFits(CGSize(width: proposedWidth, height: CGFloat.greatestFiniteMagnitude))
        return CGSize(width: proposedWidth, height: ceil(measured.height))
    }

    private func cachedAttributedText(cacheKey: String) -> NSAttributedString {
        // Avoid caching custom dynamic UIColor instances with the same tag.
        let canCache = (textColor == nil) && text.utf8.count <= 65_536
        if canCache, let hit = NativeSelectableTextCaches.shared.attributed.object(forKey: cacheKey as NSString) {
            return hit
        }
        let built = richProse ? buildRichProseAttributedText() : buildAttributedText(for: text, style: style, customColor: textColor, paragraphSpacing: 0, paragraphSpacingBefore: 0, headIndent: 0, firstLineHeadIndent: 0)
        if canCache {
            NativeSelectableTextCaches.shared.attributed.setObject(built, forKey: cacheKey as NSString)
        }
        return built
    }

    private static func hasInlineMarkdownSyntax(_ s: String) -> Bool {
        for b in s.utf8 {
            if b == 42 || b == 95 || b == 96 || b == 91 || b == 126 { // * _ ` [ ~
                return true
            }
        }
        return false
    }

    /// Fast zero-regex check for ordered list prefixes like "1. " or "12. ".
    private static func splitOrderedListPrefix(_ trimmed: String) -> (marker: String, content: String)? {
        let utf8 = trimmed.utf8
        var idx = utf8.startIndex
        var digits = 0
        while idx < utf8.endIndex {
            let b = utf8[idx]
            if b >= 48 && b <= 57 { // '0'...'9'
                digits += 1
                idx = utf8.index(after: idx)
            } else {
                break
            }
        }
        guard digits > 0, idx < utf8.endIndex, utf8[idx] == 46 else { return nil } // '.'
        let afterDot = utf8.index(after: idx)
        guard afterDot < utf8.endIndex, utf8[afterDot] == 32 || utf8[afterDot] == 9 else { return nil }
        var contentStart = utf8.index(after: afterDot)
        while contentStart < utf8.endIndex, utf8[contentStart] == 32 || utf8[contentStart] == 9 {
            contentStart = utf8.index(after: contentStart)
        }
        let marker = String(trimmed[..<afterDot])
        let content = String(trimmed[contentStart...])
        return (marker, content)
    }

    private func buildRichProseAttributedText() -> NSAttributedString {
        let combined = NSMutableAttributedString()
        let bodyStyle: Style = (style == .secondaryBody) ? .secondaryBody : .body
        let baseColor: UIColor = textColor ?? (bodyStyle == .secondaryBody ? .secondaryLabel : .label)

        var bodyLines: [String] = []
        var quoteLines: [String] = []
        var hasContent = false

        func appendBreak() {
            if hasContent {
                combined.append(NSAttributedString(string: "\n"))
            }
            hasContent = true
        }

        func flushBody() {
            let joined = bodyLines.joined(separator: "\n").trimmingCharacters(in: .newlines)
            bodyLines.removeAll(keepingCapacity: true)
            guard !joined.isEmpty else { return }
            appendBreak()
            combined.append(buildAttributedText(for: joined, style: bodyStyle, customColor: baseColor, paragraphSpacing: 7, paragraphSpacingBefore: 0, headIndent: 0, firstLineHeadIndent: 0))
        }

        func flushQuote() {
            let joined = quoteLines.joined(separator: "\n").trimmingCharacters(in: .newlines)
            quoteLines.removeAll(keepingCapacity: true)
            guard !joined.isEmpty else { return }
            appendBreak()
            let prefixAttr = NSAttributedString(string: "│ ", attributes: [
                .font: Style.secondaryBody.baseFont,
                .foregroundColor: UIColor(NativeTheme.accent).withAlphaComponent(0.75)
            ])
            let quoteBody = buildAttributedText(for: joined, style: .secondaryBody, customColor: .secondaryLabel, paragraphSpacing: 6, paragraphSpacingBefore: 2, headIndent: 16, firstLineHeadIndent: 6)
            let mutable = NSMutableAttributedString()
            mutable.append(prefixAttr)
            mutable.append(quoteBody)
            if quoteBody.length > 0, let pStyle = quoteBody.attribute(.paragraphStyle, at: 0, effectiveRange: nil) {
                mutable.addAttribute(.paragraphStyle, value: pStyle, range: NSRange(location: 0, length: prefixAttr.length))
            }
            combined.append(mutable)
        }

        for line in text.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed == "---" || trimmed == "***" || trimmed == "___" {
                flushBody(); flushQuote()
                appendBreak()
                let p = NSMutableParagraphStyle()
                p.paragraphSpacing = 6
                p.paragraphSpacingBefore = 4
                combined.append(NSAttributedString(string: "──────────", attributes: [
                    .font: Style.caption.baseFont,
                    .foregroundColor: UIColor.separator,
                    .paragraphStyle: p
                ]))
            } else if line.hasPrefix("### ") {
                flushBody(); flushQuote()
                appendBreak()
                combined.append(buildAttributedText(for: String(line.dropFirst(4)), style: .headline, customColor: baseColor, paragraphSpacing: 4, paragraphSpacingBefore: hasContent ? 6 : 0, headIndent: 0, firstLineHeadIndent: 0))
            } else if line.hasPrefix("## ") {
                flushBody(); flushQuote()
                appendBreak()
                combined.append(buildAttributedText(for: String(line.dropFirst(3)), style: .title3, customColor: baseColor, paragraphSpacing: 5, paragraphSpacingBefore: hasContent ? 8 : 0, headIndent: 0, firstLineHeadIndent: 0))
            } else if line.hasPrefix("# ") {
                flushBody(); flushQuote()
                appendBreak()
                combined.append(buildAttributedText(for: String(line.dropFirst(2)), style: .title2, customColor: baseColor, paragraphSpacing: 5, paragraphSpacingBefore: hasContent ? 8 : 0, headIndent: 0, firstLineHeadIndent: 0))
            } else if line.hasPrefix("> ") || trimmed == ">" {
                flushBody()
                quoteLines.append(line.hasPrefix("> ") ? String(line.dropFirst(2)) : "")
            } else if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") || trimmed.hasPrefix("• ") {
                flushBody(); flushQuote()
                appendBreak()
                let content = String(trimmed.dropFirst(2))
                appendListItem(marker: "•", content: content, into: combined, style: bodyStyle, color: baseColor)
            } else if let ordered = Self.splitOrderedListPrefix(trimmed) {
                flushBody(); flushQuote()
                appendBreak()
                appendListItem(marker: ordered.marker, content: ordered.content, into: combined, style: bodyStyle, color: baseColor)
            } else {
                flushQuote()
                if trimmed.isEmpty {
                    flushBody()
                } else {
                    bodyLines.append(line)
                }
            }
        }
        flushBody(); flushQuote()
        return combined
    }

    private func appendListItem(marker: String, content: String, into combined: NSMutableAttributedString, style: Style, color: UIColor) {
        let indent: CGFloat = marker.count > 2 ? 26 : 18
        let p = NSMutableParagraphStyle()
        p.lineSpacing = 3
        p.paragraphSpacing = 5
        p.firstLineHeadIndent = 2
        p.headIndent = indent
        p.tabStops = [NSTextTab(textAlignment: .left, location: indent)]

        let markerFont = UIFont.preferredFont(forTextStyle: .subheadline)
        let markerBold = markerFont.fontDescriptor.withSymbolicTraits(.traitBold).map { UIFont(descriptor: $0, size: markerFont.pointSize) } ?? markerFont
        let prefix = NSAttributedString(string: marker + "\t", attributes: [
            .font: markerBold,
            .foregroundColor: UIColor.secondaryLabel,
            .paragraphStyle: p
        ])
        let body = buildAttributedText(for: content, style: style, customColor: color, paragraphSpacing: 5, paragraphSpacingBefore: 0, headIndent: indent, firstLineHeadIndent: 2, customParagraphStyle: p)
        combined.append(prefix)
        combined.append(body)
    }

    private func buildAttributedText(
        for source: String,
        style: Style,
        customColor: UIColor?,
        paragraphSpacing: CGFloat,
        paragraphSpacingBefore: CGFloat,
        headIndent: CGFloat,
        firstLineHeadIndent: CGFloat,
        customParagraphStyle: NSMutableParagraphStyle? = nil
    ) -> NSAttributedString {
        let baseFont = style.baseFont
        let resolvedColor = customColor ?? (style == .secondaryBody ? .secondaryLabel : .label)
        let paragraph: NSMutableParagraphStyle
        if let customParagraphStyle {
            paragraph = customParagraphStyle
        } else {
            paragraph = NSMutableParagraphStyle()
            switch style {
            case .monospacedCallout, .monospacedCaption, .title2, .title3, .headline:
                paragraph.lineSpacing = 2
            default:
                paragraph.lineSpacing = 3
            }
            paragraph.paragraphSpacing = paragraphSpacing
            paragraph.paragraphSpacingBefore = paragraphSpacingBefore
            paragraph.headIndent = headIndent
            paragraph.firstLineHeadIndent = firstLineHeadIndent
        }

        let baseAttributes: [NSAttributedString.Key: Any] = [
            .font: baseFont,
            .foregroundColor: resolvedColor,
            .paragraphStyle: paragraph
        ]

        guard markdown, !source.isEmpty, Self.hasInlineMarkdownSyntax(source),
              let parsed = try? AttributedString(markdown: NativeDownloadLinks.normalizedMarkdown(source), options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)) else {
            return NSAttributedString(string: source, attributes: baseAttributes)
        }

        let result = NSMutableAttributedString(string: String(parsed.characters), attributes: baseAttributes)
        for run in parsed.runs {
            let nsRange = NSRange(run.range, in: parsed)
            guard nsRange.location != NSNotFound, nsRange.length > 0 else { continue }
            var font = baseFont
            if let intent = run.inlinePresentationIntent {
                if intent.contains(.code) {
                    let monoBase = UIFont.monospacedSystemFont(ofSize: max(12, baseFont.pointSize * 0.92), weight: intent.contains(.stronglyEmphasized) ? .semibold : .regular)
                    font = monoBase
                    result.addAttribute(.backgroundColor, value: UIColor.tertiarySystemFill, range: nsRange)
                } else {
                    var traits = font.fontDescriptor.symbolicTraits
                    if intent.contains(.stronglyEmphasized) { traits.insert(.traitBold) }
                    if intent.contains(.emphasized) { traits.insert(.traitItalic) }
                    if let desc = font.fontDescriptor.withSymbolicTraits(traits) {
                        font = UIFont(descriptor: desc, size: font.pointSize)
                    }
                }
                if intent.contains(.strikethrough) {
                    result.addAttribute(.strikethroughStyle, value: NSUnderlineStyle.single.rawValue, range: nsRange)
                }
            }
            result.addAttribute(.font, value: font, range: nsRange)
            if let link = run.link {
                result.addAttribute(.link, value: link, range: nsRange)
            }
        }
        return result
    }

    fileprivate struct RenderKey: Equatable {
        let text: String
        let style: Style
        let markdown: Bool
        let richProse: Bool
        let wraps: Bool
        let scheme: ColorScheme
        let sizeCategory: ContentSizeCategory
        let hasCustomColor: Bool
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        var openURL: OpenURLAction
        fileprivate var lastKey: RenderKey?
        var lastCacheKey: String?
        var lastMeasuredWidth: Int = -1
        var lastMeasuredSize: CGSize?

        init(openURL: OpenURLAction) { self.openURL = openURL }

        func textView(_ textView: UITextView, primaryActionFor textItem: UITextItem, defaultAction: UIAction) -> UIAction? {
            if case .link(let url) = textItem.content {
                return UIAction { [openURL] _ in openURL(url) }
            }
            return defaultAction
        }
    }
}
