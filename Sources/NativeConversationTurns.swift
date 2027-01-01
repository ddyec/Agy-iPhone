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
    @State private var processExpanded = false

    static func == (lhs: NativeTurnTimeline, rhs: NativeTurnTimeline) -> Bool {
        lhs.mode == rhs.mode && lhs.turn == rhs.turn
    }

    private var sections: [NativeProcessSection] { turn.sections }
    private var guidanceMessages: [ChatMessage] { sections.filter { $0.kind == .guidance }.flatMap(\.messages) }
    private var nonGuidanceSections: [NativeProcessSection] { sections.filter { $0.kind != .guidance } }
    private var fileChanges: [NativeFileDiffStat] { turn.fileChanges }
    private var surfacedToolSVGs: [String] { turn.surfacedToolSVGs }

    private var settledSummary: NativeSettledProcessSummary {
        turn.settledSummary ?? NativeConversationPresentation.summarizeSettled(sections: sections, fileChanges: fileChanges)
    }

    private var runningStatusLabel: String {
        let count = turn.toolMessages.count
        if mode == .conclusion {
            return count > 0 ? "AGY 正在执行（已完成 \(count) 项操作）…" : "AGY 正在思考…"
        }
        return count > 0 ? "AGY 正在执行（已进行 \(count) 项操作）…" : "AGY 正在思考…"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let user = turn.user {
                NativeMessageRow(message: user).equatable().id(user.id)
            }

            switch mode {
            case .original:
                originalBody
            case .steps:
                stepsBody
            case .conclusion:
                conclusionBody
            }

            if !turn.running && !fileChanges.isEmpty {
                NativeEditedFilesCard(changes: fileChanges)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onChange(of: turn.running) { _, running in
            if !running {
                withAnimation(NativeTheme.cardSpring) {
                    processExpanded = false
                }
            }
        }
    }

    // MARK: - 原版: Full Interleaved Timeline (Expanded by Default)

    @ViewBuilder private var originalBody: some View {
        if !sections.isEmpty {
            NativeTimelineSectionsView(
                sections: sections,
                isRunning: turn.running,
                expandAllThinking: true,
                maxInlineSections: 0,
                toolDiffCounts: turn.toolDiffCounts
            )
        }
        if let final = turn.conclusion {
            NativeMessageRow(message: final).equatable().id(final.id)
        }
        if turn.running {
            runningStatusPill(text: "AGY 正在输出…")
        }
    }

    // MARK: - 思考与执行: Live Interleaved Timeline -> Unified Settled Summary + Final Answer

    @ViewBuilder private var stepsBody: some View {
        if turn.running {
            if !sections.isEmpty {
                NativeTimelineSectionsView(
                    sections: sections,
                    isRunning: true,
                    expandAllThinking: false,
                    maxInlineSections: 18,
                    toolDiffCounts: turn.toolDiffCounts
                )
            }
            runningStatusPill(text: runningStatusLabel)
        } else if let final = turn.conclusion {
            if !nonGuidanceSections.isEmpty {
                NativeSettledProcessBar(
                    summary: settledSummary,
                    sections: sections,
                    toolDiffCounts: turn.toolDiffCounts,
                    expanded: $processExpanded
                )
            }
            if !processExpanded {
                surfacedArtifacts
            }
            NativeMessageRow(message: final).equatable().id(final.id)
        } else if !sections.isEmpty {
            NativeTimelineSectionsView(
                sections: sections,
                isRunning: false,
                expandAllThinking: false,
                maxInlineSections: 14,
                toolDiffCounts: turn.toolDiffCounts
            )
            if !surfacedToolSVGs.isEmpty {
                ForEach(surfacedToolSVGs, id: \.self) { svg in
                    NativeMediaPreview(svgMarkup: svg)
                }
            }
            HStack(spacing: 6) {
                Image(systemName: "info.circle")
                    .font(.caption)
                Text("本轮未产生额外总结，上方已展示完整思考与执行步骤。")
                    .font(.caption)
            }
            .foregroundStyle(.secondary)
            .padding(.horizontal, 6)
        }
    }

    // MARK: - 结论优先: Final Answer First -> Unified Settled Summary Below

    @ViewBuilder private var conclusionBody: some View {
        if turn.running {
            if !guidanceMessages.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(guidanceMessages) { message in
                        NativeMessageRow(message: message).equatable().id(message.id)
                    }
                }
            }
            runningStatusPill(text: runningStatusLabel)
        } else {
            if let final = turn.conclusion {
                NativeMessageRow(message: final).equatable().id(final.id)
            }
            if !processExpanded {
                surfacedArtifacts
            }
            if !nonGuidanceSections.isEmpty {
                NativeSettledProcessBar(
                    summary: settledSummary,
                    sections: sections,
                    toolDiffCounts: turn.toolDiffCounts,
                    expanded: $processExpanded
                )
            }
            if turn.conclusion == nil && !turn.process.isEmpty {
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
    }

    @ViewBuilder private var surfacedArtifacts: some View {
        if !guidanceMessages.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                ForEach(guidanceMessages) { message in
                    NativeMessageRow(message: message).equatable().id(message.id + "-surfaced")
                }
            }
        }
        if !surfacedToolSVGs.isEmpty {
            ForEach(surfacedToolSVGs, id: \.self) { svg in
                NativeMediaPreview(svgMarkup: svg)
            }
        }
    }

    private func runningStatusPill(text: String) -> some View {
        HStack(spacing: 9) {
            ProgressView().controlSize(.small)
            Text(text)
                .font(.footnote.weight(.medium))
                .foregroundStyle(.primary)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .glassEffect(.regular.tint(NativeTheme.accent.opacity(0.08)), in: Capsule())
    }
}

// MARK: - Unified Settled Process Summary Bar (AGY-PC Interleaved Expand)

private struct NativeSettledProcessBar: View {
    let summary: NativeSettledProcessSummary
    let sections: [NativeProcessSection]
    var toolDiffCounts: [String: NativeDiffCounts] = [:]
    @Binding var expanded: Bool

    private var hasError: Bool { summary.failedCount > 0 }

    private var iconName: String {
        if hasError { return "exclamationmark.triangle.fill" }
        if summary.totalToolCount > 0 && summary.thinkingCount > 0 { return "sparkles.rectangle.stack.fill" }
        if summary.thinkingCount > 0 { return "brain" }
        return "terminal.fill"
    }

    private var iconTint: Color {
        if hasError { return NativeTheme.warning }
        if summary.totalToolCount == 0 && summary.thinkingCount > 0 { return NativeTheme.thinking }
        return NativeTheme.accent
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            Button {
                withAnimation(NativeTheme.cardSpring) {
                    expanded.toggle()
                }
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: iconName)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(iconTint)
                        .frame(width: 28, height: 28)
                        .background(iconTint.opacity(0.13), in: RoundedRectangle(cornerRadius: 8.5, style: .continuous))

                    VStack(alignment: .leading, spacing: 2.5) {
                        Text(summary.title)
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(hasError ? NativeTheme.warning : .primary)
                            .lineLimit(1)
                            .truncationMode(.tail)

                        if !expanded && !summary.detail.isEmpty {
                            Text(summary.detail)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                    }

                    Spacer(minLength: 4)

                    HStack(spacing: 5) {
                        Text(expanded ? "收起" : "展开")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Image(systemName: "chevron.down")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(.tertiary)
                            .rotationEffect(.degrees(expanded ? 180 : 0))
                    }
                    .fixedSize(horizontal: true, vertical: false)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 9.5)
                .agyCard(
                    cornerRadius: 16,
                    fill: NativeTheme.surface.opacity(0.92),
                    border: hasError ? NativeTheme.warning.opacity(0.45) : NativeTheme.border
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(AGYCardPressStyle(scale: 0.985))

            if expanded {
                NativeTimelineSectionsView(
                    sections: sections,
                    isRunning: false,
                    expandAllThinking: false,
                    maxInlineSections: 0,
                    toolDiffCounts: toolDiffCounts
                )
                .padding(.leading, 4)
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
    }
}

// MARK: - Interleaved Timeline Sections with Early-Section Folding

private struct NativeTimelineSectionsView: View {
    let sections: [NativeProcessSection]
    let isRunning: Bool
    let expandAllThinking: Bool
    let maxInlineSections: Int
    var toolDiffCounts: [String: NativeDiffCounts] = [:]

    @State private var showEarly = false

    private var inlineStart: Int {
        guard maxInlineSections > 0, sections.count > maxInlineSections else { return 0 }
        return sections.count - max(6, maxInlineSections / 2)
    }

    private func earlyFoldLabel(for early: ArraySlice<NativeProcessSection>) -> String {
        let earlyToolCount = early.filter { $0.kind == .tools }.reduce(0) { $0 + $1.messages.count }
        let earlyThinkCount = early.filter { $0.kind == .thinking }.reduce(0) { $0 + $1.messages.count }
        var parts: [String] = []
        if earlyThinkCount > 0 { parts.append("\(earlyThinkCount) 段思考") }
        if earlyToolCount > 0 { parts.append("\(earlyToolCount) 项执行") }
        if parts.isEmpty {
            return showEarly ? "收起更早的 \(early.count) 组过程" : "展开更早的 \(early.count) 组过程"
        }
        let prefix = showEarly ? "收起更早的过程" : "展开更早的过程"
        return "\(prefix)（\(parts.joined(separator: " · "))）"
    }

    var body: some View {
        let start = inlineStart
        VStack(alignment: .leading, spacing: 9) {
            if start > 0 {
                let early = sections[..<start]
                Button {
                    withAnimation(NativeTheme.cardSpring) {
                        showEarly.toggle()
                    }
                } label: {
                    HStack(spacing: 7) {
                        Image(systemName: showEarly ? "chevron.up.circle.fill" : "clock.arrow.circlepath")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Text(earlyFoldLabel(for: early))
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        Spacer(minLength: 4)
                    }
                    .padding(.horizontal, 11)
                    .padding(.vertical, 8)
                    .background(Color(uiColor: .tertiarySystemFill).opacity(0.65), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                if showEarly {
                    ForEach(Array(early)) { section in
                        sectionView(section, defaultExpandTools: expandAllThinking || section.messages.count <= 6)
                    }
                    .transition(.opacity)
                }
            }

            ForEach(Array(sections[start...])) { section in
                let expandTools = isRunning || expandAllThinking || section.messages.count <= 6
                sectionView(section, defaultExpandTools: expandTools)
            }
        }
    }

    @ViewBuilder
    private func sectionView(_ section: NativeProcessSection, defaultExpandTools: Bool) -> some View {
        switch section.kind {
        case .guidance:
            ForEach(section.messages) { message in
                NativeMessageRow(message: message).equatable()
            }
        case .thinking:
            ForEach(section.messages) { message in
                NativeThinkingCard(message: message, initiallyExpanded: expandAllThinking)
                    .id(message.id + (isRunning ? "-live" : "-done"))
            }
        case .summary:
            ForEach(section.messages) { message in
                NativeSummaryCard(message: message, initiallyExpanded: expandAllThinking)
                    .id(message.id + (isRunning ? "-live" : "-done"))
            }
        case .tools:
            NativeToolGroupView(section: section, defaultExpanded: defaultExpandTools, toolDiffCounts: toolDiffCounts)
                .id(section.id + (isRunning ? "-live" : "-done"))
        }
    }
}

// MARK: - Quiet Violet-Rail Thinking Card

private struct NativeThinkingCard: View {
    let message: ChatMessage
    var initiallyExpanded = false
    @State private var expanded: Bool

    private var fullText: String {
        message.text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var excerpt: String {
        NativeConversationPresentation.summaryExcerpt(fullText)
    }

    private var isTruncated: Bool {
        excerpt != fullText
    }

    init(message: ChatMessage, initiallyExpanded: Bool = false) {
        self.message = message
        self.initiallyExpanded = initiallyExpanded
        _expanded = State(initialValue: initiallyExpanded)
    }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Capsule()
                .fill(NativeTheme.thinking.opacity(0.62))
                .frame(width: 2.5)
                .padding(.vertical, 2)

            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 5) {
                    Image(systemName: "brain")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(NativeTheme.thinking)
                    Text("思考")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                    if isTruncated {
                        Button(expanded ? "收起" : "展开") {
                            withAnimation(NativeTheme.cardSpring) { expanded.toggle() }
                        }
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(NativeTheme.thinking)
                        .buttonStyle(.plain)
                    }
                }
                NativeMarkdown(text: (expanded || !isTruncated) ? fullText : excerpt, secondary: true).equatable()
            }
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 9.5)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(NativeTheme.surface.opacity(0.62), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }
}

// MARK: - Stage Progress (Summary) Card

private struct NativeSummaryCard: View {
    let message: ChatMessage
    var initiallyExpanded = false
    @State private var expanded: Bool

    private var fullText: String {
        message.text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var excerpt: String {
        NativeConversationPresentation.summaryExcerpt(fullText)
    }

    private var isTruncated: Bool {
        excerpt != fullText
    }

    init(message: ChatMessage, initiallyExpanded: Bool = false) {
        self.message = message
        self.initiallyExpanded = initiallyExpanded
        _expanded = State(initialValue: initiallyExpanded)
    }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Capsule()
                .fill(NativeTheme.accent.opacity(0.62))
                .frame(width: 2.5)
                .padding(.vertical, 2)

            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 5) {
                    Image(systemName: "text.bubble.fill")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(NativeTheme.accent)
                    Text("阶段进展")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                    if isTruncated {
                        Button(expanded ? "收起" : "展开") {
                            withAnimation(NativeTheme.cardSpring) { expanded.toggle() }
                        }
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(NativeTheme.accent)
                        .buttonStyle(.plain)
                    }
                }
                NativeMarkdown(text: (expanded || !isTruncated) ? fullText : excerpt, secondary: true).equatable()
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .agyCard(cornerRadius: 15, fill: NativeTheme.surface.opacity(0.86))
    }
}

// MARK: - Diff Badge & Codex-Style Edited Files Card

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

struct NativeUnifiedDiffView: View {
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
