import SwiftUI

struct AccountQuotaCard: View {
    let accounts: [AccountQuota]
    let queryingAccountIDs: Set<String>
    let orca: OrcaAccounts?
    var subscriptionStarts: [String: Date] = [:]
    var switchingAccountID: String? = nil
    var switchErrors: [String: String] = [:]
    var onSwitch: (QuotaAccount) -> Void = { _ in }
    @Environment(\.theme) private var theme

    /// Every row has the same height, so the list's height follows its count.
    static let rowHeight: CGFloat = 36
    static let meterWidth: CGFloat = 54
    private static let rowGap: CGFloat = 15
    static let highlightOverhang: CGFloat = 5
    static let highlightHorizontalOverhang: CGFloat = 6

    var body: some View {
        Card(spacing: 7) {
            // The window names head their columns once instead of repeating in every row.
            HStack(spacing: 10) {
                CardTitle(text: "账号额度")
                    .help(latestUpdate.map { "最近一份额度数据获取于 \(Format.stamp($0))；各账号的更新时间见下方" } ?? "暂无额度数据")
                Spacer()
                ForEach(["5 小时", "本周"], id: \.self) { title in
                    Text(title)
                        .frame(width: Self.meterWidth, alignment: .trailing)
                }
            }
            .font(.system(size: 10, weight: .medium))
            .foregroundStyle(theme.textSecondary)
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(Array(accounts.enumerated()), id: \.element.id) { index, reading in
                        if index > 0 {
                            // Drawn rather than a system divider, which all but vanishes on glass.
                            Rectangle().fill(theme.textPrimary.opacity(0.12)).frame(height: 1)
                                .padding(.vertical, (Self.rowGap - 1) / 2)
                        }
                        let isActive = orca?.active.contains(reading.id) == true
                        AccountQuotaRow(reading: reading, isQuerying: queryingAccountIDs.contains(reading.id),
                                        isOrca: isActive,
                                        subscriptionStart: subscriptionStarts[reading.id],
                                        canSwitch: !isActive && orca?.targets[reading.id] != nil,
                                        isSwitching: switchingAccountID == reading.id,
                                        switchError: switchErrors[reading.id]) { onSwitch(reading.account) }
                    }
                }
                // Room for the hover highlight on all sides so the scroll view doesn't clip it.
                .padding(.horizontal, Self.highlightHorizontalOverhang)
                .padding(.vertical, Self.highlightOverhang)
            }
            .padding(.horizontal, -Self.highlightHorizontalOverhang)
            // Six accounts fit without scrolling.
            .frame(height: Self.listHeight(rows: min(accounts.count, 6)))
        }
        .font(.system(size: 11))
    }

    private var latestUpdate: Date? {
        accounts.compactMap { $0.quota?.updatedAt }.max()
    }

    private static func listHeight(rows: Int) -> CGFloat {
        CGFloat(rows) * rowHeight + CGFloat(max(0, rows - 1)) * rowGap + highlightOverhang * 2
    }
}

/// Every account keeps the same shape, known or not, so the columns line up.
private struct AccountQuotaRow: View {
    let reading: AccountQuota
    let isQuerying: Bool
    let isOrca: Bool
    let subscriptionStart: Date?
    let canSwitch: Bool
    let isSwitching: Bool
    let switchError: String?
    let onSwitch: () -> Void
    @State private var isHovering = false
    @Environment(\.theme) private var theme

    var body: some View {
        HStack(spacing: 10) {
            let brand = reading.account.tool.brandColor ?? theme.textPrimary
            BrandIcon(tool: reading.account.tool, size: 13, color: brand)
                .frame(width: 22, height: 22)
                .background(brand.opacity(0.1), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .padding(.trailing, -2)
            VStack(alignment: .leading, spacing: 5) {
                Text(reading.account.name)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(theme.textPrimary)
                    .lineLimit(1).truncationMode(.middle)
                meta.frame(height: 14)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            meter(\.fiveHour)
            meter(\.sevenDay)
        }
        .frame(height: AccountQuotaCard.rowHeight)
        .contentShape(Rectangle())
        .background {
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(theme.textPrimary.opacity(canSwitch && isHovering ? 0.05 : 0))
                .padding(.horizontal, -AccountQuotaCard.highlightHorizontalOverhang)
                .padding(.vertical, -AccountQuotaCard.highlightOverhang)
        }
        .onHover { isHovering = $0 }
        .help(details)
        .contextMenu {
            if canSwitch { Button("在 Orca 中使用此账号", action: onSwitch) }
        }
    }

    /// The account's state leads the line: "正在使用" on the one Orca runs, and the
    /// switch button over the line while another is hovered, so nothing shifts.
    private var meta: some View {
        let showsSwitch = canSwitch && isHovering && !isSwitching
        return ZStack(alignment: .leading) {
            HStack(spacing: 4) {
                if isOrca { tag("正在使用", color: theme.accent) }
                if let renewal { renewalBadge(days: Subscription.daysLeft(until: renewal, now: Date())) }
                status
            }
            .opacity(showsSwitch ? 0 : 1)
            if canSwitch {
                Button(action: onSwitch) {
                    Text("切换到此账号")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(theme.accent)
                        .padding(.horizontal, 5)
                        .frame(height: 14)
                        .background(theme.accent.opacity(0.12), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .opacity(showsSwitch ? 1 : 0)
                .allowsHitTesting(showsSwitch)
                .help("让 Orca 之后启动的 \(reading.account.tool.displayName) 使用此账号，已运行的会话不受影响")
                .accessibilityLabel("在 Orca 中使用 \(reading.account.name)")
            }
        }
    }

    /// When the reading was taken, or a spinner while it or a switch is under way.
    private var status: some View {
        ZStack(alignment: .leading) {
            Group {
                if switchError != nil {
                    Text("切换失败").foregroundStyle(theme.danger)
                } else if let quota = reading.quota {
                    HStack(spacing: 2) {
                        Image(systemName: "clock").font(.system(size: 8))
                        Text(Self.updateTime(quota.updatedAt))
                    }
                } else {
                    Text(reading.status)
                }
            }
            .font(.system(size: 9)).monospacedDigit()
            .foregroundStyle(theme.textSecondary)
            .lineLimit(1)
            .opacity(isQuerying || isSwitching ? 0 : 1)
            if isQuerying || isSwitching {
                ProgressView().controlSize(.mini).scaleEffect(0.8)
            }
        }
    }

    /// Today's time alone, yesterday by name, older readings by day; the tooltip has the full stamp.
    private static func updateTime(_ date: Date) -> String {
        let calendar = Calendar.current
        if calendar.isDateInToday(date) { return Format.clock(date) }
        if calendar.isDateInYesterday(date) { return "昨天 \(Format.clock(date))" }
        return date.formatted(.dateTime.locale(Locale(identifier: "zh_Hans_CN")).month().day())
    }

    private var renewal: Date? {
        subscriptionStart.map { Subscription.nextRenewal(start: $0, after: Date()) }
    }

    /// Days until the plan renews; it warms up as the day nears.
    private func renewalBadge(days: Int) -> some View {
        let color = days <= 3 ? theme.danger : days <= 7 ? theme.warning : theme.textSecondary
        return HStack(spacing: 2) {
            Image(systemName: "calendar").font(.system(size: 8, weight: .semibold))
            Text(days == 0 ? "今天" : "\(days)天").monospacedDigit()
        }
        .font(.system(size: 9, weight: .semibold))
        .foregroundStyle(color)
        .padding(.horizontal, 5)
        .padding(.vertical, 1)
        .background(color.opacity(days <= 7 ? 0.14 : 0.1), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
        .fixedSize()
    }

    private func tag(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.system(size: 9, weight: .semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(color.opacity(0.14), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
            .fixedSize()
    }

    private var details: String {
        var lines = [reading.account.tool.displayName, reading.account.name, reading.status]
        if isOrca { lines.append("Orca 当前使用此账号启动 \(reading.account.tool.displayName)") }
        if let subscriptionStart, let renewal {
            lines.append("开通于 \(Format.day(subscriptionStart))，\(Format.day(renewal)) 到期")
        }
        if let switchError { lines.append("切换失败：\(switchError)") }
        if let quota = reading.quota { lines.append("数据获取于 \(Format.stamp(quota.updatedAt))") }
        else if reading.account.tool != .codex {
            lines.append("在设置中接入状态栏后，运行 \(reading.account.tool == .antigravity ? "agy" : "Claude Code") 即可更新")
        }
        let now = Date()
        for (title, window) in [("5 小时", \RateLimitSnapshot.fiveHour), ("本周", \.sevenDay)] {
            if let reset = reading.resetDate(window, now: now), reset > now {
                lines.append("\(title)重置于 \(Format.stamp(reset))")
            }
        }
        if let count = reading.remainingResets { lines.append("剩余重置次数 \(count) 次") }
        lines.append(reading.account.directory.path)
        return lines.joined(separator: "\n")
    }

    /// One window's column: the used share, its bar, and the time left until it resets.
    private func meter(_ window: KeyPath<RateLimitSnapshot, RateLimitWindow?>) -> some View {
        let now = Date()
        let reset = reading.resetDate(window, now: now)
        let used = reading.fraction(window)
        let color = theme.quotaColor(used)
        return VStack(alignment: .trailing, spacing: 4) {
            Text(used.map(Format.percent) ?? "—")
                .font(.system(size: 12, weight: .semibold)).monospacedDigit()
                // Colour stays on the bar; the figure takes it only as a warning.
                .foregroundStyle(used == nil ? theme.textTertiary : Theme.isQuotaWarning(used) ? color : theme.textPrimary)
                .frame(height: 15)
            GeometryReader { geometry in
                Capsule().fill(theme.track)
                    .overlay(alignment: .leading) {
                        Capsule()
                            .fill(color)
                            .frame(width: used.map { $0 > 0 ? max(3, geometry.size.width * $0) : 0 } ?? 0)
                    }
            }
            .frame(height: 3)
            Text(Self.resetLabel(for: window, reset: reset, used: used, now: now))
                .foregroundStyle(theme.textSecondary)
                .font(.system(size: 9)).monospacedDigit()
                .lineLimit(1).minimumScaleFactor(0.8)
        }
        .frame(width: AccountQuotaCard.meterWidth)
    }

    private static func resetLabel(for window: KeyPath<RateLimitSnapshot, RateLimitWindow?>,
                                   reset: Date?, used: Double?, now: Date) -> String {
        if let reset, reset > now { return Format.duration(reset.timeIntervalSince(now)) }
        if used != nil { return window == \.fiveHour ? "5小时后更新" : "7天后更新" }
        return reset != nil ? "待更新" : "未知"
    }
}

@MainActor
extension AccountQuota {
    /// The used share of one window as shown in the card and the menu bar.
    func fraction(_ window: KeyPath<RateLimitSnapshot, RateLimitWindow?>) -> Double? {
        displayedFraction(window, codexQueryInterval: Preferences.shared.codexQuotaInterval)
    }
}
