import CZstd
import Foundation

/// Decode all frames before parsing, so an incomplete or corrupt archive
/// cannot leave partially imported usage behind.
private enum Zstd {
    static func decode(_ data: Data) -> Data? {
        guard let stream = ZSTD_createDStream() else { return nil }
        defer { ZSTD_freeDStream(stream) }
        var buffer = [UInt8](repeating: 0, count: ZSTD_DStreamOutSize())
        return data.withUnsafeBytes { source in
            var input = ZSTD_inBuffer(src: source.baseAddress, size: source.count, pos: 0)
            var decoded = Data()
            return buffer.withUnsafeMutableBytes { destination in
                while true {
                    var output = ZSTD_outBuffer(dst: destination.baseAddress, size: destination.count, pos: 0)
                    let remaining = ZSTD_decompressStream(stream, &output, &input)
                    guard ZSTD_isError(remaining) == 0 else { return nil }
                    decoded.append(contentsOf: destination.prefix(output.pos))
                    if remaining == 0 && input.pos == input.size { return decoded }
                    if input.pos == input.size && output.pos < output.size { return nil }
                }
            }
        }
    }
}

/// Substring search over raw bytes.
///
/// The session logs are ~1 GiB of UTF-8. Decoding that into `String` and using
/// `String.contains` costs orders of magnitude more than the JSON parsing that
/// follows, because Swift's string comparison is grapheme-aware; `memmem` on
/// the bytes is what makes a full scan take seconds instead of minutes.
enum ByteSearch {
    static func contains(_ haystack: UnsafeRawBufferPointer, _ needle: [UInt8]) -> Bool {
        guard let base = haystack.baseAddress, haystack.count >= needle.count else { return false }
        return needle.withUnsafeBytes { pattern in
            memmem(base, haystack.count, pattern.baseAddress!, needle.count) != nil
        }
    }
}

/// How far back session logs are read. Records older than this are never
/// displayed (the heatmap covers 22 weeks), so files untouched for longer are
/// skipped entirely.
enum LogRetention {
    static let interval: TimeInterval = 180 * 86400
}

/// Incremental reader over `.jsonl` logs and `.jsonl.zst` archives that keeps
/// what each file parsed to.
///
/// A full re-read of every session log is ~2 GiB on an active machine, so each
/// file is remembered by size, modification date and identity together with
/// its parsed output. While the parser still holds a file's state, only the
/// bytes appended since the last pass are handed to it; a file that is new,
/// rewritten, recompressed or first seen since launch is read from the start
/// into a fresh output. With a cache directory the outputs survive a relaunch,
/// so only files that changed meanwhile are read again.
final class LogScanner<Output: Codable> {
    struct FileState: Codable, Equatable {
        var size: Int
        var modified: Date
        var identity: UInt64?
    }

    struct Changes {
        /// Files whose content was read.
        var read = 0
        /// Whether a file was read from the start or disappeared, replacing outputs wholesale.
        var reset = false
    }

    private struct Entry: Codable {
        let path: String
        var state: FileState
        var offset: Int
        var needsRetry = false
        var output: Output
    }

    private let root: URL
    private let cache: URL?
    /// Loaded on the first scan, which runs off the main thread.
    private lazy var entries: [String: Entry] = loadCache()
    /// Files in the order they were first seen, as of the last scan.
    private(set) var paths: [String] = []

    init(root: URL, cache: URL? = nil) {
        self.root = root
        self.cache = cache
    }

    var rootExists: Bool {
        FileManager.default.fileExists(atPath: root.path)
    }

    /// Parsed outputs, in the order of `paths`.
    var outputs: [Output] {
        paths.compactMap { entries[$0]?.output }
    }

    /// Reads what changed since the last scan. `resumable` tells whether the
    /// parser still holds a file's state; `fresh` starts a file over.
    @discardableResult
    func scan(resumable: (String) -> Bool = { _ in true },
              fresh: (String) -> Output,
              handle: (String, inout Output, UnsafeRawBufferPointer) -> Void) -> Changes {
        var changes = Changes()
        let files = currentFiles()
        let seen = Set(files.map(\.path))
        for path in entries.keys where !seen.contains(path) {
            entries[path] = nil
            removeCached(path)
            changes.reset = true
        }
        // Files keep the position they were first seen in, so a later copy never displaces an earlier one.
        let known = Set(paths)
        paths = paths.filter(seen.contains) + files.map(\.path).filter { !known.contains($0) }
        for (path, current) in files {
            let previous = entries[path]
            if let previous, previous.state == current, !previous.needsRetry { continue }
            var entry: Entry
            if let previous, previous.state.identity == current.identity, !path.hasSuffix(".zst"),
               current.size > previous.state.size || current == previous.state, resumable(path) {
                entry = previous
                entry.state = current
            } else {
                entry = Entry(path: path, state: current, offset: 0, output: fresh(path))
                changes.reset = true
            }
            let reading = autoreleasepool {
                read(URL(fileURLWithPath: path), from: entry.offset) { handle(path, &entry.output, $0) }
            }
            entry.offset = reading.offset
            entry.needsRetry = reading.needsRetry
            entries[path] = entry
            save(entry)
            changes.read += 1
        }
        return changes
    }

    private func currentFiles() -> [(path: String, state: FileState)] {
        let keys: [URLResourceKey] = [.fileSizeKey, .contentModificationDateKey, .fileIdentifierKey]
        guard let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: keys,
                                                              options: [.skipsHiddenFiles]) else { return [] }
        let cutoff = Date().addingTimeInterval(-LogRetention.interval)
        var files: [(path: String, state: FileState)] = []
        for case let url as URL in enumerator {
            guard url.pathExtension == "jsonl" || url.lastPathComponent.hasSuffix(".jsonl.zst"),
                  let values = try? url.resourceValues(forKeys: Set(keys)),
                  let size = values.fileSize,
                  let modified = values.contentModificationDate,
                  modified > cutoff
            else { continue }
            files.append((url.path, FileState(size: size, modified: modified, identity: values.fileIdentifier)))
        }
        return files
    }

    // MARK: Cache

    private func loadCache() -> [String: Entry] {
        guard let cache,
              let files = try? FileManager.default.contentsOfDirectory(at: cache, includingPropertiesForKeys: nil)
        else { return [:] }
        let decoder = JSONDecoder()
        var entries: [String: Entry] = [:]
        for file in files where file.pathExtension == "json" {
            // An entry that no longer decodes is simply read again.
            guard let data = try? Data(contentsOf: file),
                  let entry = try? decoder.decode(Entry.self, from: data) else { continue }
            entries[entry.path] = entry
        }
        return entries
    }

    private func save(_ entry: Entry) {
        guard let url = cacheURL(entry.path), let data = try? JSONEncoder().encode(entry) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }

    private func removeCached(_ path: String) {
        guard let url = cacheURL(path) else { return }
        try? FileManager.default.removeItem(at: url)
    }

    /// FNV-1a of the path; the entry records its path, so a collision only costs a reread.
    private func cacheURL(_ path: String) -> URL? {
        guard let cache else { return nil }
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in path.utf8 { hash = (hash ^ UInt64(byte)) &* 0x100000001b3 }
        return cache.appending(path: String(format: "%016llx.json", hash))
    }

    private struct Reading {
        var offset: Int
        var needsRetry = false
    }

    /// Uncompressed logs use a bounded buffer, including when mmap would fall
    /// back to copying the entire file. Only a line spanning chunks is retained.
    private func read(_ url: URL, from offset: Int, handle: (UnsafeRawBufferPointer) -> Void) -> Reading {
        if url.pathExtension == "zst" { return readArchive(url, from: offset, handle: handle) }
        let descriptor = open(url.path, O_RDONLY)
        guard descriptor >= 0 else { return Reading(offset: offset, needsRetry: true) }
        defer { close(descriptor) }
        guard lseek(descriptor, off_t(offset), SEEK_SET) >= 0 else { return Reading(offset: offset, needsRetry: true) }
        var buffer = [UInt8](repeating: 0, count: 256 * 1024)
        var pending = Data()
        var position = offset
        var committed = offset
        while true {
            let count = buffer.withUnsafeMutableBytes { Darwin.read(descriptor, $0.baseAddress, $0.count) }
            if count == 0 { return Reading(offset: committed) }
            if count < 0 {
                if errno == EINTR { continue }
                return Reading(offset: committed, needsRetry: true)
            }
            buffer.withUnsafeBytes { whole in
                let raw = UnsafeRawBufferPointer(rebasing: whole[..<count])
                let base = raw.baseAddress!
                var start = 0
                while start < count, let newline = memchr(base + start, 0x0A, count - start) {
                    let end = UnsafeRawPointer(newline) - base
                    let line = UnsafeRawBufferPointer(start: base + start, count: end - start)
                    autoreleasepool {
                        if !pending.isEmpty {
                            pending.append(contentsOf: line)
                            pending.withUnsafeBytes(handle)
                            pending.removeAll(keepingCapacity: true)
                        } else if !line.isEmpty {
                            handle(line)
                        }
                    }
                    committed = position + end + 1
                    start = end + 1
                }
                if start < count { pending.append(contentsOf: raw[start..<count]) }
            }
            position += count
        }
    }

    /// Validate the entire compressed archive before exposing any of its lines.
    private func readArchive(_ url: URL, from offset: Int, handle: (UnsafeRawBufferPointer) -> Void) -> Reading {
        guard let compressed = try? Data(contentsOf: url, options: .mappedIfSafe)
        else { return Reading(offset: offset, needsRetry: true) }
        guard let data = Zstd.decode(compressed), data.count > offset else { return Reading(offset: offset) }

        var consumed = offset
        data[offset...].withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var lineStart = 0
            while lineStart < raw.count {
                guard let newline = memchr(base + lineStart, 0x0A, raw.count - lineStart) else { break }
                let lineEnd = UnsafeRawPointer(newline) - base
                if lineEnd > lineStart {
                    // Each parsed line produces bridged Foundation objects; drain
                    // them per line or a full scan accumulates them all.
                    autoreleasepool {
                        handle(UnsafeRawBufferPointer(start: base + lineStart, count: lineEnd - lineStart))
                    }
                }
                consumed += lineEnd - lineStart + 1
                lineStart = lineEnd + 1
            }
        }
        return Reading(offset: consumed)
    }
}
