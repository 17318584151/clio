import Foundation

/// Reads active and archived `.jsonl` sessions in `~/.codex`.
///
/// Codex records a `token_count` event per turn; `last_token_usage` is that
/// turn's delta while `total_token_usage` is the session running total, so only
/// the delta is accumulated (or derived from cumulative snapshots when absent).
/// `input_tokens` includes both `cached_input_tokens`
/// and `cache_write_input_tokens`.
///
/// Each rollout file is one thread. `session_meta.session_id` is the
/// conversation it belongs to, and subagent threads repeat their parent's id,
/// so the activity card can count conversations instead of files. The file
/// path is the fallback when a log has no meta line.
///
/// The shape below is the Codex CLI rollout format. Fields are read defensively
/// and a line that doesn't match is skipped rather than failing the scan.
final class CodexReader {
    struct Reading {
        var events: [UsageEvent]
        var quota: RateLimitSnapshot?
    }

    private(set) var revision = 0

    /// One turn's usage as its rollout records it; copies across files are
    /// resolved when the files are merged.
    private struct Record: Codable {
        let key: String
        let timestamp: Date
        let model: String
        let counts: TokenCounts
        let sessionID: String
        let timing: Timing?
    }

    /// Request span; sleep is subtracted at merge time.
    private struct Timing: Codable {
        let start: Date?
        let end: Date
        let quality: TimingQuality
    }

    private struct FileOutput: Codable {
        var records: [Record] = []
        var quota: RateLimitSnapshot?
    }

    /// What a rollout's earlier lines established for the ones that follow.
    private struct Rollout {
        /// Latest model named in the file. Subagent sessions log a different
        /// model alongside their parent, so it is not shared across files.
        var model: String?
        /// Conversation id from `session_meta`.
        var sessionID: String?
        /// Latest `total_token_usage`.
        var total: [String: Int]?
        var timer = RequestTimer()
    }

    private let scanners: [LogScanner<FileOutput>]
    private var rollouts: [String: Rollout] = [:]
    private let sleepHistory: () -> SleepTimeline
    private var sleeps: SleepTimeline?
    private var merged: (events: [String: UsageEvent], quota: RateLimitSnapshot?) = ([:], nil)
    private var visibleCount = 0

    /// Standard response items put their timing fields before the body. Read
    /// that prefix without decoding tool output; other layouts use the full parser.
    private struct ResponseHeader {
        enum Reading {
            case response(ResponseHeader)
            case ignored
        }
        let timestamp: String
        let kind: String
        let role: String?

        private static let bodyFields: Set<String> = [
            "content", "output", "arguments", "input", "summary", "encrypted_content",
        ]

        static func read(_ line: UnsafeRawBufferPointer) -> Reading? {
            guard line.count >= 1024, !ByteSearch.contains(line, modelMarker) else { return nil }
            var end = line.count
            while end > 0, [0x20, 0x09, 0x0D].contains(line[end - 1]) { end -= 1 }
            guard end > 0, line[end - 1] == 0x7D else { return nil }
            var cursor = Cursor(bytes: UnsafeRawBufferPointer(rebasing: line.prefix(1024)))
            guard cursor.consume(0x7B) else { return nil }
            var timestamp: String?
            var type: String?
            while let key = cursor.string(), cursor.consume(0x3A) {
                if key == "payload" {
                    guard cursor.consume(0x7B) else { return nil }
                    if type == "event_msg" {
                        while let field = cursor.string(), cursor.consume(0x3A) {
                            if field == "type", let kind = cursor.string() {
                                return ["token_count", "task_started", "turn_aborted"].contains(kind) ? nil : .ignored
                            }
                            guard cursor.skipScalar(), cursor.consume(0x2C) else { return nil }
                        }
                        return nil
                    }
                    guard type == "response_item", let timestamp,
                        let response = payload(&cursor, timestamp: timestamp)
                    else { return nil }
                    return .response(response)
                }
                switch key {
                case "timestamp":
                    guard let value = cursor.string() else { return nil }
                    timestamp = value
                case "type":
                    guard let value = cursor.string() else { return nil }
                    type = value
                default: guard cursor.skipScalar() else { return nil }
                }
                guard cursor.consume(0x2C) else { return nil }
            }
            return nil
        }

        private static func payload(_ cursor: inout Cursor, timestamp: String) -> ResponseHeader? {
            var kind: String?
            var role: String?
            func header() -> ResponseHeader? {
                guard let kind, kind != "message" || role != nil else { return nil }
                return ResponseHeader(timestamp: timestamp, kind: kind, role: role)
            }
            while let key = cursor.string(), cursor.consume(0x3A) {
                if bodyFields.contains(key) { return header() }
                switch key {
                case "type":
                    guard let value = cursor.string() else { return nil }
                    kind = value
                case "role":
                    guard let value = cursor.string() else { return nil }
                    role = value
                default: guard cursor.skipScalar() else { return nil }
                }
                if cursor.consume(0x7D) { return header() }
                guard cursor.consume(0x2C) else { return nil }
            }
            return nil
        }

        private struct Cursor {
            let bytes: UnsafeRawBufferPointer
            var offset = 0

            mutating func consume(_ byte: UInt8) -> Bool {
                whitespace()
                guard offset < bytes.count, bytes[offset] == byte else { return false }
                offset += 1
                return true
            }

            mutating func string() -> String? {
                guard consume(0x22) else { return nil }
                let start = offset
                while offset < bytes.count {
                    let byte = bytes[offset]
                    if byte == 0x5C || byte < 0x20 { return nil }
                    if byte == 0x22 {
                        let value = String(bytes: bytes[start..<offset], encoding: .utf8)
                        offset += 1
                        return value
                    }
                    offset += 1
                }
                return nil
            }

            mutating func skipScalar() -> Bool {
                whitespace()
                if offset < bytes.count, bytes[offset] == 0x22 { return string() != nil }
                let start = offset
                while offset < bytes.count, ![0x20, 0x09, 0x0A, 0x0D, 0x2C, 0x7D].contains(bytes[offset]) {
                    offset += 1
                }
                guard offset > start else { return false }
                let scalar = String(decoding: bytes[start..<offset], as: UTF8.self)
                return scalar == "null" || scalar == "true" || scalar == "false" || Double(scalar)?.isFinite == true
            }

            private mutating func whitespace() {
                while offset < bytes.count, [0x20, 0x09, 0x0D, 0x0A].contains(bytes[offset]) { offset += 1 }
            }
        }
    }

    private enum TimingQuality: Int, Codable {
        case notification, response, usageRecord
    }

    /// Keep request timing per rollout; tool results mark the next request's start.
    private struct RequestTimer {
        var boundary: Date?
        var start: Date?
        var output: Date?
        var toolOutput: Date?
        var usageRecord: (timestamp: Date, counts: [String: Int])?
        var lastFinish: Date?

        mutating func observe(_ object: [String: Any], payload: [String: Any], at date: Date) {
            switch object["type"] as? String {
            case "turn_context": boundary = date
            case "token_usage_record":
                if let counts = payload["usage"] as? [String: Int] { usageRecord = (date, counts) }
            case "response_item":
                observeResponse(payload["type"] as? String ?? "", role: payload["role"] as? String, at: date)
            case "event_msg":
                if ["task_started", "turn_aborted"].contains(payload["type"] as? String ?? "") {
                    self = RequestTimer(boundary: date, lastFinish: lastFinish)
                }
            default: break
            }
        }

        mutating func observeResponse(_ kind: String, role: String?, at date: Date) {
            if kind.hasSuffix("_output") {
                boundary = date
                if output != nil { toolOutput = date }
            } else if kind == "message", role != "assistant" {
                boundary = date
            } else if kind == "message" || kind == "reasoning" || kind.hasSuffix("_call") {
                // Some clients flush response items just after their token event.
                if start == nil, let lastFinish, date.timeIntervalSince(lastFinish) <= 0.1 { return }
                if start == nil { start = boundary }
                output = date
                toolOutput = nil
            }
        }

        mutating func finish(at date: Date, counts: [String: Int]) -> Timing {
            var end = date
            var quality = TimingQuality.notification
            if let toolOutput, date.timeIntervalSince(toolOutput) <= 0.1, let output {
                end = output
                quality = .response
            }
            if let record = usageRecord,
                ["input_tokens", "cached_input_tokens", "output_tokens"].allSatisfy({
                    (record.counts[$0] ?? 0) == (counts[$0] ?? 0)
                })
            {
                end = record.timestamp
                quality = .usageRecord
            }
            let timing = Timing(start: start ?? boundary, end: end, quality: quality)
            // A delayed usage notification must not displace a newer tool result
            // or the response's actual end as the next request's boundary.
            self = RequestTimer(boundary: max(boundary ?? end, end), lastFinish: date)
            return timing
        }
    }

    init(root: URL = Tool.codex.logDirectory, cache: URL? = nil,
         sleepHistory: @escaping () -> SleepTimeline = { SleepHistory.shared.snapshot() }) {
        scanners = [LogScanner(root: root, cache: cache?.appending(path: "sessions")),
                    LogScanner(root: root.deletingLastPathComponent().appending(path: "archived_sessions"),
                               cache: cache?.appending(path: "archived_sessions"))]
        self.sleepHistory = sleepHistory
    }

    var isAvailable: Bool {
        scanners.contains { $0.rootExists }
    }

    /// `token_count` lines carry usage but no model; the model is named by the
    /// `turn_context` line that opens each turn. `session_meta` is the first
    /// line of a rollout and names the conversation.
    private static let usageMarker = Array("token_count".utf8)
    private static let contextMarker = Array("turn_context".utf8)
    private static let sessionMarker = Array("session_meta".utf8)
    private static let responseMarker = Array("response_item".utf8)
    private static let modelMarker = Array("\"model\"".utf8)
    private static let timingMarkers = ["token_usage_record", "task_started", "turn_aborted"]
        .map { Array($0.utf8) }

    func refresh(now: Date = Date()) -> Reading {
        let currentSleeps = sleepHistory()
        var changed = currentSleeps != sleeps
        sleeps = currentSleeps
        for scanner in scanners {
            let changes = scanner.scan(resumable: { rollouts[$0] != nil }, fresh: { file in
                rollouts[file] = Rollout()
                return FileOutput()
            }) { file, output, line in
                if let reading = ResponseHeader.read(line) {
                    switch reading {
                    case .ignored: return
                    case .response(let header):
                        if let date = ISO8601.date(from: header.timestamp) {
                            rollouts[file, default: Rollout()].timer.observeResponse(header.kind, role: header.role, at: date)
                            return
                        }
                    }
                }
                guard ByteSearch.contains(line, Self.responseMarker)
                        || ByteSearch.contains(line, Self.usageMarker)
                        || ByteSearch.contains(line, Self.contextMarker)
                        || ByteSearch.contains(line, Self.sessionMarker)
                        || Self.timingMarkers.contains(where: { ByteSearch.contains(line, $0) })
                else { return }
                guard let base = line.baseAddress else { return }
                let data = Data(bytes: base, count: line.count)
                guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
                else { return }
                if Self.ingest(object, file: file, rollout: &rollouts[file, default: Rollout()], into: &output) {
                    changed = true
                }
            }
            changed = changed || changes.reset
        }
        if changed {
            let present = Set(scanners.flatMap(\.paths))
            rollouts = rollouts.filter { present.contains($0.key) }
            let current = Self.merge(scanners.flatMap(\.outputs), sleeps: currentSleeps)
            if current.events != merged.events { revision += 1 }
            merged = current
        }
        let cutoff = now.addingTimeInterval(-LogRetention.interval)
        let events = merged.events.values.filter { $0.timestamp > cutoff }
        if events.count != visibleCount {
            visibleCount = events.count
            revision += 1
        }
        return Reading(events: events, quota: merged.quota)
    }

    /// Whether the line added usage or a quota reading.
    private static func ingest(_ object: [String: Any], file: String, rollout: inout Rollout,
                               into output: inout FileOutput) -> Bool {
        let payload = object["payload"] as? [String: Any] ?? [:]
        if let stamp = object["timestamp"] as? String, let date = ISO8601.date(from: stamp) {
            rollout.timer.observe(object, payload: payload, at: date)
        }

        if object["type"] as? String == "session_meta" {
            let id = (payload["session_id"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                ?? (payload["id"] as? String)
            if let id, !id.isEmpty { rollout.sessionID = id }
            return false
        }

        // Any line that names a model updates what later turns are attributed to.
        if let model = payload["model"] as? String, !model.isEmpty {
            rollout.model = model
        }

        guard payload["type"] as? String == "token_count" else { return false }

        let stamp = (object["timestamp"] as? String) ?? ""
        let timestamp = ISO8601.date(from: stamp)
        var added = false
        if let timestamp, let quota = Self.quota(payload["rate_limits"], at: timestamp),
           quota.updatedAt > output.quota?.updatedAt ?? .distantPast {
            output.quota = quota
            added = true
        }
        guard let info = payload["info"] as? [String: Any] else { return added }

        if let model = info["model"] as? String, !model.isEmpty {
            rollout.model = model
        }
        let currentModel = rollout.model ?? "unknown"
        guard let timestamp else { return added }

        let total = info["total_token_usage"] as? [String: Int]
        let previous = rollout.total
        let last: [String: Int]
        if let total, total == previous { return added }
        if let reported = info["last_token_usage"] as? [String: Int] {
            last = reported
        } else if let total {
            // ccusage prefers the latest delta, falling back to nonnegative
            // differences between cumulative snapshots when the delta is absent.
            last = total.reduce(into: [:]) { result, item in
                result[item.key] = max(0, item.value - (previous?[item.key] ?? 0))
            }
        } else {
            return added
        }
        if let total { rollout.total = total }

        let input = last["input_tokens"] ?? 0
        let cached = min(input, last["cached_input_tokens"] ?? 0)
        let written = min(input - cached, last["cache_write_input_tokens"] ?? 0)
        var counts = TokenCounts()
        counts.input = max(0, input - cached - written)
        counts.cacheRead = cached
        counts.cacheWrite5m = written
        counts.output = last["output_tokens"] ?? 0
        if let reported = last["total_tokens"], reported != counts.total {
            counts.reportedTotal = reported
        }

        guard counts.total > 0 else { return added }
        let timing = rollout.timer.finish(at: timestamp, counts: last)
        let key = [
            String(Int64(timestamp.timeIntervalSince1970 * 1000)), currentModel,
            String(counts.input), String(counts.output), String(counts.cacheRead),
            String(counts.cacheWrite), String(last["reasoning_output_tokens"] ?? 0), String(counts.total),
        ].joined(separator: "|")
        output.records.append(Record(key: key, timestamp: timestamp, model: currentModel, counts: counts,
                                     sessionID: rollout.sessionID ?? file, timing: timing))
        return true
    }

    /// The same turn can appear in several files; the copy with the best timing wins.
    private static func merge(_ outputs: [FileOutput], sleeps: SleepTimeline)
        -> (events: [String: UsageEvent], quota: RateLimitSnapshot?) {
        var events: [String: UsageEvent] = [:]
        var qualities: [String: TimingQuality] = [:]
        var quota: RateLimitSnapshot?
        for output in outputs {
            if let latest = output.quota, latest.updatedAt > quota?.updatedAt ?? .distantPast { quota = latest }
            for record in output.records {
                let key = record.key
                let timing = record.timing.flatMap { timing in
                    sleeps.estimatedDuration(from: timing.start, to: timing.end).map { (duration: $0, quality: timing.quality) }
                }
                if var existing = events[key] {
                    guard let timing, existing.estimatedDuration == nil
                        || timing.quality.rawValue > (qualities[key]?.rawValue ?? -1) else { continue }
                    qualities[key] = timing.quality
                    existing.estimatedDuration = timing.duration
                    events[key] = existing
                    continue
                }
                qualities[key] = timing?.quality
                events[key] = UsageEvent(timestamp: record.timestamp, model: record.model, counts: record.counts,
                                         dedupeKey: key, sessionID: record.sessionID,
                                         estimatedDuration: timing?.duration, source: .codex)
            }
        }
        return (events, quota)
    }

    /// A day or longer is weekly; shorter reported windows are five-hour quotas.
    private static func quota(_ value: Any?, at timestamp: Date) -> RateLimitSnapshot? {
        guard let limits = value as? [String: Any] else { return nil }
        var fiveHour: RateLimitWindow?
        var week: RateLimitWindow?
        for key in ["primary", "secondary"] {
            guard let entry = limits[key] as? [String: Any],
                  let window = Self.quotaWindow(entry)
            else { continue }
            let minutes = Self.number(entry["window_minutes"]) ?? 0
            if minutes >= 24 * 60 {
                week = window
            } else if minutes > 0 {
                fiveHour = window
            }
        }
        guard fiveHour != nil || week != nil else { return nil }
        return RateLimitSnapshot(updatedAt: timestamp,
                                 fiveHour: fiveHour,
                                 sevenDay: week,
                                 modelScoped: [])
    }

    private static func quotaWindow(_ entry: [String: Any]) -> RateLimitWindow? {
        guard let percent = number(entry["used_percent"]) else { return nil }
        return RateLimitWindow(usedPercentage: percent, resetsAt: date(entry["resets_at"]))
    }

    private static func number(_ value: Any?) -> Double? {
        if let number = value as? Double { return number }
        if let number = value as? Int { return Double(number) }
        return nil
    }

    private static func date(_ value: Any?) -> Date? {
        if let seconds = value as? Double { return Date(timeIntervalSince1970: seconds) }
        if let seconds = value as? Int { return Date(timeIntervalSince1970: Double(seconds)) }
        if let text = value as? String { return ISO8601.date(from: text) }
        return nil
    }
}
