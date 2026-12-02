import SwiftUI

/// The quota block: for each account, two rolling windows and an optional
/// per-model allowance beneath the account's name and plan.
///
/// A Codex window without reported utilisation displays an unknown value.
/// Claude Code windows can display local token totals until utilisation is reported.
struct SubscriptionCard: View {
    @Environment(\.theme) private var theme
    var snapshots: [ToolSnapshot]

    var body: some View {
        Card {
            ForEach(Array(snapshots.enumerated()), id: \.element.tool) { index, snapshot in
                if index > 0 {
                    // A hairline that takes up a whole point, as in the usage card.
                    Rectangle()
                        .fill(theme.separator)
                        .frame(height: 0.5)
                        .frame(height: 1)
                }
                HStack(spacing: 7) {
                    BrandIcon(tool: snapshot.tool, size: 14,
                              color: snapshot.tool.brandColor ?? theme.textPrimary)
                    Text(snapshot.tool.displayName)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(theme.textPrimary)
                    Spacer()
                    if let plan = snapshot.plan, !plan.isEmpty {
                        PlanBadge(text: plan)
                    }
                }
                .frame(height: 22)
                if let fiveHour = snapshot.fiveHour {
                    QuotaRow(window: fiveHour, showsTokensWhenUnknown: snapshot.tool == .claudeCode)
                }
                QuotaRow(window: snapshot.week, showsTokensWhenUnknown: snapshot.tool == .claudeCode)
                if let modelQuota = snapshot.modelQuota {
                    QuotaRow(window: modelQuota)
                }
                if snapshot.tool == .codex {
                    HStack {
                        Text("剩余重置次数")
                        Spacer()
                        Text(snapshot.remainingResets.map { "\($0) 次" } ?? "未知")
                            .monospacedDigit()
                    }
                    .font(.system(size: 11))
                    .foregroundStyle(theme.textSecondary)
                    .frame(height: 17)
                }
            }
        }
    }
}

private struct QuotaRow: View {
    @Environment(\.theme) private var theme
    @Environment(\.panelIsOpen) private var panelIsOpen
    var window: QuotaWindow
    var showsTokensWhenUnknown = true

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline, spacing: 0) {
                Text("\(window.title)已用")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(theme.textPrimary)
                Spacer(minLength: 8)
                HStack(spacing: 4) {
                    Text(window.fraction.map(Format.percent)
                         ?? (showsTokensWhenUnknown ? Format.compact(window.used) : "未知"))
                        .font(.system(size: 12, weight: .semibold))
                        .monospacedDigit()
                        .foregroundStyle(Theme.quotaPercent(window.fraction).flatMap { $0 > 0 ? theme.quotaColor(percent: $0) : nil } ?? theme.textPrimary)
                    Text(Format.reset(window.resetsAt))
                        .font(.system(size: 11))
                        .monospacedDigit()
                        .foregroundStyle(theme.textSecondary)
                }
                .fixedSize()
            }
            .frame(height: 17)

            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(theme.track)
                    if let fraction = window.fraction {
                        Capsule()
                            .fill(theme.quotaColor(fraction))
                            .frame(width: panelIsOpen && fraction > 0 ? max(3, geo.size.width * fraction) : 0)
                    }
                }
            }
            .frame(height: 6)
            .opacity(window.fraction == nil ? 0 : 1)
            .frame(height: window.fraction == nil ? 0 : 6)
        }
    }
}
