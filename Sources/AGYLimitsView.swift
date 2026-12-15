import SwiftUI

struct AGYLimitsView: View {
    @EnvironmentObject private var store: AGYStore

    private static let relativeFormatter: RelativeDateTimeFormatter = {
        let f = RelativeDateTimeFormatter()
        f.locale = Locale(identifier: "zh_Hans")
        f.unitsStyle = .short
        return f
    }()

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if let error = store.limitsError {
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(NativeTheme.danger)
                            .padding(.top, 2)
                        VStack(alignment: .leading, spacing: 6) {
                            Text("读取额度失败")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.primary)
                            Text(error)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(14)
                    .agyCard(cornerRadius: 18, fill: NativeTheme.danger.opacity(0.08), border: NativeTheme.danger.opacity(0.28))
                }

                if let limits = store.limits {
                    summaryHeader(limits)

                    ForEach(limits.groups) { group in
                        VStack(alignment: .leading, spacing: 10) {
                            AGYSectionHeader(
                                title: group.name,
                                badge: "\(group.buckets.count) 项"
                            )

                            VStack(spacing: 0) {
                                ForEach(Array(group.buckets.enumerated()), id: \.element.id) { index, bucket in
                                    bucketRow(bucket)
                                    if index + 1 < group.buckets.count {
                                        Divider()
                                            .padding(.leading, 16)
                                            .opacity(0.45)
                                    }
                                }
                            }
                            .agyCard(cornerRadius: 20)
                        }
                    }

                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 6) {
                            Image(systemName: "info.circle")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Text("额度说明")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                        }
                        Text("百分比为账户实际剩余额度；同组模型共享额度，独立额度按服务器账户返回结果显示。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .agyCard(cornerRadius: 16)
                } else if store.limitsLoading {
                    VStack(spacing: 12) {
                        ProgressView()
                            .controlSize(.regular)
                        Text("正在读取账户额度…")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 48)
                    .agyCard(cornerRadius: 20)
                } else {
                    ContentUnavailableView(
                        "暂无额度数据",
                        systemImage: "chart.bar.xaxis",
                        description: Text("下拉刷新或点击右上角按钮重新查询账户额度。")
                    )
                    .padding(.top, 40)
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 28)
        }
        .scrollEdgeEffectStyle(.soft, for: .top)
        .scrollEdgeEffectStyle(.soft, for: .bottom)
        .background(
            ZStack(alignment: .top) {
                NativeTheme.canvas.ignoresSafeArea()
                AGYAmbientBackdrop(height: 200, intensity: 0.7)
            }
        )
        .navigationTitle("账户额度")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    Task { await store.refreshLimits() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .disabled(store.limitsLoading)
                .accessibilityLabel("刷新额度")
            }
        }
        .refreshable { await store.refreshLimits() }
        .task { await store.refreshLimits() }
    }

    private func summaryHeader(_ limits: AGYLimits) -> some View {
        let allFractions = limits.groups.flatMap(\.buckets).compactMap(\.remaining_fraction)
        let lowest = allFractions.min()
        let statusTint: Color = {
            guard let lowest else { return NativeTheme.accent }
            if lowest < 0.12 { return NativeTheme.danger }
            if lowest < 0.30 { return NativeTheme.warning }
            return NativeTheme.success
        }()
        let statusLabel: String = {
            guard let lowest else { return "已同步" }
            if lowest < 0.12 { return "部分额度紧张" }
            if lowest < 0.30 { return "部分额度偏低" }
            return "额度充裕"
        }()

        return HStack(spacing: 14) {
            Image(systemName: "chart.bar.doc.horizontal.fill")
                .font(.title3.weight(.semibold))
                .foregroundStyle(statusTint)
                .frame(width: 44, height: 44)
                .background(statusTint.opacity(0.14), in: RoundedRectangle(cornerRadius: 13, style: .continuous))

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(statusLabel)
                        .font(.headline)
                        .foregroundStyle(.primary)
                    AGYStatusDot(color: statusTint, size: 6)
                }
                Text("更新于 \(Date(timeIntervalSince1970: limits.fetchedAt).formatted(date: .abbreviated, time: .shortened))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(15)
        .agyCard(cornerRadius: 20)
    }

    private func bucketRow(_ bucket: AGYLimitBucket) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(bucket.title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                Spacer(minLength: 8)
                if let fraction = bucket.remaining_fraction {
                    let clamped = max(0, min(1, fraction))
                    let tint = clamped < 0.12 ? NativeTheme.danger : clamped < 0.30 ? NativeTheme.warning : NativeTheme.accent
                    Text(clamped, format: .percent.precision(.fractionLength(0)))
                        .font(.title3.weight(.bold).monospacedDigit())
                        .foregroundStyle(tint)
                        .contentTransition(.numericText())
                } else {
                    Text("未返回")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }

            if let fraction = bucket.remaining_fraction {
                AGYQuotaMeter(fraction: fraction)
                    .accessibilityLabel("剩余额度")
            }

            if let reset = bucket.reset {
                HStack(spacing: 6) {
                    Image(systemName: "clock.arrow.circlepath")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    if reset > Date() {
                        Text("\(Self.relativeFormatter.localizedString(for: reset, relativeTo: Date()))重置")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                        Text("·")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                    }
                    Text(reset.formatted(date: .abbreviated, time: .shortened))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
    }
}
