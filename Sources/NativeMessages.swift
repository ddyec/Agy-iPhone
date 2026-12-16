import SwiftUI
import UIKit

struct NativeMessageRow: View, Equatable {
    let message: ChatMessage
    var streaming = false
    @State private var copied = false

    static func == (lhs: NativeMessageRow, rhs: NativeMessageRow) -> Bool {
        lhs.streaming == rhs.streaming
            && lhs.message.id == rhs.message.id
            && lhs.message.value["toolState"].string == rhs.message.value["toolState"].string
            && lhs.message.value["isError"].bool == rhs.message.value["isError"].bool
            && lhs.message.value["toolOutput"].string.utf8.count == rhs.message.value["toolOutput"].string.utf8.count
            && lhs.message.text.utf8.count == rhs.message.text.utf8.count
            && lhs.message.text.suffix(24) == rhs.message.text.suffix(24)
    }

    private var isUser: Bool { message.role == "user" }
    private var isGuidance: Bool { message.value["presentationKind"].string == "guidance" }
    private var isBTWGuidance: Bool { isGuidance && message.text.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("[BTW ·") }
    private var isTool: Bool { message.role == "toolResult" }

    var body: some View {
        Group {
            if isUser {
                userBubble
            } else if isTool {
                toolCard
            } else {
                assistantCard
            }
        }
        .accessibilityElement(children: .contain)
    }

    private var userBubble: some View {
        HStack {
            Spacer(minLength: 44)
            VStack(alignment: .leading, spacing: 8) {
                if isGuidance {
                    HStack(spacing: 5) {
                        Image(systemName: isBTWGuidance ? "bubble.left.and.exclamationmark.bubble.right.fill" : "arrow.turn.up.right")
                            .font(.caption2.weight(.bold))
                        Text(isBTWGuidance ? "BTW 顺便询问" : "运行中补充引导")
                            .font(.caption2.weight(.semibold))
                    }
                    .foregroundStyle(isBTWGuidance ? NativeTheme.accent : NativeTheme.thinking)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background((isBTWGuidance ? NativeTheme.accent : NativeTheme.thinking).opacity(0.14), in: Capsule())
                }
                NativeMessageMedia(message: message)
                ForEach(Array(message.content.enumerated()), id: \.offset) { _, block in content(block) }
            }
            .padding(.horizontal, 15)
            .padding(.vertical, 11)
            .background(
                isGuidance ? NativeTheme.guidanceBubble : NativeTheme.userBubble,
                in: RoundedRectangle(cornerRadius: 22, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .strokeBorder(isGuidance ? NativeTheme.guidanceBubbleBorder : NativeTheme.userBubbleBorder, lineWidth: 0.6)
            )
        }
    }

    private var toolCard: some View {
        let failed = message.value["isError"].bool
        let running = ["ACTIVE", "RUNNING"].contains(message.value["toolState"].string)
        let brief = NativeConversationPresentation.toolBrief(message)
        return VStack(alignment: .leading, spacing: 8) {
            DisclosureGroup {
                VStack(alignment: .leading, spacing: 8) {
                    NativeMessageMedia(message: message)
                    if message.value["details"] != .null {
                        let paramsPretty = message.value["details"].pretty
                        if !paramsPretty.isEmpty && paramsPretty != "{}" {
                            NativeCodeBlock(language: "json", code: paramsPretty, collapsed: false)
                        }
                    }
                    ForEach(Array(message.content.enumerated()), id: \.offset) { _, block in content(block) }
                }
                .padding(.top, 8)
            } label: {
                HStack(spacing: 10) {
                    if running {
                        ProgressView().controlSize(.mini)
                            .frame(width: 26, height: 26)
                            .background(NativeTheme.accent.opacity(0.12), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    } else {
                        Image(systemName: failed ? "exclamationmark.triangle.fill" : brief.icon)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(failed ? NativeTheme.warning : NativeTheme.accent)
                            .frame(width: 26, height: 26)
                            .background((failed ? NativeTheme.warning : NativeTheme.accent).opacity(0.12), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(brief.action)
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(failed ? NativeTheme.warning : .primary)
                            if failed {
                                Text("失败")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(NativeTheme.warning)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 1.5)
                                    .background(NativeTheme.warning.opacity(0.14), in: Capsule())
                            }
                        }
                        if !brief.detail.isEmpty {
                            Text(brief.detail)
                                .font(.system(.caption, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }
                    Spacer(minLength: 4)
                }
            }
            .font(.callout)
        }
        .padding(.horizontal, 13)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .agyCard(cornerRadius: 16, border: failed ? NativeTheme.warning.opacity(0.45) : NativeTheme.border)
    }

    private var assistantCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                NativeAGYLogo(size: 20)
                Text("AGY")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                if streaming {
                    HStack(spacing: 5) {
                        ProgressView().controlSize(.mini)
                        Text("生成中")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(NativeTheme.accent)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(NativeTheme.accent.opacity(0.12), in: Capsule())
                }
                Spacer()
                if !message.text.isEmpty {
                    HStack(spacing: 4) {
                        Button {
                            UIPasteboard.general.string = message.text
                            withAnimation(NativeTheme.quickSpring) { copied = true }
                            Task {
                                try? await Task.sleep(for: .seconds(1.6))
                                withAnimation(NativeTheme.quickSpring) { copied = false }
                            }
                        } label: {
                            Image(systemName: copied ? "checkmark" : "doc.on.doc")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(copied ? NativeTheme.success : .secondary)
                                .contentTransition(.symbolEffect(.replace))
                                .frame(width: 30, height: 30)
                                .background(Color(uiColor: .tertiarySystemFill).opacity(0.7), in: Circle())
                        }
                        .buttonStyle(.plain)
                        .sensoryFeedback(.success, trigger: copied)
                        .accessibilityLabel("复制全文")

                        ShareLink(item: message.text) {
                            Image(systemName: "square.and.arrow.up")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.secondary)
                                .frame(width: 30, height: 30)
                                .background(Color(uiColor: .tertiarySystemFill).opacity(0.7), in: Circle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("分享消息")
                    }
                }
            }
            NativeMessageMedia(message: message)
            ForEach(Array(message.content.enumerated()), id: \.offset) { _, block in content(block) }
            if !message.value["errorMessage"].string.isEmpty {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.circle.fill")
                        .font(.footnote)
                        .foregroundStyle(NativeTheme.danger)
                        .padding(.top, 2)
                    NativeSelectableText(text: message.value["errorMessage"].string, style: .footnote, markdown: false, textColor: .systemRed)
                }
                .padding(10)
                .background(NativeTheme.danger.opacity(0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .agyCard(cornerRadius: 22)
    }

    @ViewBuilder private func content(_ block: WireValue) -> some View {
        switch block["type"].string {
        case "text":
            NativeMarkdown(text: block["text"].string, streaming: streaming).equatable()
        case "thinking":
            DisclosureGroup("思考过程") {
                NativeMarkdown(text: block["thinking"].string, secondary: true, streaming: streaming).equatable()
                    .padding(.top, 4)
            }
            .font(.callout)
        case "toolCall":
            let brief = NativeConversationPresentation.toolBrief(
                name: block["name"].string.isEmpty ? block["toolName"].string : block["name"].string,
                parameters: block["arguments"]
            )
            DisclosureGroup {
                NativeCodeBlock(
                    language: "命令参数",
                    code: block["rawInput"].string.isEmpty ? block["arguments"].pretty : block["rawInput"].string,
                    collapsed: false
                )
                .padding(.top, 4)
            } label: {
                Label(brief.combined, systemImage: brief.icon)
                    .font(.footnote.weight(.medium))
                    .lineLimit(1)
            }
            .font(.callout)
        case "image":
            EmptyView()
        default:
            EmptyView()
        }
    }
}

struct NativeMarkdown: View, Equatable {
    let text: String
    var secondary: Bool = false
    var streaming: Bool = false
    @AppStorage("nativeOutputMode") private var outputMode = NativeOutputMode.steps.rawValue

    static func == (lhs: NativeMarkdown, rhs: NativeMarkdown) -> Bool {
        lhs.secondary == rhs.secondary && lhs.streaming == rhs.streaming && lhs.text == rhs.text
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(Array(MarkdownBlock.parseCached(text).enumerated()), id: \.offset) { _, block in
                switch block {
                case .text(let value):
                    let inlineSVGs = streaming ? [] : NativeMediaReferences.svgs(value)
                    if !inlineSVGs.isEmpty {
                        let stripped = inlineSVGs.reduce(value) { $0.replacingOccurrences(of: $1, with: "") }
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                        if !stripped.isEmpty {
                            NativeSelectableText(text: stripped, style: secondary ? .secondaryBody : .body, markdown: true, richProse: true)
                        }
                        ForEach(Array(inlineSVGs.enumerated()), id: \.offset) { _, svg in
                            NativeMediaPreview(svgMarkup: svg)
                            NativeCodeBlock(language: "SVG 源码", code: svg, collapsed: true)
                        }
                    } else if !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        NativeSelectableText(text: value, style: secondary ? .secondaryBody : .body, markdown: true, richProse: true)
                    }
                case .code(let language, let code):
                    if !streaming, let svg = NativeMediaReferences.svg(code) {
                        NativeMediaPreview(svgMarkup: svg)
                        NativeCodeBlock(language: language.isEmpty ? "SVG 源码" : language, code: code, collapsed: true)
                            .id("svg-code-" + language)
                    } else if !streaming, let html = NativeMediaReferences.htmlDocument(language: language, code: code) {
                        NativeHTMLPreviewCard(html: html)
                        NativeCodeBlock(language: language.isEmpty ? "HTML 源码" : language, code: code, collapsed: true)
                            .id("html-code-" + language)
                    } else {
                        NativeCodeBlock(language: language, code: code, collapsed: outputMode != NativeOutputMode.original.rawValue)
                            .id(outputMode + language)
                    }
                case .table(let rows):
                    NativeMarkdownTable(rows: rows)
                }
            }
            if !streaming {
                NativeFileLinks(text: text)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct NativeMarkdownTable: View {
    let rows: [[String]]

    private var columnCount: Int {
        rows.map(\.count).max() ?? 0
    }

    private var columnWidths: [CGFloat] {
        guard columnCount > 0 else { return [] }
        return (0..<columnCount).map { column in
            let maxScore = rows.map { row -> CGFloat in
                guard column < row.count else { return 0 }
                return estimatedWidth(row[column])
            }.max() ?? 0
            return min(260, max(92, ceil(maxScore) + 24))
        }
    }

    var body: some View {
        let widths = columnWidths
        if !rows.isEmpty && !widths.isEmpty {
            ScrollView(.horizontal, showsIndicators: true) {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(rows.enumerated()), id: \.offset) { rowIndex, cells in
                        HStack(alignment: .top, spacing: 0) {
                            ForEach(0..<widths.count, id: \.self) { colIndex in
                                let cell = colIndex < cells.count ? cells[colIndex] : ""
                                tableCellText(cell, isHeader: rowIndex == 0)
                                    .frame(width: widths[colIndex], alignment: .leading)
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 9.5)

                                if colIndex + 1 < widths.count {
                                    Rectangle()
                                        .fill(Color(uiColor: .separator).opacity(0.24))
                                        .frame(width: 0.5)
                                }
                            }
                        }
                        .fixedSize(horizontal: false, vertical: true)
                        .background(rowBackground(for: rowIndex))

                        if rowIndex + 1 < rows.count {
                            Rectangle()
                                .fill(Color(uiColor: .separator).opacity(0.28))
                                .frame(height: 0.5)
                        }
                    }
                }
            }
            .background(NativeTheme.codeSurface)
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(NativeTheme.border, lineWidth: 0.6)
            )
            .reservesHorizontalSwipe()
        }
    }

    private func rowBackground(for rowIndex: Int) -> Color {
        if rowIndex == 0 { return NativeTheme.accent.opacity(0.11) }
        return rowIndex.isMultiple(of: 2) ? Color(uiColor: .tertiarySystemFill).opacity(0.45) : Color.clear
    }

    private func tableCellText(_ raw: String, isHeader: Bool) -> some View {
        let normalized = NativeDownloadLinks.normalizedMarkdown(raw)
        let content: Text
        if let parsed = try? AttributedString(
            markdown: normalized,
            options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        ) {
            content = Text(parsed)
        } else {
            content = Text(raw)
        }
        return content
            .font(isHeader ? .footnote.weight(.semibold) : .footnote)
            .foregroundStyle(isHeader ? Color.primary : Color.primary.opacity(0.92))
            .tint(NativeTheme.accent)
            .multilineTextAlignment(.leading)
            .lineSpacing(2)
            .textSelection(.enabled)
    }

    private func estimatedWidth(_ raw: String) -> CGFloat {
        let stripped = raw
            .replacingOccurrences(of: "**", with: "")
            .replacingOccurrences(of: "__", with: "")
            .replacingOccurrences(of: "`", with: "")
        var width: CGFloat = 0
        for scalar in stripped.unicodeScalars {
            if scalar.value >= 0x2E80 {
                width += 15.5
            } else {
                width += 8.2
            }
        }
        return width
    }
}

struct NativeCodeBlock: View {
    let language: String
    let code: String
    let collapsed: Bool
    @State private var expanded = false
    @State private var wrap = true
    @State private var copied = false

    init(language: String, code: String, collapsed: Bool) {
        self.language = language
        self.code = code
        self.collapsed = collapsed
        _expanded = State(initialValue: !collapsed)
    }

    private var lineCount: Int {
        guard !code.isEmpty else { return 0 }
        return code.reduce(1) { $0 + ($1 == "\n" ? 1 : 0) }
    }

    private var displayLanguage: String {
        let clean = language.trimmingCharacters(in: .whitespacesAndNewlines)
        return clean.isEmpty ? "代码" : clean
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Button {
                    withAnimation(NativeTheme.cardSpring) {
                        expanded.toggle()
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: expanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(.secondary)
                        Text(displayLanguage)
                            .font(.system(.caption, design: .monospaced).weight(.semibold))
                            .foregroundStyle(.primary)
                        Text("\(lineCount) 行")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color(uiColor: .tertiarySystemFill), in: Capsule())
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Spacer()

                if expanded {
                    Button { wrap.toggle() } label: {
                        Image(systemName: wrap ? "text.word.spacing" : "arrow.left.and.right")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .frame(width: 28, height: 26)
                            .background(Color(uiColor: .tertiarySystemFill).opacity(0.6), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(wrap ? "自动换行已开启，切换为横向滚动" : "开启自动换行")
                }

                Button {
                    UIPasteboard.general.string = code
                    withAnimation(NativeTheme.quickSpring) { copied = true }
                    Task {
                        try? await Task.sleep(for: .seconds(1.6))
                        withAnimation(NativeTheme.quickSpring) { copied = false }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: copied ? "checkmark" : "doc.on.doc")
                            .contentTransition(.symbolEffect(.replace))
                        Text(copied ? "已复制" : "复制")
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(copied ? NativeTheme.success : NativeTheme.accent)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background((copied ? NativeTheme.success : NativeTheme.accent).opacity(0.12), in: Capsule())
                }
                .buttonStyle(.plain)
                .sensoryFeedback(.success, trigger: copied)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8.5)
            .background(NativeTheme.codeHeader)

            if expanded {
                Divider().opacity(0.45)
                Group {
                    if wrap {
                        NativeSelectableText(text: code, style: .monospacedCallout, markdown: false, wraps: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    } else {
                        ScrollView(.horizontal) {
                            NativeSelectableText(text: code, style: .monospacedCallout, markdown: false, wraps: false)
                        }
                        .reservesHorizontalSwipe()
                    }
                }
                .padding(12)
            }
        }
        .background(NativeTheme.codeSurface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(NativeTheme.border, lineWidth: 0.6)
        )
    }
}

private struct NativeHTMLPreviewCard: View {
    let html: String
    @State private var fullScreen = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "safari.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(NativeTheme.accent)
                Text("HTML 实时渲染预览")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Button { fullScreen = true } label: {
                    Label("全屏交互", systemImage: "arrow.up.left.and.arrow.down.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(NativeTheme.accent)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(NativeTheme.accent.opacity(0.12), in: Capsule())
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(NativeTheme.codeHeader)

            Divider().opacity(0.45)

            NativeSandboxedWebPreview(markup: html, isSVG: false, interactive: true)
                .frame(maxWidth: .infinity)
                .frame(height: 250)
                .background(Color.white)
        }
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(NativeTheme.border, lineWidth: 0.6)
        )
        .fullScreenCover(isPresented: $fullScreen) {
            NativeFullScreenWebViewer(title: "HTML 预览", markup: html, isSVG: false) {
                fullScreen = false
            }
        }
    }
}
