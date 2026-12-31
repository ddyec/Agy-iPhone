import SwiftUI
import UIKit

// MARK: - Semantic Palette Helpers

private enum NativeToolPalette {
    static let cyan = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.22, green: 0.80, blue: 0.90, alpha: 1)
            : UIColor(red: 0.03, green: 0.57, blue: 0.70, alpha: 1)
    })

    static let neutral = Color(uiColor: .secondaryLabel)

    static func accent(for category: NativeToolCategory, failed: Bool) -> Color {
        if failed { return NativeTheme.warning }
        switch category {
        case .command, .subagent:
            return NativeTheme.thinking
        case .deviceBuild, .task:
            return NativeTheme.warning
        case .deviceInspect, .web:
            return cyan
        case .edit:
            return NativeTheme.success
        case .read, .search, .checklist:
            return NativeTheme.accent
        case .generic:
            return neutral
        }
    }

    static func toneColor(_ tone: NativeToolOutcomeTone) -> Color {
        switch tone {
        case .running: return NativeTheme.accent
        case .success: return NativeTheme.success
        case .warning: return NativeTheme.warning
        case .error: return NativeTheme.danger
        case .neutral: return neutral
        }
    }
}

// MARK: - Tool Group Container (AGY-PC Style Interleaved Timeline Group)

struct NativeToolGroupView: View {
    let section: NativeProcessSection
    let defaultExpanded: Bool
    var toolDiffCounts: [String: NativeDiffCounts] = [:]
    @State private var expanded: Bool

    init(section: NativeProcessSection, defaultExpanded: Bool = false, toolDiffCounts: [String: NativeDiffCounts] = [:]) {
        self.section = section
        self.defaultExpanded = defaultExpanded
        self.toolDiffCounts = toolDiffCounts
        _expanded = State(initialValue: defaultExpanded)
    }

    private var stats: (activeCount: Int, errorCount: Int, doneCount: Int) {
        var active = 0
        var errors = 0
        for msg in section.messages {
            let state = msg.value["toolState"].string.uppercased()
            if state == "ACTIVE" || state == "RUNNING" {
                active += 1
            } else if msg.value["isError"].bool || !msg.value["errorMessage"].string.isEmpty {
                errors += 1
            }
        }
        return (active, errors, section.messages.count - active)
    }

    var body: some View {
        let info = stats
        let total = section.messages.count
        let statusText: String = info.activeCount > 0
            ? "进行中 \(info.doneCount)/\(total)"
            : info.errorCount > 0
                ? "\(info.errorCount) 项失败"
                : "全部完成"
        let statusColor: Color = info.activeCount > 0
            ? NativeTheme.accent
            : info.errorCount > 0
                ? NativeTheme.danger
                : .secondary

        VStack(alignment: .leading, spacing: 6) {
            Button {
                withAnimation(NativeTheme.cardSpring) {
                    expanded.toggle()
                }
            } label: {
                HStack(spacing: 8) {
                    if info.activeCount > 0 {
                        ProgressView().controlSize(.mini)
                            .frame(width: 16, height: 16)
                    } else if info.errorCount > 0 {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(NativeTheme.warning)
                            .frame(width: 16, height: 16)
                    } else {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(NativeTheme.success)
                            .frame(width: 16, height: 16)
                    }

                    VStack(alignment: .leading, spacing: 2) {
                        Text("执行过程 · \(total) 项")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(info.errorCount > 0 ? NativeTheme.warning : .primary)
                        if !expanded {
                            Text(NativeConversationPresentation.toolGroupPreview(section.messages))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                    }

                    Spacer(minLength: 4)

                    Text(statusText)
                        .font(.caption2.weight(.medium).monospacedDigit())
                        .foregroundStyle(statusColor)
                        .lineLimit(1)

                    Image(systemName: "chevron.down")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.tertiary)
                        .rotationEffect(.degrees(expanded ? 180 : 0))
                }
                .padding(.horizontal, 11)
                .padding(.vertical, 8)
                .background(
                    Color(uiColor: .tertiarySystemFill).opacity(0.75),
                    in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if expanded {
                HStack(alignment: .top, spacing: 8) {
                    Capsule()
                        .fill(Color(uiColor: .separator).opacity(0.45))
                        .frame(width: 2)
                        .padding(.leading, 8)
                        .padding(.vertical, 4)

                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(section.messages) { message in
                            NativeToolActionRow(message: message, precomputedCounts: toolDiffCounts[message.id]).equatable()
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
    }
}

// MARK: - Structured Tool Action Row

struct NativeToolActionRow: View, Equatable {
    let message: ChatMessage
    var precomputedCounts: NativeDiffCounts? = nil
    @State private var showDetail = false
    @State private var inspectedDiff: NativeFileDiffStat?

    static func == (lhs: NativeToolActionRow, rhs: NativeToolActionRow) -> Bool {
        lhs.message.id == rhs.message.id
            && lhs.precomputedCounts == rhs.precomputedCounts
            && lhs.message.value["toolState"].string == rhs.message.value["toolState"].string
            && lhs.message.value["isError"].bool == rhs.message.value["isError"].bool
            && lhs.message.value["toolOutput"].string.utf8.count == rhs.message.value["toolOutput"].string.utf8.count
            && lhs.message.text.utf8.count == rhs.message.text.utf8.count
    }

    var body: some View {
        let summary = NativeToolExecutionAnalyzer.analyzeSummary(message, precomputedDiffCounts: precomputedCounts)
        let accent = NativeToolPalette.accent(for: summary.category, failed: summary.failed)
        let isMonoHeadline = ((summary.category == .command || summary.category == .deviceBuild) && summary.subline.isEmpty)
            || summary.category == .read
            || summary.category == .edit

        VStack(alignment: .leading, spacing: 8) {
            Button {
                withAnimation(NativeTheme.cardSpring) {
                    showDetail.toggle()
                }
            } label: {
                VStack(alignment: .leading, spacing: 5) {
                    HStack(alignment: .center, spacing: 7) {
                        actionTag(summary: summary, accent: accent)

                        Text(summary.headline)
                            .font(isMonoHeadline ? .system(.caption, design: .monospaced) : .caption.weight(.medium))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .truncationMode(summary.category == .read || summary.category == .edit ? .middle : .tail)

                        Spacer(minLength: 4)

                        if summary.diffAdded > 0 || summary.diffRemoved > 0 {
                            NativeDiffBadge(added: summary.diffAdded, removed: summary.diffRemoved)
                        } else if !summary.outcomeBadge.isEmpty {
                            NativeToolStatusTag(text: summary.outcomeBadge, tone: summary.outcomeTone, compact: true)
                        }

                        Image(systemName: showDetail ? "chevron.up" : "chevron.right")
                            .font(.system(size: 9.5, weight: .bold))
                            .foregroundStyle(.tertiary)
                    }

                    if !summary.subline.isEmpty {
                        Text(summary.subline)
                            .font(.system(.caption2, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .padding(.leading, 2)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            NativeMessageMedia(message: message)

            if showDetail {
                Divider().opacity(0.42)
                let detail = NativeToolExecutionAnalyzer.analyzeDetail(message, precomputed: summary)
                detailBody(for: detail)
                    .transition(.opacity)
            }
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 8.5)
        .frame(maxWidth: .infinity, alignment: .leading)
        .agyCard(
            cornerRadius: 14,
            fill: NativeTheme.surface,
            border: summary.failed ? NativeTheme.danger.opacity(0.42) : NativeTheme.border
        )
        .sheet(item: $inspectedDiff) { stat in
            NativeDiffSheet(stat: stat)
        }
    }

    private func actionTag(summary: NativeToolRowSummary, accent: Color) -> some View {
        HStack(spacing: 4) {
            if summary.active {
                ProgressView().controlSize(.mini)
                    .scaleEffect(0.75)
                    .frame(width: 11, height: 11)
            } else {
                Image(systemName: summary.failed ? "exclamationmark.triangle.fill" : summary.brief.icon)
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(accent)
            }
            Text(summary.brief.action)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(accent)
                .lineLimit(1)
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(accent.opacity(0.13), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        .fixedSize(horizontal: true, vertical: false)
    }

    @ViewBuilder
    private func detailBody(for detail: NativeToolExecutionDetail) -> some View {
        switch detail.summary.category {
        case .command, .deviceBuild:
            NativeToolCommandDetailView(detail: detail)
        case .deviceInspect:
            NativeToolDeviceInspectDetailView(detail: detail)
        case .edit:
            NativeToolEditDetailView(detail: detail) { stat in
                inspectedDiff = stat
            }
        case .read:
            NativeToolReadDetailView(detail: detail)
        case .checklist:
            NativeToolChecklistDetailView(detail: detail)
        default:
            NativeToolGenericDetailView(detail: detail)
        }
    }
}

// MARK: - Command & DeviceBuild Detail

private struct NativeToolCommandDetailView: View {
    let detail: NativeToolExecutionDetail

    private var statusLabel: String {
        if detail.summary.active {
            return detail.summary.category == .deviceBuild ? "正在本机执行…" : "正在执行…"
        }
        if let ec = detail.exitCode {
            return (ec == 0 && !detail.summary.failed) ? "执行成功 · 退出码 \(ec)" : "执行失败 · 退出码 \(ec)"
        }
        return detail.summary.failed ? "执行失败" : "执行完成"
    }

    var body: some View {
        let isErr = detail.summary.outcomeTone == .error || detail.summary.failed
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 6) {
                NativeToolStatusTag(text: statusLabel, tone: detail.summary.outcomeTone, compact: false)
                Spacer(minLength: 4)
                if let cmd = detail.primaryCommand, !cmd.isEmpty {
                    NativeToolCopyButton(label: "复制命令", payload: cmd)
                }
                if !detail.outputBody.isEmpty {
                    NativeToolCopyButton(label: "复制输出", payload: detail.outputBody)
                }
            }

            if !detail.metadata.isEmpty {
                NativeToolInlineMetaLine(items: detail.metadata)
            }

            if !detail.commandSegments.isEmpty {
                let prompt = detail.summary.category == .deviceBuild ? "> " : "$ "
                let promptColor = detail.summary.category == .deviceBuild ? NativeTheme.warning : NativeTheme.thinking
                ScrollView(.vertical, showsIndicators: true) {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(Array(detail.commandSegments.enumerated()), id: \.offset) { _, segment in
                            HStack(alignment: .firstTextBaseline, spacing: 0) {
                                Text(prompt)
                                    .font(.system(.caption, design: .monospaced).weight(.bold))
                                    .foregroundStyle(promptColor)
                                Text(segment)
                                    .font(.system(.caption, design: .monospaced))
                                    .foregroundStyle(.primary)
                                    .textSelection(.enabled)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                }
                .frame(maxHeight: 136)
                .background(NativeTheme.codeSurface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }

            if !detail.outputBody.isEmpty {
                let titleBase = isErr ? "错误输出" : (detail.summary.category == .deviceBuild ? "构建日志" : "终端输出")
                let title = detail.outputLineCount > 0 ? "\(titleBase) · \(detail.outputLineCount) 行" : titleBase
                NativeToolCodeOutputBox(title: title, text: detail.outputBody, isError: isErr, maxHeight: 240)
            } else {
                NativeToolEmptyHintRow(hint: detail.emptyOutputHint, tone: detail.summary.outcomeTone)
            }

            if !detail.artifacts.isEmpty {
                let artItems = detail.artifacts.enumerated().map { idx, a in
                    NativeToolMetaItem(id: "art-\(idx)", label: "产物", value: a, monospace: true)
                }
                NativeToolInlineMetaLine(items: artItems)
            }

            if detail.hasRawParameters {
                NativeToolRawParamsDisclosure(parameters: detail.rawParameters)
            }
        }
    }
}

// MARK: - DeviceInspect Detail

private struct NativeToolDeviceInspectDetailView: View {
    let detail: NativeToolExecutionDetail

    private func badgeText(for dev: NativeToolDeviceSummary) -> String {
        let platLabel: String
        switch dev.platform.lowercased() {
        case "windows": platLabel = "Windows"
        case "macos": platLabel = "macOS"
        default: platLabel = dev.platform
        }
        return dev.architecture.isEmpty ? platLabel : "\(platLabel) · \(dev.architecture)"
    }

    private func deviceMeta(for dev: NativeToolDeviceSummary) -> [NativeToolMetaItem] {
        var meta: [NativeToolMetaItem] = []
        if dev.scpAvailable { meta.append(NativeToolMetaItem(id: "scp", label: "传输", value: "SCP 就绪")) }
        if dev.elevated { meta.append(NativeToolMetaItem(id: "elev", label: "权限", value: "管理员")) }
        if let ago = dev.lastSeenAgo {
            meta.append(NativeToolMetaItem(id: "seen", label: "心跳", value: String(format: "%.1fs 前", ago)))
        }
        return meta
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if detail.devices.isEmpty {
                NativeToolEmptyHintRow(hint: detail.emptyOutputHint, tone: detail.summary.outcomeTone)
            } else {
                ForEach(detail.devices) { dev in
                    let meta = deviceMeta(for: dev)
                    VStack(alignment: .leading, spacing: 7) {
                        HStack(spacing: 8) {
                            NativeToolStatusTag(text: badgeText(for: dev), tone: .success, compact: false)
                            if !meta.isEmpty {
                                NativeToolInlineMetaLine(items: meta)
                            }
                            Spacer(minLength: 0)
                        }

                        if !dev.tools.isEmpty {
                            NativeToolTagFlow(spacing: 5) {
                                ForEach(dev.tools, id: \.self) { tool in
                                    NativeToolSoftTag(text: tool, color: NativeTheme.accent, subtleNeutral: false)
                                }
                            }
                        }
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(NativeTheme.codeSurface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
            }

            if detail.hasRawParameters {
                NativeToolRawParamsDisclosure(parameters: detail.rawParameters)
            }
        }
    }
}

// MARK: - Edit / Write Detail

private struct NativeToolEditDetailView: View {
    let detail: NativeToolExecutionDetail
    let onInspectDiff: (NativeFileDiffStat) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let targetPath = detail.targetPath, !targetPath.isEmpty {
                HStack(spacing: 8) {
                    Text(targetPath)
                        .font(.system(.caption2, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 4)
                    if !detail.diffLines.isEmpty {
                        Button {
                            let (fileName, dir) = NativeConversationPresentation.splitTwoTonePath(targetPath)
                            onInspectDiff(NativeFileDiffStat(
                                path: targetPath,
                                fileName: fileName,
                                directory: dir,
                                added: detail.summary.diffAdded,
                                removed: detail.summary.diffRemoved,
                                lines: detail.diffLines
                            ))
                        } label: {
                            Label("全屏 Diff", systemImage: "arrow.up.left.and.arrow.down.right")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(NativeTheme.accent)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            if !detail.diffLines.isEmpty {
                NativeUnifiedDiffView(lines: detail.diffLines, maxHeight: 230)
            } else if !detail.outputBody.isEmpty {
                NativeToolCodeOutputBox(
                    title: detail.summary.failed ? "错误输出" : "变更结果",
                    text: detail.outputBody,
                    isError: detail.summary.failed,
                    maxHeight: 190
                )
            } else {
                NativeToolEmptyHintRow(hint: detail.emptyOutputHint, tone: detail.summary.outcomeTone)
            }

            if detail.summary.failed && !detail.diffLines.isEmpty && !detail.outputBody.isEmpty {
                NativeToolCodeOutputBox(title: "错误输出", text: detail.outputBody, isError: true, maxHeight: 160)
            }
        }
    }
}

// MARK: - Read Detail

private struct NativeToolReadDetailView: View {
    let detail: NativeToolExecutionDetail

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    if let path = detail.targetPath, !path.isEmpty {
                        Text(path)
                            .font(.system(.caption2, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    if let range = detail.lineRangeLabel, !range.isEmpty {
                        Text(range)
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                }
                Spacer(minLength: 4)
                if !detail.outputBody.isEmpty {
                    NativeToolCopyButton(label: "复制", payload: detail.outputBody)
                }
            }

            if !detail.outputBody.isEmpty {
                let heading = detail.summary.failed ? "读取错误" : "内容预览 · \(detail.outputLineCount) 行"
                NativeToolCodeOutputBox(title: heading, text: detail.outputBody, isError: detail.summary.failed, maxHeight: 220)
            } else {
                NativeToolEmptyHintRow(hint: detail.emptyOutputHint, tone: detail.summary.outcomeTone)
            }
        }
    }
}

// MARK: - Checklist (update_steps) Detail

private struct NativeToolChecklistDetailView: View {
    let detail: NativeToolExecutionDetail

    private func stepStyle(for status: String) -> (icon: String, color: Color, label: String, subtle: Bool) {
        switch status {
        case "done": return ("checkmark.circle.fill", NativeTheme.success, "完成", false)
        case "in_progress": return ("play.circle.fill", NativeTheme.accent, "进行中", false)
        case "failed": return ("xmark.circle.fill", NativeTheme.danger, "失败", false)
        case "skipped": return ("forward.circle", .secondary, "已跳过", true)
        default: return ("circle", .secondary, "待处理", true)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            if detail.checklistSteps.isEmpty {
                NativeToolEmptyHintRow(hint: detail.emptyOutputHint, tone: detail.summary.outcomeTone)
            } else {
                ForEach(detail.checklistSteps) { step in
                    let status = step.status.lowercased()
                    let meta = stepStyle(for: status)

                    HStack(alignment: .center, spacing: 8) {
                        Image(systemName: meta.icon)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(meta.color)
                            .frame(width: 15)

                        Text(step.title)
                            .font(status == "in_progress" ? .caption.weight(.semibold) : .caption)
                            .foregroundStyle((status == "done" || status == "skipped") ? .secondary : .primary)
                            .lineLimit(2)

                        Spacer(minLength: 4)

                        NativeToolSoftTag(text: meta.label, color: meta.color, subtleNeutral: meta.subtle)
                    }
                }
            }
        }
    }
}

// MARK: - Structured Generic Detail (Search / Web / Subagent / Task / MCP)

private struct NativeToolGenericDetailView: View {
    let detail: NativeToolExecutionDetail

    var body: some View {
        let isErr = detail.summary.outcomeTone == .error || detail.summary.failed
        VStack(alignment: .leading, spacing: 8) {
            if !detail.metadata.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(detail.metadata) { item in
                        HStack(alignment: .top, spacing: 8) {
                            Text(item.label)
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(.secondary)
                                .frame(width: 68, alignment: .leading)

                            let displayVal = item.value.count > 500 ? String(item.value.prefix(500)) + "…" : item.value
                            Text(displayVal)
                                .font(item.monospace ? .system(.caption2, design: .monospaced) : .caption2)
                                .foregroundStyle(.primary)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
                .padding(10)
                .background(NativeTheme.codeSurface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }

            if !detail.outputBody.isEmpty {
                let heading = isErr ? "错误输出" : (detail.outputLineCount > 1 ? "执行结果 · \(detail.outputLineCount) 行" : "执行结果")
                NativeToolCodeOutputBox(title: heading, text: detail.outputBody, isError: isErr, maxHeight: 230)
            } else {
                NativeToolEmptyHintRow(hint: detail.emptyOutputHint, tone: detail.summary.outcomeTone)
            }

            if detail.hasRawParameters {
                NativeToolRawParamsDisclosure(parameters: detail.rawParameters)
            }
        }
    }
}

// MARK: - Shared Reusable Subcomponents

private struct NativeToolStatusTag: View {
    let text: String
    let tone: NativeToolOutcomeTone
    let compact: Bool

    private var glyph: String? {
        switch tone {
        case .success: return "checkmark"
        case .error: return "xmark"
        case .warning: return "exclamationmark.triangle.fill"
        case .running: return "bolt.fill"
        case .neutral: return nil
        }
    }

    var body: some View {
        let color = NativeToolPalette.toneColor(tone)
        HStack(spacing: 3.5) {
            if let glyph {
                Image(systemName: glyph)
                    .font(.system(size: compact ? 8.5 : 9.5, weight: .bold))
                    .foregroundStyle(color)
            }
            Text(text)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(tone == .neutral ? Color.secondary : color)
                .lineLimit(1)
        }
        .padding(.horizontal, compact ? 6.5 : 8)
        .padding(.vertical, compact ? 2.5 : 3.5)
        .background(
            color.opacity(tone == .neutral ? 0.11 : 0.14),
            in: RoundedRectangle(cornerRadius: 6, style: .continuous)
        )
        .fixedSize(horizontal: true, vertical: false)
    }
}

private struct NativeToolSoftTag: View {
    let text: String
    let color: Color
    let subtleNeutral: Bool

    var body: some View {
        Text(text)
            .font(.caption2.weight(.medium))
            .foregroundStyle(subtleNeutral ? Color.secondary : color)
            .lineLimit(1)
            .padding(.horizontal, 6.5)
            .padding(.vertical, 2.5)
            .background(
                color.opacity(subtleNeutral ? 0.11 : 0.14),
                in: RoundedRectangle(cornerRadius: 6, style: .continuous)
            )
            .fixedSize(horizontal: true, vertical: false)
    }
}

private struct NativeToolInlineMetaLine: View {
    let items: [NativeToolMetaItem]

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 5) {
                ForEach(Array(items.enumerated()), id: \.element.id) { idx, item in
                    if idx > 0 {
                        Text("·")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                    let valText = item.value.count > 36 ? String(item.value.prefix(36)) + "…" : item.value
                    Text(valText)
                        .font(item.monospace ? .system(.caption2, design: .monospaced) : .caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
        }
        .reservesHorizontalSwipe()
    }
}

private struct NativeToolEmptyHintRow: View {
    let hint: String
    let tone: NativeToolOutcomeTone

    private var icon: String {
        switch tone {
        case .success: return "checkmark.circle"
        case .error: return "xmark.octagon"
        case .warning: return "exclamationmark.triangle"
        case .running: return "clock"
        case .neutral: return "info.circle"
        }
    }

    var body: some View {
        let color = NativeToolPalette.toneColor(tone)
        HStack(spacing: 6) {
            Image(systemName: icon)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(color)
            Text(hint)
                .font(.caption)
                .foregroundStyle(tone == .error ? NativeTheme.danger : .secondary)
        }
        .padding(.vertical, 2)
    }
}

private struct NativeToolCodeOutputBox: View {
    let title: String
    let text: String
    let isError: Bool
    let maxHeight: CGFloat

    @State private var wrapped = true

    private var displayText: String {
        guard text.count > 4000 else { return text }
        return String(text.prefix(4000)) + "\n…（输出过长，已截断前 4000 字符）"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Text(title)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(isError ? NativeTheme.danger : .secondary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Button(wrapped ? "已换行" : "不换行") {
                    wrapped.toggle()
                }
                .font(.caption2.weight(.medium))
                .foregroundStyle(.secondary)
                .buttonStyle(.plain)

                NativeToolCopyButton(label: "复制", payload: text)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(NativeTheme.codeHeader.opacity(0.85))

            Divider().opacity(0.35)

            Group {
                if wrapped {
                    ScrollView(.vertical, showsIndicators: true) {
                        Text(displayText)
                            .font(.system(.caption2, design: .monospaced))
                            .foregroundStyle(isError ? NativeTheme.danger : .primary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 8)
                    }
                    .frame(maxHeight: maxHeight)
                } else {
                    ScrollView([.horizontal, .vertical], showsIndicators: true) {
                        Text(displayText)
                            .font(.system(.caption2, design: .monospaced))
                            .foregroundStyle(isError ? NativeTheme.danger : .primary)
                            .fixedSize(horizontal: true, vertical: false)
                            .textSelection(.enabled)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 8)
                    }
                    .frame(maxHeight: maxHeight)
                    .reservesHorizontalSwipe()
                }
            }
        }
        .background(NativeTheme.codeSurface)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(isError ? NativeTheme.danger.opacity(0.45) : NativeTheme.border, lineWidth: isError ? 0.8 : 0.5)
        )
    }
}

private struct NativeToolRawParamsDisclosure: View {
    let parameters: WireValue
    @State private var open = false

    var body: some View {
        VStack(alignment: .trailing, spacing: 5) {
            Button {
                withAnimation(NativeTheme.quickSpring) {
                    open.toggle()
                }
            } label: {
                HStack(spacing: 4) {
                    Text(open ? "收起原始参数" : "查看原始参数")
                    Image(systemName: open ? "chevron.up" : "chevron.down")
                        .font(.system(size: 8.5, weight: .bold))
                }
                .font(.caption2.weight(.medium))
                .foregroundStyle(.tertiary)
            }
            .buttonStyle(.plain)

            if open {
                let pretty = parameters.pretty
                if !pretty.isEmpty && pretty != "{}" {
                    NativeToolCodeOutputBox(title: "RAW JSON", text: pretty, isError: false, maxHeight: 160)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
    }
}

private struct NativeToolCopyButton: View {
    let label: String
    let payload: String
    @State private var copied = false

    var body: some View {
        Button {
            UIPasteboard.general.string = payload
            withAnimation(NativeTheme.quickSpring) { copied = true }
            Task {
                try? await Task.sleep(for: .seconds(1.4))
                withAnimation(NativeTheme.quickSpring) { copied = false }
            }
        } label: {
            HStack(spacing: 3) {
                Image(systemName: copied ? "checkmark" : "doc.on.doc")
                    .font(.system(size: 9.5, weight: .semibold))
                Text(copied ? "已复制" : label)
                    .font(.caption2.weight(.medium))
            }
            .foregroundStyle(copied ? NativeTheme.success : .secondary)
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .background(Color(uiColor: .tertiarySystemFill).opacity(0.65), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .buttonStyle(.plain)
        .sensoryFeedback(.success, trigger: copied)
    }
}

/// Compact flow layout for wrapping device toolchain pills.
private struct NativeToolTagFlow: Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > 0 && x + size.width > maxWidth {
                x = 0
                y += rowHeight + spacing
                rowHeight = 0
            }
            rowHeight = max(rowHeight, size.height)
            x += size.width + spacing
        }
        return CGSize(width: min(maxWidth, max(x - spacing, 0)), height: y + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX
        var y = bounds.minY
        var rowHeight: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > bounds.minX && x + size.width > bounds.maxX {
                x = bounds.minX
                y += rowHeight + spacing
                rowHeight = 0
            }
            subview.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            rowHeight = max(rowHeight, size.height)
            x += size.width + spacing
        }
    }
}
