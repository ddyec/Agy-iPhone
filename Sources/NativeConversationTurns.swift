import SwiftUI
import UIKit

struct NativeConversationTurns: View {
    let turns: [NativeConversationTurn]
    let mode: NativeOutputMode
    var body: some View {
        ForEach(turns) { turn in
            NativeTurnTimeline(turn: turn, mode: mode).equatable()
        }
    }
}

private struct NativeTurnTimeline: View, Equatable {
    let turn: NativeConversationTurn
    let mode: NativeOutputMode
    @State private var thinkingExpanded = false
    @State private var executionExpanded = false

    static func == (lhs: NativeTurnTimeline, rhs: NativeTurnTimeline) -> Bool {
        lhs.mode == rhs.mode && lhs.turn == rhs.turn
    }

    private var sections: [NativeProcessSection] { turn.sections }
    private var thinkingMessages: [ChatMessage] { turn.thinkingMessages }
    private var executionSections: [NativeProcessSection] { turn.executionSections }
    private var guidanceMessages: [ChatMessage] { sections.filter { $0.kind == .guidance }.flatMap(\.messages) }
    private var nonGuidanceExecutionSections: [NativeProcessSection] { executionSections.filter { $0.kind != .guidance } }
    private var toolMessages: [ChatMessage] { turn.toolMessages }
    private var fileChanges: [NativeFileDiffStat] { turn.fileChanges }
    private var surfacedToolSVGs: [String] { turn.surfacedToolSVGs }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let user = turn.user {
                NativeMessageRow(message: user).equatable().id(user.id)
            }
            if turn.running {
                if mode != .conclusion {
                    runningProcess
                } else if !guidanceMessages.isEmpty {
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(guidanceMessages) { message in
                            NativeMessageRow(message: message).equatable().id(message.id)
                        }
                    }
                }
                HStack(spacing: 9) {
                    ProgressView().controlSize(.small)
                    Text("AGY 正在思考与执行…")
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(.primary)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
                .glassEffect(.regular.tint(NativeTheme.accent.opacity(0.08)), in: Capsule())
            } else {
                settledProcess
                if !executionExpanded && !guidanceMessages.isEmpty {
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(guidanceMessages) { message in
                            NativeMessageRow(message: message).equatable().id(message.id + "-surfaced")
                        }
                    }
                }
                if !executionExpanded && !surfacedToolSVGs.isEmpty {
                    ForEach(surfacedToolSVGs, id: \.self) { svg in
                        NativeMediaPreview(svgMarkup: svg)
                    }
                }
            }
            if let final = turn.conclusion {
                NativeMessageRow(message: final).equatable().id(final.id)
            }
            if !turn.running && !fileChanges.isEmpty {
                NativeEditedFilesCard(changes: fileChanges)
            }
            if !turn.running, turn.conclusion == nil, !turn.process.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "info.circle")
                        .font(.caption)
                    Text("本轮未产生最终答复，可展开上方过程查看执行结果。")
                        .font(.caption)
                }
                .foregroundStyle(.secondary)
                .padding(.horizontal, 6)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onChange(of: turn.running) { _, running in
            if !running {
                withAnimation(NativeTheme.cardSpring) {
                    thinkingExpanded = false
                    executionExpanded = false
                }
            }
        }
    }

    private var runningProcess: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(sections) { section in
                switch section.kind {
                case .guidance:
                    ForEach(section.messages) { message in
                        NativeMessageRow(message: message)
                    }
                case .thinking:
                    ForEach(section.messages) { message in
                        NativeThinkingCard(message: message)
                            .id(message.id + "-working")
                    }
                case .summary:
                    ForEach(section.messages) { message in
                        NativeSummaryCard(message: message)
                            .id(message.id + "-working")
                    }
                case .tools:
                    NativeToolGroup(section: section, defaultExpanded: true)
                        .id(section.id + "-working")
                }
            }
        }
    }

    @ViewBuilder private var settledProcess: some View {
        if !thinkingMessages.isEmpty || !nonGuidanceExecutionSections.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                if !thinkingMessages.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        Button {
                            withAnimation(NativeTheme.cardSpring) {
                                thinkingExpanded.toggle()
                            }
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: "brain")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(NativeTheme.thinking)
                                    .frame(width: 26, height: 26)
                                    .background(NativeTheme.thinking.opacity(0.14), in: RoundedRectangle(cornerRadius: 8, style: .continuous))

                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 6) {
                                        Text(thinkingExpanded ? "收起思考过程" : "思考过程")
                                            .font(.footnote.weight(.semibold))
                                            .foregroundStyle(.primary)
                                        Text("\(thinkingMessages.count) 段")
                                            .font(.caption2.weight(.semibold).monospacedDigit())
                                            .foregroundStyle(NativeTheme.thinking)
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 1.5)
                                            .background(NativeTheme.thinking.opacity(0.12), in: Capsule())
                                    }
                                    if !thinkingExpanded, let first = thinkingMessages.first {
                                        Text(firstLineExcerpt(first.text))
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                    }
                                }

                                Spacer(minLength: 4)

                                Image(systemName: "chevron.down")
                                    .font(.caption2.weight(.bold))
                                    .foregroundStyle(.tertiary)
                                    .rotationEffect(.degrees(thinkingExpanded ? 180 : 0))
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 9.5)
                            .agyCard(cornerRadius: 15, fill: NativeTheme.surface.opacity(0.9))
                        }
                        .buttonStyle(AGYCardPressStyle(scale: 0.985))

                        if thinkingExpanded {
                            VStack(alignment: .leading, spacing: 8) {
                                ForEach(thinkingMessages) { message in
                                    NativeThinkingCard(message: message, initiallyExpanded: true)
                                }
                            }
                            .padding(.leading, 6)
                            .transition(.opacity.combined(with: .move(edge: .top)))
                        }
                    }
                }

                if !nonGuidanceExecutionSections.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        Button {
                            withAnimation(NativeTheme.cardSpring) {
                                executionExpanded.toggle()
                            }
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: "terminal.fill")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(NativeTheme.accent)
                                    .frame(width: 26, height: 26)
                                    .background(NativeTheme.accent.opacity(0.13), in: RoundedRectangle(cornerRadius: 8, style: .continuous))

                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 6) {
                                        Text(executionExpanded ? "收起执行记录" : "执行操作")
                                            .font(.footnote.weight(.semibold))
                                            .foregroundStyle(.primary)
                                        if !toolMessages.isEmpty {
                                            Text("\(toolMessages.count) 项工具")
                                                .font(.caption2.weight(.semibold).monospacedDigit())
                                                .foregroundStyle(NativeTheme.accent)
                                                .padding(.horizontal, 6)
                                                .padding(.vertical, 1.5)
                                                .background(NativeTheme.accent.opacity(0.12), in: Capsule())
                                        }
                                    }
                                    if !executionExpanded {
                                        Text(executionPreview)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                            .truncationMode(.tail)
                                    }
                                }

                                Spacer(minLength: 4)

                                Image(systemName: "chevron.down")
                                    .font(.caption2.weight(.bold))
                                    .foregroundStyle(.tertiary)
                                    .rotationEffect(.degrees(executionExpanded ? 180 : 0))
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 9.5)
                            .agyCard(cornerRadius: 15, fill: NativeTheme.surface.opacity(0.9))
                        }
                        .buttonStyle(AGYCardPressStyle(scale: 0.985))

                        if executionExpanded {
                            VStack(alignment: .leading, spacing: 10) {
                                ForEach(executionSections) { section in
                                    switch section.kind {
                                    case .guidance:
                                        ForEach(section.messages) { message in
                                            NativeMessageRow(message: message)
                                        }
                                    case .summary:
                                        ForEach(section.messages) { message in
                                            NativeSummaryCard(message: message)
                                                .id(message.id + "-finished")
                                        }
                                    case .tools:
                                        NativeToolGroup(section: section, defaultExpanded: true)
                                            .id(section.id + "-finished")
                                    case .thinking:
                                        EmptyView()
                                    }
                                }
                            }
                            .padding(.leading, 6)
                            .transition(.opacity.combined(with: .move(edge: .top)))
                        }
                    }
                }
            }
        }
    }

    private var executionPreview: String {
        if !toolMessages.isEmpty {
            return NativeConversationPresentation.toolGroupPreview(toolMessages)
        }
        if let firstSummary = executionSections.first(where: { $0.kind == .summary })?.messages.first {
            return firstLineExcerpt(firstSummary.text)
        }
        return "查看完整执行步骤"
    }

    private func firstLineExcerpt(_ raw: String) -> String {
        let line = raw.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "# *>-")) }
            .first { !$0.isEmpty } ?? ""
        return line.count > 44 ? String(line.prefix(44)) + "…" : line
    }
}

private struct NativeToolGroup: View {
    let section: NativeProcessSection
    var defaultExpanded = false
    @State private var expanded: Bool
    private var active: Bool { section.messages.contains { ["ACTIVE", "RUNNING"].contains($0.value["toolState"].string) } }
    private var hasError: Bool { section.messages.contains { $0.value["isError"].bool } }

    init(section: NativeProcessSection, defaultExpanded: Bool = false) {
        self.section = section
        self.defaultExpanded = defaultExpanded
        _expanded = State(initialValue: defaultExpanded)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                withAnimation(NativeTheme.cardSpring) {
                    expanded.toggle()
                }
            } label: {
                HStack(spacing: 8) {
                    if active {
                        ProgressView().controlSize(.mini)
                    } else {
                        Image(systemName: hasError ? "exclamationmark.triangle.fill" : "hammer.fill")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(hasError ? NativeTheme.warning : NativeTheme.accent)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text("执行步骤 · \(section.messages.count) 项")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(hasError ? NativeTheme.warning : .primary)
                        if !expanded {
                            Text(NativeConversationPresentation.toolGroupPreview(section.messages))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                    Spacer(minLength: 4)
                    Image(systemName: "chevron.down")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(.tertiary)
                        .rotationEffect(.degrees(expanded ? 180 : 0))
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8.5)
                .background(Color(uiColor: .tertiarySystemFill).opacity(0.85), in: RoundedRectangle(cornerRadius: 13, style: .continuous))
            }
            .buttonStyle(.plain)

            if expanded {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(section.messages) { message in
                        NativeToolActionRow(message: message).equatable()
                    }
                }
            }
        }
    }
}

private struct NativeToolActionRow: View, Equatable {
    let message: ChatMessage
    @State private var showDetail = false

    static func == (lhs: NativeToolActionRow, rhs: NativeToolActionRow) -> Bool {
        lhs.message.id == rhs.message.id
            && lhs.message.value["toolState"].string == rhs.message.value["toolState"].string
            && lhs.message.value["isError"].bool == rhs.message.value["isError"].bool
            && lhs.message.value["toolOutput"].string.utf8.count == rhs.message.value["toolOutput"].string.utf8.count
    }

    var body: some View {
        let brief = NativeConversationPresentation.toolBrief(message)
        let diff = NativeConversationPresentation.computeToolDiff(message)
        let failed = message.value["isError"].bool
        let active = ["ACTIVE", "RUNNING"].contains(message.value["toolState"].string)
        VStack(alignment: .leading, spacing: 8) {
            Button {
                withAnimation(NativeTheme.cardSpring) {
                    showDetail.toggle()
                }
            } label: {
                HStack(spacing: 8) {
                    if active {
                        ProgressView().controlSize(.mini).frame(width: 18)
                    } else {
                        Image(systemName: failed ? "exclamationmark.triangle.fill" : brief.icon)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(failed ? NativeTheme.warning : NativeTheme.accent)
                            .frame(width: 18)
                    }
                    Text(brief.action)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(failed ? NativeTheme.warning : .primary)
                    if !brief.detail.isEmpty {
                        Text(brief.detail)
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    Spacer(minLength: 4)
                    if diff.added > 0 || diff.removed > 0 {
                        NativeDiffBadge(added: diff.added, removed: diff.removed)
                    }
                    if failed {
                        Text("失败")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(NativeTheme.warning)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(NativeTheme.warning.opacity(0.14), in: Capsule())
                    }
                    Image(systemName: showDetail ? "chevron.up" : "chevron.right")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.tertiary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            NativeMessageMedia(message: message)

            if showDetail {
                Divider().opacity(0.45)
                VStack(alignment: .leading, spacing: 8) {
                    if !diff.lines.isEmpty {
                        NativeUnifiedDiffView(lines: diff.lines, maxHeight: 240)
                    }
                    if message.value["details"] != .null {
                        let paramsPretty = message.value["details"].pretty
                        if !paramsPretty.isEmpty && paramsPretty != "{}" {
                            NativeCodeBlock(language: "参数", code: paramsPretty, collapsed: false)
                        }
                    }
                    ForEach(Array(message.content.enumerated()), id: \.offset) { _, block in
                        if block["type"].string == "text" {
                            let textStr = block["text"].string
                            if !textStr.isEmpty {
                                NativeMarkdown(text: textStr, secondary: true).equatable()
                            }
                        } else if block["type"].string == "toolCall" {
                            NativeCodeBlock(
                                language: "参数",
                                code: block["rawInput"].string.isEmpty ? block["arguments"].pretty : block["rawInput"].string,
                                collapsed: false
                            )
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .agyCard(cornerRadius: 13, border: failed ? NativeTheme.warning.opacity(0.45) : NativeTheme.border)
    }
}

private struct NativeThinkingCard: View {
    let message: ChatMessage
    var initiallyExpanded = false
    @State private var expanded: Bool
    private var excerpt: String { NativeConversationPresentation.summaryExcerpt(message.text) }

    init(message: ChatMessage, initiallyExpanded: Bool = false) {
        self.message = message
        self.initiallyExpanded = initiallyExpanded
        _expanded = State(initialValue: initiallyExpanded)
    }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Capsule()
                .fill(NativeTheme.thinking.opacity(0.55))
                .frame(width: 3)
                .padding(.vertical, 2)

            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 5) {
                    Image(systemName: "brain")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(NativeTheme.thinking)
                    Text("思考")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                    if excerpt != message.text.trimmingCharacters(in: .whitespacesAndNewlines) {
                        Button(expanded ? "收起" : "展开") {
                            withAnimation(NativeTheme.cardSpring) { expanded.toggle() }
                        }
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(NativeTheme.thinking)
                    }
                }
                NativeMarkdown(text: expanded ? message.text : excerpt, secondary: true).equatable()
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .agyCard(cornerRadius: 15, fill: NativeTheme.surface.opacity(0.75))
    }
}

private struct NativeSummaryCard: View {
    let message: ChatMessage
    @State private var expanded = false
    private var excerpt: String { NativeConversationPresentation.summaryExcerpt(message.text) }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Capsule()
                .fill(NativeTheme.accent.opacity(0.55))
                .frame(width: 3)
                .padding(.vertical, 2)

            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 5) {
                    Image(systemName: "text.bubble.fill")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(NativeTheme.accent)
                    Text("阶段进展")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                    if excerpt != message.text.trimmingCharacters(in: .whitespacesAndNewlines) {
                        Button(expanded ? "收起" : "展开") {
                            withAnimation(NativeTheme.cardSpring) { expanded.toggle() }
                        }
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(NativeTheme.accent)
                    }
                }
                NativeMarkdown(text: expanded ? message.text : excerpt, secondary: true).equatable()
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .agyCard(cornerRadius: 15, fill: NativeTheme.surface.opacity(0.85))
    }
}

struct NativeDiffBadge: View {
    let added: Int
    let removed: Int

    var body: some View {
        HStack(spacing: 4) {
            if added > 0 {
                Text("+\(added)")
                    .font(.system(.caption2, design: .monospaced).weight(.semibold))
                    .foregroundStyle(NativeTheme.success)
                    .padding(.horizontal, 5.5)
                    .padding(.vertical, 2)
                    .background(NativeTheme.success.opacity(0.13), in: Capsule())
            }
            if removed > 0 {
                Text("-\(removed)")
                    .font(.system(.caption2, design: .monospaced).weight(.semibold))
                    .foregroundStyle(NativeTheme.danger)
                    .padding(.horizontal, 5.5)
                    .padding(.vertical, 2)
                    .background(NativeTheme.danger.opacity(0.13), in: Capsule())
            }
        }
    }
}

private struct NativeEditedFilesCard: View {
    let changes: [NativeFileDiffStat]
    @State private var expanded: Bool
    @State private var inspected: NativeFileDiffStat?

    init(changes: [NativeFileDiffStat]) {
        self.changes = changes
        _expanded = State(initialValue: changes.count <= 6)
    }

    private var totalAdded: Int { changes.reduce(0) { $0 + $1.added } }
    private var totalRemoved: Int { changes.reduce(0) { $0 + $1.removed } }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(NativeTheme.cardSpring) {
                    expanded.toggle()
                }
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "doc.badge.gearshape.fill")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(NativeTheme.accent)
                        .frame(width: 26, height: 26)
                        .background(NativeTheme.accent.opacity(0.13), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    Text("已修改 \(changes.count) 个文件")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.primary)
                    NativeDiffBadge(added: totalAdded, removed: totalRemoved)
                    Spacer(minLength: 4)
                    Image(systemName: "chevron.down")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(.tertiary)
                        .rotationEffect(.degrees(expanded ? 180 : 0))
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 11)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if expanded {
                Divider().opacity(0.45)
                VStack(spacing: 0) {
                    ForEach(Array(changes.enumerated()), id: \.element.id) { index, stat in
                        Button {
                            inspected = stat
                        } label: {
                            HStack(spacing: 10) {
                                AGYFileIconBadge(name: stat.fileName, isDirectory: false, size: 28)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(stat.fileName)
                                        .font(.system(.footnote, design: .monospaced).weight(.semibold))
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                    if !stat.directory.isEmpty {
                                        Text(stat.directory)
                                            .font(.system(.caption2, design: .monospaced))
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                            .truncationMode(.head)
                                    }
                                }
                                Spacer(minLength: 6)
                                if stat.added > 0 || stat.removed > 0 {
                                    NativeDiffBadge(added: stat.added, removed: stat.removed)
                                } else {
                                    Text("已更新")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                                Image(systemName: "chevron.right")
                                    .font(.system(size: 10, weight: .bold))
                                    .foregroundStyle(.tertiary)
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 9.5)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)

                        if index + 1 < changes.count {
                            Divider().padding(.leading, 52).opacity(0.4)
                        }
                    }
                }
            }
        }
        .agyCard(cornerRadius: 18)
        .sheet(item: $inspected) { stat in
            NativeDiffSheet(stat: stat)
        }
    }
}

private struct NativeUnifiedDiffView: View {
    let lines: [NativeDiffLine]
    var maxHeight: CGFloat? = nil

    var body: some View {
        let content = ScrollView(.horizontal, showsIndicators: true) {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(lines) { line in
                    HStack(spacing: 0) {
                        Rectangle()
                            .fill(gutterAccent(for: line.kind))
                            .frame(width: 3)
                        HStack(spacing: 8) {
                            Text(String(line.kind))
                                .font(.system(.caption, design: .monospaced).weight(.bold))
                                .foregroundStyle(prefixColor(for: line.kind))
                                .frame(width: 14, alignment: .center)
                            Text(line.text.isEmpty ? " " : line.text)
                                .font(.system(.caption, design: .monospaced))
                                .foregroundStyle(textColor(for: line.kind))
                                .fixedSize(horizontal: true, vertical: false)
                        }
                        .padding(.horizontal, 9)
                        .padding(.vertical, 3.5)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Rectangle().fill(rowBackground(for: line.kind)))
                }
            }
            .frame(minWidth: 280, alignment: .leading)
        }
        .reservesHorizontalSwipe()

        Group {
            if let maxHeight {
                ScrollView(.vertical, showsIndicators: true) {
                    content
                }
                .frame(maxHeight: maxHeight)
            } else {
                content
            }
        }
        .background(NativeTheme.codeSurface, in: RoundedRectangle(cornerRadius: 13, style: .continuous))
        .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 13, style: .continuous)
                .strokeBorder(NativeTheme.border, lineWidth: 0.6)
        )
    }

    private func prefixColor(for kind: Character) -> Color {
        switch kind {
        case "+": return NativeTheme.success
        case "-": return NativeTheme.danger
        default: return .secondary
        }
    }

    private func textColor(for kind: Character) -> Color {
        switch kind {
        case "+": return .primary
        case "-": return .primary
        default: return .secondary
        }
    }

    private func gutterAccent(for kind: Character) -> Color {
        switch kind {
        case "+": return NativeTheme.success.opacity(0.8)
        case "-": return NativeTheme.danger.opacity(0.8)
        default: return .clear
        }
    }

    private func rowBackground(for kind: Character) -> Color {
        switch kind {
        case "+": return NativeTheme.success.opacity(0.14)
        case "-": return NativeTheme.danger.opacity(0.14)
        default: return .clear
        }
    }
}

struct NativeDiffSheet: View {
    let stat: NativeFileDiffStat
    @Environment(\.dismiss) private var dismiss
    @State private var copied = false

    private var rawDiffText: String {
        stat.lines.map { "\($0.kind)\($0.text)" }.joined(separator: "\n")
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    HStack(alignment: .top, spacing: 12) {
                        AGYFileIconBadge(name: stat.fileName, isDirectory: false, size: 40)
                        VStack(alignment: .leading, spacing: 5) {
                            HStack(spacing: 8) {
                                Text(stat.fileName)
                                    .font(.headline)
                                    .lineLimit(1)
                                Spacer()
                                NativeDiffBadge(added: stat.added, removed: stat.removed)
                            }
                            Text(stat.path)
                                .font(.system(.caption, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }
                    }
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .agyCard(cornerRadius: 18)

                    if stat.lines.isEmpty {
                        ContentUnavailableView(
                            "暂无逐行 Diff",
                            systemImage: "doc.text.magnifyingglass",
                            description: Text("这条历史记录只保存了改动统计，未记录逐行补丁内容。")
                        )
                        .padding(.top, 28)
                    } else {
                        VStack(alignment: .leading, spacing: 8) {
                            AGYSectionHeader(title: "变更对比", badge: "\(stat.lines.count) 行")
                            NativeUnifiedDiffView(lines: stat.lines)
                        }
                    }
                }
                .padding(16)
            }
            .scrollEdgeEffectStyle(.soft, for: .top)
            .scrollEdgeEffectStyle(.soft, for: .bottom)
            .background(NativeTheme.canvas.ignoresSafeArea())
            .navigationTitle("文件改动")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    if !stat.lines.isEmpty {
                        Button {
                            UIPasteboard.general.string = rawDiffText
                            withAnimation(NativeTheme.quickSpring) { copied = true }
                            Task {
                                try? await Task.sleep(for: .seconds(1.5))
                                withAnimation(NativeTheme.quickSpring) { copied = false }
                            }
                        } label: {
                            Label(copied ? "已复制" : "复制 Diff", systemImage: copied ? "checkmark" : "doc.on.doc")
                        }
                        .sensoryFeedback(.success, trigger: copied)
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }
}
