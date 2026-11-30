import Foundation

/// The CLI a usage record came from.
enum Tool: String, CaseIterable, Codable, Identifiable {
    case claudeCode
    case codex
    case antigravity

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .claudeCode: return "Claude Code"
        case .codex: return "Codex"
        case .antigravity: return "Antigravity"
        }
    }

    /// Directory scanned for session logs, shown in Settings.
    var logDirectory: URL {
        let home = FileManager.default.homeDirectoryForCurrentUser
        switch self {
        case .claudeCode: return home.appending(path: ".claude/projects")
        case .codex: return home.appending(path: ".codex/sessions")
        case .antigravity: return home.appending(path: ".gemini/antigravity-cli/conversations")
        }
    }

    var logDirectoryDisplay: String {
        switch self {
        case .claudeCode: return "~/.claude/projects"
        case .codex: return "~/.codex/sessions"
        case .antigravity: return "~/.gemini/antigravity{-cli,}/conversations"
        }
    }
}

/// Model family is independent of the log reader that supplied the event.
enum ModelCategory: String, CaseIterable, Codable, Identifiable {
    case claudeCode, codex, gemini, other

    var id: String { rawValue }
    var displayName: String {
        switch self {
        case .claudeCode: return "Claude"
        case .codex: return "Codex"
        case .gemini: return "Gemini"
        case .other: return "其他"
        }
    }

    init(model: String) {
        let normalized = model.lowercased()
        if normalized == "codex-auto-review" { self = .codex; return }
        let words = normalized.split { !$0.isLetter && !$0.isNumber }
        if words.contains("claude") { self = .claudeCode }
        else if words.contains(where: { $0 == "gpt" || ($0.hasPrefix("gpt") && $0.dropFirst(3).first?.isNumber == true) }) { self = .codex }
        else if words.contains("gemini") { self = .gemini }
        else { self = .other }
    }

    init(legacyTool: Tool) {
        switch legacyTool {
        case .claudeCode: self = .claudeCode
        case .codex: self = .codex
        case .antigravity: self = .gemini
        }
    }
}

struct CategoryUsage {
    let tool: ModelCategory
    var usage: UsageSummary
}

enum UsageScope: String, CaseIterable {
    case combined
    case claudeCode
    case codex
    case gemini
    case other

    var next: UsageScope {
        switch self {
        case .combined: return .claudeCode
        case .claudeCode: return .codex
        case .codex: return .gemini
        case .gemini: return .other
        case .other: return .combined
        }
    }

    var tool: Tool? {
        switch self {
        case .combined: return nil
        case .claudeCode: return .claudeCode
        case .codex: return .codex
        case .gemini: return .antigravity
        case .other: return nil
        }
    }

    var category: ModelCategory? {
        self == .combined ? nil : ModelCategory(rawValue: rawValue)
    }

    var title: String {
        switch self {
        case .combined: return "合并"
        case .claudeCode: return "Claude"
        case .codex: return "Codex"
        case .gemini: return "Gemini"
        case .other: return "其他"
        }
    }
}

/// Token counts for one assistant response. Cache writes are split by TTL
/// because the two tiers are priced differently (1.25x vs 2x base input).
struct TokenCounts: Codable, Equatable {
    var input = 0
    var output = 0
    var cacheRead = 0
    var cacheWrite5m = 0
    var cacheWrite1h = 0
    /// Codex's reported total can differ from its available token breakdown.
    var reportedTotal: Int?

    var total: Int { reportedTotal ?? (input + output + cacheRead + cacheWrite5m + cacheWrite1h) }
    var cacheWrite: Int { cacheWrite5m + cacheWrite1h }

    static func + (a: TokenCounts, b: TokenCounts) -> TokenCounts {
        TokenCounts(input: a.input + b.input,
                    output: a.output + b.output,
                    cacheRead: a.cacheRead + b.cacheRead,
                    cacheWrite5m: a.cacheWrite5m + b.cacheWrite5m,
                    cacheWrite1h: a.cacheWrite1h + b.cacheWrite1h,
                    reportedTotal: a.reportedTotal != nil || b.reportedTotal != nil ? a.total + b.total : nil)
    }

    static func += (a: inout TokenCounts, b: TokenCounts) { a = a + b }
}

/// One assistant response read from a session log.
struct UsageEvent: Equatable {
    let timestamp: Date
    let model: String
    let counts: TokenCounts
    /// Identity used to drop the duplicates that resumed sessions write into
    /// more than one log file.
    let dedupeKey: String
    /// The session the response belongs to. Empty for sources that do not
    /// record one, which then count as a single session.
    var sessionID: String = ""
    /// Request duration inferred from log timestamps, including first-token wait.
    var estimatedDuration: TimeInterval? = nil
    var source: Tool? = nil

    var modelKey: String { ModelNaming.key(for: model, source: source) }
    var category: ModelCategory {
        source == .codex && model == "unknown" ? .codex : ModelCategory(model: modelKey)
    }
}

/// Duration-weighted output speed from sufficiently long, timed responses.
struct OutputSpeed {
    var outputTokens = 0
    var duration: TimeInterval = 0
    var samples = 0

    var tokensPerSecond: Double? {
        duration > 0 ? Double(outputTokens) / duration : nil
    }

    mutating func include(_ event: UsageEvent) {
        guard event.counts.output >= 200, let seconds = event.estimatedDuration,
            seconds >= 1, seconds <= 3600
        else { return }
        outputTokens += event.counts.output
        duration += seconds
        samples += 1
    }

    static func + (lhs: OutputSpeed, rhs: OutputSpeed) -> OutputSpeed {
        OutputSpeed(
            outputTokens: lhs.outputTokens + rhs.outputTokens,
            duration: lhs.duration + rhs.duration,
            samples: lhs.samples + rhs.samples)
    }

    static func estimatedDuration(from start: Date?, to end: Date) -> TimeInterval? {
        guard let start else { return nil }
        let seconds = end.timeIntervalSince(start)
        return (0.1...3600).contains(seconds) ? seconds : nil
    }
}

/// The two summary cards above the heat map.
struct ActivitySummary {
    let activeHours: Double
    let previousActiveHours: Double
    let requests: Int
    let sessions: Int
    /// Recent days, oldest first, behind the two sparklines.
    let activeTrend: [Double]
    let requestTrend: [Double]

    static let empty = ActivitySummary(activeHours: 0, previousActiveHours: 0, requests: 0,
                                       sessions: 0, activeTrend: [], requestTrend: [])
}

/// A rate-limit rejection recorded in the log. Claude Code only writes these
/// when a request was actually turned away, so `resetsAt` is the one piece of
/// real quota information available locally.
struct QuotaRejection: Codable, Equatable {
    let timestamp: Date
    let resetsAt: Date
    let kind: String
}

/// What one bar in the usage chart covers.
struct Bucket: Identifiable {
    let id: Int
    let label: String
    let byTool: [ModelCategory: Int]

    var tokens: Int { byTool.values.reduce(0, +) }
}

enum Granularity: String, CaseIterable, Identifiable {
    case day, week, month, recentWeek, recentMonth, custom

    var id: String { rawValue }

    var title: String {
        switch self {
        case .day: return "今日"
        case .week: return "本周"
        case .month: return "本月"
        case .recentWeek: return "近7天"
        case .recentMonth: return "近30天"
        case .custom: return "自定义"
        }
    }
}

struct ModelUsage: Identifiable {
    let model: String
    let displayName: String
    let tokens: Int
    let cost: Double?
    var outputSpeed = OutputSpeed()

    var sources: [ModelSourceUsage] = []
    var hasUnpricedUsage = false
    /// The period's latest responses, newest first.
    var recentCalls: [ModelCall] = []

    var id: String { model }
}

/// One response in a model's recent-call list.
struct ModelCall: Identifiable {
    static let limit = 100

    let timestamp: Date
    let source: Tool?
    let counts: TokenCounts
    let cost: Double?
    let duration: TimeInterval?
    private let dedupeKey: String

    var id: String { "\(source?.rawValue ?? "")|\(dedupeKey)" }

    /// Output tokens per second over the whole request, first-token wait included.
    var outputSpeed: Double? {
        duration.map { Double(counts.output) / $0 }
    }

    init(_ event: UsageEvent, prices: PriceTable) {
        timestamp = event.timestamp
        source = event.source
        counts = event.counts
        cost = prices.cost(event.counts, model: event.model)
        duration = event.estimatedDuration
        dedupeKey = event.dedupeKey
    }

    /// The newest `limit` calls of `calls`, newest first.
    static func latest(_ calls: [ModelCall]) -> [ModelCall] {
        Array(calls.sorted { $0.timestamp > $1.timestamp }.prefix(limit))
    }
}

struct ModelSourceUsage {
    let tool: Tool?
    let model: String
    var tokens: Int
    var cost: Double?
    var outputSpeed: OutputSpeed
}

/// A rolling quota window.
///
/// `fraction` is the real utilisation Claude Code reports through its status
/// line, or zero after a reported reset with no new local usage. When the
/// percentage is unavailable, the row shows the tokens observed locally.
/// The allowance behind the percentage is never a fixed token count — windows
/// that hit the limit in the logs range from 53M to 206M tokens — so it is never inferred.
struct QuotaWindow {
    let title: String
    let used: Int
    let fraction: Double?
    let resetsAt: Date?
}

/// Token usage over the selectable periods.
struct UsageSummary {
    let totals: [Granularity: TokenCounts]
    /// Tokens in the preceding period of the same length.
    let previousTotals: [Granularity: Int]
    /// Known estimated subtotal per period; absent when no included usage can be priced.
    let costs: [Granularity: Double]
    let buckets: [Granularity: [Bucket]]
    let models: [Granularity: [ModelUsage]]
    let dailyTokens: [Date: Int]
    let activity: ActivitySummary

    /// Periods whose daily ledger totals exceed the available log details.
    var unavailableDetails: Set<Granularity> = []
    var rangeSource: UsageRangeSource? = nil
    var outputSpeeds: [Granularity: OutputSpeed] = [:]
    var partialCosts: Set<Granularity> = []

    /// Change against the preceding period of the same length.
    func tokenTrend(_ granularity: Granularity) -> Double {
        let old = Double(previousTotals[granularity] ?? 0)
        guard old > 0 else { return 0 }
        return (Double(totals[granularity]?.total ?? 0) - old) / old
    }

    static let empty = UsageSummary(totals: [:], previousTotals: [:], costs: [:], buckets: [:],
                                    models: [:], dailyTokens: [:], activity: .empty)
}

/// Everything one tool's screen needs.
struct ToolSnapshot {
    let tool: Tool
    let plan: String?
    let fiveHour: QuotaWindow?
    let week: QuotaWindow
    /// A per-model allowance shown beneath the two windows, when configured.
    let modelQuota: QuotaWindow?
    var usage: UsageSummary
    let updatedAt: Date
    /// Available manual resets; nil when the account did not report a count.
    var remainingResets: Int? = nil
}

struct Dashboard {
    let snapshots: [ToolSnapshot]
    /// Every tool's usage added together.
    let combined: UsageSummary
    let updatedAt: Date

    var categories: [CategoryUsage] = []
    var usageParts: [CategoryUsage] {
        categories.isEmpty ? snapshots.map { CategoryUsage(tool: ModelCategory(legacyTool: $0.tool), usage: $0.usage) } : categories
    }

    var isEmpty: Bool { snapshots.isEmpty && categories.isEmpty }

    func snapshot(for tool: Tool) -> ToolSnapshot? {
        snapshots.first { $0.tool == tool }
    }
}

/// Raw records retained for the custom period; daily totals remain the ledger's only history.
struct UsageRangeSource {
    let tool: ModelCategory
    let events: [UsageEvent]
    let prices: PriceTable
    let ledger: UsageLedger?
}

/// Inclusive local calendar dates. The exclusive boundary is the following midnight.
struct UsageDateRange: Equatable {
    let start: Date
    let end: Date

    init(start: Date, end: Date, today: Date = Date(), calendar: Calendar = .current) {
        let last = calendar.startOfDay(for: today)
        let a = min(calendar.startOfDay(for: start), last)
        let b = min(calendar.startOfDay(for: end), last)
        self.start = min(a, b)
        self.end = max(a, b)
    }

    var isSingleDay: Bool { start == end }

    func interval(calendar: Calendar = .current) -> Range<Date> {
        start..<calendar.date(byAdding: .day, value: 1, to: end)!
    }

    func dayCount(calendar: Calendar = .current) -> Int {
        (calendar.dateComponents([.day], from: start, to: end).day ?? 0) + 1
    }

    func title(calendar: Calendar = .current) -> String {
        let first = Self.dayKey(start, calendar: calendar).replacingOccurrences(of: "-", with: "/")
        let last = Self.dayKey(end, calendar: calendar).replacingOccurrences(of: "-", with: "/")
        return isSingleDay ? first : "\(first) – \(last)"
    }

    func storedDays(calendar: Calendar = .current) -> [String] {
        [Self.dayKey(start, calendar: calendar), Self.dayKey(end, calendar: calendar)]
    }

    init?(storedDays: [String], today: Date = Date(), calendar: Calendar = .current) {
        guard storedDays.count == 2,
              let start = Self.date(storedDays[0], calendar: calendar),
              let end = Self.date(storedDays[1], calendar: calendar) else { return nil }
        self.init(start: start, end: end, today: today, calendar: calendar)
    }

    static func recent(_ days: Int, today: Date = Date(), calendar: Calendar = .current) -> Self {
        let end = calendar.startOfDay(for: today)
        return Self(start: calendar.date(byAdding: .day, value: 1 - days, to: end)!, end: end,
                    today: today, calendar: calendar)
    }

    private static func dayKey(_ date: Date, calendar: Calendar = .current) -> String {
        let c = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }

    private static func date(_ key: String, calendar: Calendar) -> Date? {
        let parts = key.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3,
              let date = calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2])),
              dayKey(date, calendar: calendar) == key else { return nil }
        return date
    }
}

/// A completed range starts again on the next click; the first click also permits a single day.
struct UsageDateSelection {
    private(set) var start: Date?
    private(set) var end: Date?

    init(range: UsageDateRange? = nil) {
        start = range?.start
        end = range?.end
    }

    mutating func select(_ date: Date, today: Date = Date(), calendar: Calendar = .current) {
        let day = calendar.startOfDay(for: date)
        guard day <= calendar.startOfDay(for: today) else { return }
        if let first = start, end == nil {
            start = min(first, day)
            end = max(first, day)
        } else {
            start = day
            end = nil
        }
    }

    func range(today: Date = Date(), calendar: Calendar = .current) -> UsageDateRange? {
        start.map { UsageDateRange(start: $0, end: end ?? $0, today: today, calendar: calendar) }
    }
}

struct CostTotal {
    let value: Double?
    let isPartial: Bool

    init(_ values: [Double?], hasUnpricedUsage: Bool = false) {
        let known = values.compactMap { $0 }
        value = values.isEmpty ? 0 : known.isEmpty ? nil : known.reduce(0, +)
        isPartial = hasUnpricedUsage || known.count != values.count
    }
}
