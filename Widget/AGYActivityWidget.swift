import ActivityKit
import SwiftUI
import WidgetKit

@main struct AGYActivityWidgets: WidgetBundle {
    var body: some Widget { AGYTaskWidget() }
}

struct AGYTaskWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: AGYActivityAttributes.self) { context in
            AGYActivityCard(context: context)
                .padding(.horizontal, 14)
                .padding(.vertical, 11)
                .activityBackgroundTint(Color(.secondarySystemBackground).opacity(0.92))
                .activitySystemActionForegroundColor(.primary)
                .widgetURL(AGYActivityPolicy.link(session: context.attributes.sessionID, scope: context.attributes.scope))
        } dynamicIsland: { context in
            DynamicIsland {
                // Keep a compact 20pt row beside the camera to avoid any cutout overlap.
                DynamicIslandExpandedRegion(.leading) {
                    HStack(spacing: 6) {
                        Image("AntigravityMark")
                            .resizable()
                            .scaledToFit()
                            .frame(width: 18, height: 18)
                        Circle()
                            .fill(AGYActivityStyle.phaseColor(context))
                            .frame(width: 6, height: 6)
                        Text(context.isStale ? "最近状态" : context.state.label)
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    .frame(height: 20, alignment: .center)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    AGYActivityElapsed(context: context, compact: true)
                        .frame(width: 46, height: 20, alignment: .trailing)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    Text(context.state.title)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            } compactLeading: {
                Image("AntigravityMark")
                    .resizable()
                    .scaledToFit()
                    .frame(width: 16, height: 16)
            } compactTrailing: {
                if context.state.phase == "review", !context.isStale {
                    Text("审批")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.orange)
                } else {
                    AGYActivityElapsed(context: context, compact: true)
                        .frame(width: 42, alignment: .trailing)
                }
            } minimal: {
                Image("AntigravityMark")
                    .resizable()
                    .scaledToFit()
                    .frame(width: 16, height: 16)
            }
            .contentMargins(.top, 4, for: .expanded)
            .contentMargins(.bottom, 6, for: .expanded)
            .widgetURL(AGYActivityPolicy.link(session: context.attributes.sessionID, scope: context.attributes.scope))
        }
    }
}

private enum AGYActivityStyle {
    static func phaseColor(_ context: ActivityViewContext<AGYActivityAttributes>) -> Color {
        if context.isStale { return .secondary }
        switch context.state.phase {
        case "review": return .orange
        case "error", "failed": return .red
        case "done", "completed": return .green
        case "paused": return .secondary
        default: return .blue
        }
    }
}

private struct AGYActivityCard: View {
    let context: ActivityViewContext<AGYActivityAttributes>

    var body: some View {
        let phaseColor = AGYActivityStyle.phaseColor(context)
        HStack(alignment: .center, spacing: 11) {
            Image("AntigravityMark")
                .resizable()
                .scaledToFit()
                .frame(width: 24, height: 24)
                .frame(width: 34, height: 34)
                .background(phaseColor.opacity(0.14), in: RoundedRectangle(cornerRadius: 10, style: .continuous))

            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    HStack(spacing: 5) {
                        Circle()
                            .fill(phaseColor)
                            .frame(width: 6, height: 6)
                        Text(context.isStale ? "最近状态" : context.state.label)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(context.isStale ? .secondary : phaseColor)
                    }
                    Spacer(minLength: 10)
                    AGYActivityElapsed(context: context)
                        .frame(width: 62, alignment: .trailing)
                }

                Text(context.state.title)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)

                if context.isStale {
                    HStack(spacing: 4) {
                        Text("更新于")
                        Text(context.state.updatedAt, style: .time)
                    }
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                } else if !context.state.detail.isEmpty, context.state.detail != "点按返回会话" {
                    Text(context.state.detail)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct AGYActivityElapsed: View {
    let context: ActivityViewContext<AGYActivityAttributes>
    var compact = false
    var body: some View {
        Group {
            if context.state.finished || context.isStale || context.state.phase == "paused" {
                Text(String(format: "%d:%02d", context.state.elapsed / 60, context.state.elapsed % 60))
            } else {
                Text(context.attributes.startedAt, style: .timer)
            }
        }
        .font(compact ? .caption2.weight(.medium).monospacedDigit() : .caption.weight(.semibold).monospacedDigit())
        .foregroundStyle(compact ? .primary : .secondary)
        .minimumScaleFactor(0.8)
        .lineLimit(1)
        .multilineTextAlignment(.trailing)
    }
}
