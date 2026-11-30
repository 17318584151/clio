import Foundation

enum Format {
    static func outputSpeed(_ speed: OutputSpeed) -> String {
        guard let value = speed.tokensPerSecond else { return "—" }
        return String(format: value < 1 ? "%.2g t/s" : "%.0f t/s", value)
    }

    private static let grouped: NumberFormatter = {
        let f = NumberFormatter()
        f.numberStyle = .decimal
        f.groupingSeparator = ","
        return f
    }()

    /// Full count with thousands separators, as on the headline number.
    static func grouped(_ value: Int) -> String {
        grouped.string(from: NSNumber(value: value)) ?? String(value)
    }

    /// Compact form used in the menu bar and existing summary readouts.
    static func compact(_ value: Int, fractionDigits: Int = 2) -> String {
        switch value {
        case 1_000_000...:
            return String(format: "%.*fM", fractionDigits, Double(value) / 1_000_000)
        case 1_000...:
            return String(format: "%.0fK", Double(value) / 1_000)
        default:
            return String(value)
        }
    }

    /// Model-column counts stay within 54pt, promoting units before rounding to 1000.
    /// Keep the shared menu-bar and headline formatting unchanged.
    static func modelTokens(_ value: Int) -> String {
        let units: [(divisor: Double, suffix: String)] = [
            (1e18, "E"), (1e15, "P"), (1e12, "T"), (1e9, "B"), (1e6, "M")
        ]
        for unit in units where Double(value) >= unit.divisor * 0.999995 {
            return String(format: "%.2f%@", Double(value) / unit.divisor, unit.suffix)
        }
        return compact(value)
    }

    /// Compact headline total with the existing unit and precision.
    static func usageHeadline(_ value: Int) -> String {
        let text = compact(value)
        let integer = text.prefix { $0.isNumber }
        guard integer.count > 3 else { return text }
        var digits = Array(integer)
        var index = digits.count - 3
        while index > 0 {
            digits.insert(",", at: index)
            index -= 3
        }
        return String(digits) + text.dropFirst(integer.count)
    }

    /// Compact form with fewer decimals the larger the figure gets, so a
    /// value stays inside the five-column split instead of being elided.
    static func compactNarrow(_ value: Int) -> String {
        switch value {
        case 1_000_000_000...:
            return String(format: "%.0fM", Double(value) / 1_000_000)
        case 100_000_000...:
            return String(format: "%.1fM", Double(value) / 1_000_000)
        default:
            return compact(value)
        }
    }

    /// "1 小时 40 分" — a span, coarse enough to read at a glance.
    static func duration(_ seconds: TimeInterval) -> String {
        let total = Int(seconds.rounded())
        if total >= 86400 {
            let days = total / 86400, hours = (total % 86400) / 3600
            return hours > 0 ? "\(days) 天 \(hours) 小时" : "\(days) 天"
        }
        if total >= 3600 {
            let hours = total / 3600, minutes = (total % 3600) / 60
            return minutes > 0 ? "\(hours) 小时 \(minutes) 分" : "\(hours) 小时"
        }
        return "\(max(1, total / 60)) 分"
    }

    /// "9月8日 23:41" — a date the reader can compare against today at a glance.
    static func stamp(_ date: Date) -> String {
        stampFormatter.string(from: date)
    }

    private static let stampFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_Hans_CN")
        f.dateFormat = "M月d日 HH:mm"
        return f
    }()

    /// "2026年12月15日" — a calendar day without a time.
    static func day(_ date: Date) -> String {
        date.formatted(.dateTime.locale(Locale(identifier: "zh_Hans_CN")).year().month().day())
    }

    static func money(_ value: Double?) -> String {
        guard let value else { return "—" }
        return value >= 100
            ? String(format: "$%.0f", value)
            : String(format: "$%.2f", value)
    }

    static func percent(_ fraction: Double?) -> String {
        guard let fraction else { return "—" }
        return "\(Int((fraction * 100).rounded()))%"
    }

    static func signedPercent(_ change: Double) -> String {
        "\(Int((abs(change) * 100).rounded()))%"
    }

    /// Remaining time until the quota resets; empty when no boundary is reported.
    static func reset(_ date: Date?, now: Date = Date()) -> String {
        guard let date else { return "" }
        let seconds = date.timeIntervalSince(now)
        guard seconds > 0 else { return "已重置" }
        return "\(duration(seconds))后"
    }

    static func clock(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm"
        return formatter.string(from: date)
    }

    /// "14:05:32" today, "11/28 14:05" on other days.
    static func callTime(_ date: Date) -> String {
        (Calendar.current.isDateInToday(date) ? callClock : callStamp).string(from: date)
    }

    private static let callClock = fixedFormatter("HH:mm:ss")
    private static let callStamp = fixedFormatter("M/d HH:mm")

    private static func fixedFormatter(_ format: String) -> DateFormatter {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = format
        return f
    }

    /// "8.4s" or "2m05s" — one request's duration.
    static func callDuration(_ seconds: TimeInterval?) -> String {
        guard let seconds else { return "—" }
        if seconds < 60 { return String(format: "%.1fs", seconds) }
        let total = Int(seconds.rounded())
        return String(format: "%dm%02ds", total / 60, total % 60)
    }

    /// One call's tokens: "1.4K" below 100K, otherwise the compact form.
    static func callTokens(_ value: Int) -> String {
        (1_000..<100_000).contains(value)
            ? String(format: "%.1fK", Double(value) / 1_000)
            : compact(value, fractionDigits: 1)
    }

    static func callSpeed(_ value: Double?) -> String {
        value.map { String(format: "%.0f t/s", $0) } ?? "—"
    }

    /// Per-call spend, which is usually below a cent.
    static func callCost(_ value: Double?) -> String {
        guard let value, value < 1 else { return money(value) }
        return String(format: "$%.3f", value)
    }

    static func quotaTime(_ date: Date) -> String {
        Calendar.current.isDateInToday(date) ? clock(date) : stamp(date)
    }
}
