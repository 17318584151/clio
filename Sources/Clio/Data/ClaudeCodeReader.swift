import Foundation

/// Reads `~/.claude/projects/**/*.jsonl`.
///
/// Usage lives on `type: "assistant"` lines under `message.usage`; the cache
/// write is split by TTL under `usage.cache_creation`. Resumed sessions write
/// the same response into more than one file. Like ccusage, deduplication uses
/// message + request identity and prefers the complete, non-sidechain record.
final class ClaudeCodeReader {
    /// One usage line as its file records it; duplicates across files are
    /// resolved when the files are merged.
    private struct Record: Codable {
        let rawKey: String
        /// Message and session, shared by the replays of one response.
        let route: String?
        let isSidechain: Bool
        let timestamp: Date
        let model: String
        let counts: TokenCounts
        let sessionID: String
        /// When the request began, if it can be timed. Sleep is subtracted at merge time.
        let start: Date?
    }

    private struct FileOutput: Codable {
        var records: [Record] = []
        var rejections: [QuotaRejection] = []
    }

    private struct Entry {
        let event: UsageEvent
        let isSidechain: Bool
    }

    private(set) var revision = 0

    private let scanner: LogScanner<FileOutput>
    private var timings: [String: FileTiming] = [:]
    private let sleepHistory: () -> SleepTimeline
    private var sleeps: SleepTimeline?
    private var merged: (events: [String: UsageEvent], rejections: [QuotaRejection]) = ([:], [])
    private var visibleCount = 0

    private final class FileTiming {
        struct Node {
            let parent: String?
            let timestamp: Date
            let isAttachment: Bool
        }
        struct Message {
            let start: Date?
            let hasFirstBlock: Bool
        }
        var nodes: [String: Node] = [:]
        var messages: [String: Message] = [:]

        /// Start of the request a finished assistant line answers.
        func start(_ object: [String: Any], at date: Date) -> Date? {
            let parent = object["parentUuid"] as? String
            if let id = object["uuid"] as? String {
                nodes[id] = Node(
                    parent: parent, timestamp: date,
                    isAttachment: object["type"] as? String == "attachment")
            }
            guard object["type"] as? String == "assistant",
                let message = object["message"] as? [String: Any],
                let id = message["id"] as? String
            else { return nil }
            if messages[id] == nil {
                var cursor = parent
                var start: Date?
                for _ in 0..<32 {
                    guard let key = cursor, let node = nodes[key] else { break }
                    if !node.isAttachment { start = node.timestamp; break }
                    cursor = node.parent
                }
                messages[id] = Message(start: start, hasFirstBlock: (object["apiBlockIndex"] as? Int ?? 0) == 0)
            }
            guard let timing = messages[id], timing.hasFirstBlock,
                message["stop_reason"] as? String != nil
            else { return nil }
            return timing.start
        }
    }

    init(root: URL = Tool.claudeCode.logDirectory, cache: URL? = nil,
         sleepHistory: @escaping () -> SleepTimeline = { SleepHistory.shared.snapshot() }) {
        scanner = LogScanner(root: root, cache: cache)
        self.sleepHistory = sleepHistory
    }

    var isAvailable: Bool { scanner.rootExists }

    /// Keep usage, quota and parent-chain records; unrelated metadata is skipped.
    private static let usageMarker = Array("\"usage\"".utf8)
    private static let quotaMarker = Array("\"quotaLimits\"".utf8)
    private static let chainMarker = Array("\"uuid\"".utf8)

    func refresh() -> (events: [UsageEvent], rejections: [QuotaRejection]) {
        let currentSleeps = sleepHistory()
        var changed = currentSleeps != sleeps
        sleeps = currentSleeps
        let changes = scanner.scan(resumable: { timings[$0] != nil }, fresh: { file in
            timings[file] = FileTiming()
            return FileOutput()
        }) { file, output, line in
            guard
                ByteSearch.contains(line, Self.usageMarker)
                    || ByteSearch.contains(line, Self.quotaMarker)
                    || ByteSearch.contains(line, Self.chainMarker)
            else { return }
            guard let base = line.baseAddress else { return }
            let data = Data(bytes: base, count: line.count)
            guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            else { return }
            if ingest(object, timing: timings[file, default: FileTiming()], into: &output) { changed = true }
        }
        if changes.reset {
            let present = Set(scanner.paths)
            timings = timings.filter { present.contains($0.key) }
        }
        if changed || changes.reset {
            let current = Self.merge(scanner.outputs, sleeps: currentSleeps)
            if current != merged {
                merged = current
                revision += 1
            }
        }
        let cutoff = Date().addingTimeInterval(-LogRetention.interval)
        let events = merged.events.values.filter { $0.timestamp > cutoff }
        let rejections = merged.rejections.filter { $0.timestamp > cutoff }
        if events.count + rejections.count != visibleCount {
            visibleCount = events.count + rejections.count
            revision += 1
        }
        return (events, rejections)
    }

    /// Whether the line added usage or a quota rejection.
    private func ingest(_ object: [String: Any], timing: FileTiming, into output: inout FileOutput) -> Bool {
        guard let stamp = object["timestamp"] as? String,
              let timestamp = ISO8601.date(from: stamp)
        else { return false }
        let start = timing.start(object, at: timestamp)
        var added = false

        if let quota = object["quotaLimits"] as? [String: Any],
           let resets = quota["resetsAt"] as? Double {
            output.rejections.append(QuotaRejection(timestamp: timestamp,
                                                    resetsAt: Date(timeIntervalSince1970: resets),
                                                    kind: quota["rateLimitType"] as? String ?? "unknown"))
            added = true
        }

        guard object["type"] as? String == "assistant",
              let message = object["message"] as? [String: Any],
              let usage = message["usage"] as? [String: Any],
              let input = usage["input_tokens"] as? Int,
              let outputTokens = usage["output_tokens"] as? Int
        else { return added }
        let messageID = message["id"] as? String
        let requestID = object["requestId"] as? String
        let sessionID = object["sessionId"] as? String ?? ""
        let rawKey: String
        if let messageID {
            rawKey = requestID.map { "\(messageID)|\($0)" }
                ?? "message|\(messageID)"
        } else {
            rawKey = requestID.map { "request|\($0)" }
                ?? (object["uuid"] as? String).map { "uuid|\($0)" }
                ?? UUID().uuidString
        }

        let creation = usage["cache_creation"] as? [String: Any]
        let write5m = creation?["ephemeral_5m_input_tokens"] as? Int
        let write1h = creation?["ephemeral_1h_input_tokens"] as? Int
        let writeTotal = usage["cache_creation_input_tokens"] as? Int ?? 0

        var counts = TokenCounts()
        counts.input = input
        counts.output = outputTokens
        counts.cacheRead = usage["cache_read_input_tokens"] as? Int ?? 0
        if creation != nil {
            counts.cacheWrite5m = write5m ?? 0
            counts.cacheWrite1h = write1h ?? 0
        } else {
            // Older logs report only the total; the 5-minute tier is the default.
            counts.cacheWrite5m = writeTotal
        }

        guard counts.total > 0 else { return added }
        output.records.append(Record(rawKey: rawKey, route: messageID.map { "\($0)|\(sessionID)" },
                                     isSidechain: object["isSidechain"] as? Bool ?? false,
                                     timestamp: timestamp, model: message["model"] as? String ?? "unknown",
                                     counts: counts, sessionID: sessionID, start: start))
        return true
    }

    /// Like ccusage, deduplication uses message + request identity and prefers
    /// the complete, non-sidechain record.
    private static func merge(_ outputs: [FileOutput], sleeps: SleepTimeline)
        -> (events: [String: UsageEvent], rejections: [QuotaRejection]) {
        var events: [String: Entry] = [:]
        var exactKeys: [String: String] = [:]
        var replayRoutes: [String: [String]] = [:]
        var sidechainRoutes: [String: [String]] = [:]
        for record in outputs.lazy.flatMap(\.records) {
            let isSidechain = record.isSidechain
            var duration = sleeps.estimatedDuration(from: record.start, to: record.timestamp)
            let route = record.route
            let replayKey = route.flatMap { (isSidechain ? replayRoutes[$0] : sidechainRoutes[$0])?.first { key in
                events[key].map { isSidechain || $0.isSidechain } ?? false
            } }
            let key = exactKeys[record.rawKey] ?? replayKey ?? record.rawKey

            exactKeys[record.rawKey] = key
            if let route, !(replayRoutes[route] ?? []).contains(key) {
                replayRoutes[route, default: []].append(key)
            }
            if let route, (isSidechain || events[key]?.isSidechain == true),
               !(sidechainRoutes[route] ?? []).contains(key) {
                sidechainRoutes[route, default: []].append(key)
            }
            if let existing = events[key] {
                if existing.isSidechain && !isSidechain {
                    if existing.event.counts == record.counts {
                        duration = [duration, existing.event.estimatedDuration].compactMap { $0 }.max()
                    }
                } else {
                    if existing.isSidechain != isSidechain, existing.event.counts != record.counts { continue }
                    if existing.event.counts.total > record.counts.total { continue }
                    if existing.event.counts.total == record.counts.total {
                        guard (duration ?? 0) > (existing.event.estimatedDuration ?? 0) else { continue }
                        var event = existing.event
                        event.estimatedDuration = duration
                        events[key] = Entry(event: event, isSidechain: existing.isSidechain)
                        continue
                    }
                }
            }
            events[key] = Entry(
                event: UsageEvent(timestamp: record.timestamp, model: record.model, counts: record.counts,
                                  dedupeKey: key, sessionID: record.sessionID, estimatedDuration: duration,
                                  source: .claudeCode),
                isSidechain: isSidechain)
        }
        return (events.mapValues(\.event), outputs.flatMap(\.rejections))
    }
}

enum ISO8601 {
    // FormatStyle avoids DateFormatter's per-line overhead during full log scans.
    private static let withFraction = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
    private static let plain = Date.ISO8601FormatStyle()

    static func date(from string: String) -> Date? {
        (try? withFraction.parse(string)) ?? (try? plain.parse(string))
    }
}
