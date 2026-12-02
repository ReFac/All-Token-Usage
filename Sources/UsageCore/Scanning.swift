import CZstd
import CoreFoundation
import Foundation

typealias JSONObject = [String: Any]

enum JSONFields {
    static func integer(_ value: Any?) -> Int64? {
        if let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() {
            return Int64(number.stringValue)
        }
        if let string = value as? String { return Int64(string) }
        return nil
    }

    static func date(_ value: Any?) -> Date? {
        if let string = value as? String {
            if let parsed = try? Date(string, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)) {
                return parsed
            }
            if let parsed = try? Date(string, strategy: .iso8601) { return parsed }
        }
        if let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(), number.doubleValue.isFinite {
            let seconds = number.doubleValue
            return Date(timeIntervalSince1970: abs(seconds) > 100_000_000_000 ? seconds / 1000 : seconds)
        }
        return nil
    }

    static func object(_ data: Data) throws -> JSONObject {
        guard let result = try JSONSerialization.jsonObject(with: data) as? JSONObject else {
            throw UsageError.invalidData("需要 JSON 对象")
        }
        return result
    }
}

enum JSONLines {
    static func read(
        _ url: URL, acceptsPrefix: ((Data) -> Bool)? = nil, visit: (JSONObject) throws -> Void
    ) throws {
        var pending = Data()
        var skippingLine = false

        func consume(_ fragment: Data, endsLine: Bool) throws {
            if pending.isEmpty && !skippingLine, let acceptsPrefix {
                skippingLine = !acceptsPrefix(fragment.prefix(256))
            }
            if !skippingLine {
                if endsLine {
                    try autoreleasepool {
                        let line: Data
                        if pending.isEmpty {
                            line = fragment
                        } else {
                            pending.append(fragment)
                            line = pending
                            pending = Data()
                        }
                        if let object = try? JSONFields.object(line) { try visit(object) }
                    }
                } else {
                    pending.append(fragment)
                }
            }
            if endsLine { skippingLine = false }
        }

        func consumeBlock(_ block: Data) throws {
            try block.withUnsafeBytes { buffer in
                guard let base = buffer.baseAddress else { return }
                var cursor = 0
                while cursor < buffer.count {
                    let next = memchr(base + cursor, 10, buffer.count - cursor)
                    let end = next.map { base.distance(to: $0) } ?? buffer.count
                    try consume(block[(block.startIndex + cursor)..<(block.startIndex + end)], endsLine: next != nil)
                    cursor = end + 1
                }
            }
        }

        if url.pathExtension == "zst" {
            try readCompressed(url, consumeBlock)
        } else {
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            while try autoreleasepool(invoking: {
                guard let block = try handle.read(upToCount: 256 * 1024), !block.isEmpty else { return false }
                try consumeBlock(block)
                return true
            }) {}
        }

        if !pending.isEmpty { try consume(Data(), endsLine: true) }
    }

    private static func readCompressed(_ url: URL, _ consume: (Data) throws -> Void) throws {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        guard let decoder = ZSTD_createDStream() else { throw UsageError.invalidData("Unable to open Zstandard log.") }
        defer { ZSTD_freeDStream(decoder) }
        guard ZSTD_isError(ZSTD_initDStream(decoder)) == 0 else {
            throw UsageError.invalidData("Unable to open Zstandard log.")
        }

        let outputSize = ZSTD_DStreamOutSize()
        var buffer = Data(count: outputSize)
        var remaining = 1
        while try autoreleasepool(invoking: {
            guard let block = try handle.read(upToCount: ZSTD_DStreamInSize()), !block.isEmpty else { return false }
            try block.withUnsafeBytes { inputBytes in
                var source = ZSTD_inBuffer(src: inputBytes.baseAddress, size: inputBytes.count, pos: 0)
                var produced: Int
                repeat {
                    let before = source.pos
                    produced = buffer.withUnsafeMutableBytes { outputBytes in
                        var target = ZSTD_outBuffer(dst: outputBytes.baseAddress, size: outputBytes.count, pos: 0)
                        remaining = ZSTD_decompressStream(decoder, &target, &source)
                        return target.pos
                    }
                    guard ZSTD_isError(remaining) == 0, source.pos > before || produced > 0 || source.pos == source.size else {
                        throw UsageError.invalidData("Unable to read Zstandard log.")
                    }
                    if produced > 0 { try consume(buffer.prefix(produced)) }
                } while source.pos < source.size || (remaining != 0 && produced == outputSize)
            }
            return true
        }) {}
        guard remaining == 0 else { throw UsageError.invalidData("Zstandard log is incomplete.") }
    }
}

struct SourceScan {
    var records: [UsageRecord] = []
    var turns: [CodexTurn] = []
    var files = 0
    var failures = 0
    var note: String?

    mutating func merge(_ other: Self) {
        records += other.records
        turns += other.turns
        files += other.files
        failures += other.failures
        note = [note, other.note].compactMap { $0 }.joined(separator: " ").nilIfEmpty
    }
}

extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

final class ScanContext {
    let home: URL
    let environment: [String: String]
    var recentFrom: Date?
    private var cache: [URL: CachedFile] = [:]
    private var visited: Set<URL> = []
    private var history: (paths: [String], fingerprints: [Fingerprint], index: CodexHistoryIndex)?

    private struct Fingerprint: Equatable {
        let date: Date?
        let bytes: Int?
        let inode: NSNumber?
    }

    private struct CachedFile {
        let fingerprint: [Fingerprint]
        let scan: SourceScan
    }

    init(home: URL, environment: [String: String]) {
        self.home = home
        self.environment = environment
    }

    func directory(_ path: String, environment variable: String? = nil) -> URL {
        guard let variable, let override = environment[variable], !override.isEmpty else {
            return home.appending(path: path, directoryHint: .isDirectory)
        }
        if override.hasPrefix("~/") {
            return home.appending(path: String(override.dropFirst(2)), directoryHint: .isDirectory)
        }
        if !override.hasPrefix("/") {
            return home.appending(path: override, directoryHint: .isDirectory)
        }
        return URL(filePath: override, directoryHint: .isDirectory)
    }

    func files(in root: URL, matching: (URL) -> Bool) -> [URL] {
        guard let iterator = FileManager.default.enumerator(
            at: root, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]
        ) else { return [] }
        return iterator.compactMap { item -> URL? in
            guard let url = item as? URL, matching(url),
                  (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { return nil }
            return url
        }.sorted { $0.path < $1.path }
    }

    func collect(
        _ files: [URL], sqlite: Bool = false, parse: (URL) throws -> [UsageRecord]
    ) -> SourceScan {
        collectScans(files, sqlite: sqlite) { SourceScan(records: try parse($0)) }
    }

    func collectScans(
        _ files: [URL], sqlite: Bool = false, transcriptFormat: String? = nil,
        parse: (URL) throws -> SourceScan
    ) -> SourceScan {
        var result = SourceScan()
        let batchSize = 32
        for start in stride(from: 0, to: files.count, by: batchSize) {
            let end = min(start + batchSize, files.count)
            var pending: [(file: URL, paths: [String], fingerprint: [Fingerprint], cached: SourceScan?)] = []
            for file in files[start..<end] where FileManager.default.fileExists(atPath: file.path) {
                result.files += 1
                let paths = sqlite ? [file.path, file.path + "-wal"] : [file.path]
                let fingerprint = paths.map(makeFingerprint)
                if let recentFrom, !fingerprint.contains(where: { ($0.date ?? .distantPast) >= recentFrom }) { continue }
                visited.insert(file)
                let cached = cache[file].flatMap { $0.fingerprint == fingerprint ? $0.scan : nil }
                pending.append((file, paths, fingerprint, cached))
            }
            var native: Array<SourceScan?>.Iterator?
            if let transcriptFormat {
                let changed = pending.filter { $0.cached == nil }.map(\.file)
                if !changed.isEmpty {
                    native = RustCollector.transcripts(transcriptFormat, files: changed).makeIterator()
                }
            }
            for entry in pending {
                if let cached = entry.cached {
                    result.merge(cached)
                    continue
                }
                do {
                    let available = native?.next() ?? nil
                    var parsed = try available ?? parse(entry.file)
                    if let recentFrom { parsed.records.removeAll { ($0.timestamp ?? .distantPast) < recentFrom } }
                    // A writer may append after EOF or commit while a SQLite snapshot is being read.
                    if entry.fingerprint == entry.paths.map(makeFingerprint) {
                        cache[entry.file] = CachedFile(fingerprint: entry.fingerprint, scan: parsed)
                    }
                    result.merge(parsed)
                } catch {
                    result.failures += 1
                }
            }
        }
        return result
    }

    private func makeFingerprint(_ path: String) -> Fingerprint {
        let attributes = try? FileManager.default.attributesOfItem(atPath: path)
        return Fingerprint(
            date: attributes?[.modificationDate] as? Date,
            bytes: (attributes?[.size] as? NSNumber)?.intValue,
            inode: attributes?[.systemFileNumber] as? NSNumber
        )
    }

    func finishPass() {
        cache = cache.filter { visited.contains($0.key) }
        visited.removeAll()
    }

    func codexHistory(at root: URL) -> CodexHistoryIndex {
        let titleFile = root.appending(path: "session_index.jsonl")
        let database = CodexHistoryIndex.database(in: root)
        let paths = [titleFile.path] + (database.map { [$0.path, $0.path + "-wal"] } ?? [])
        let fingerprints = paths.map(makeFingerprint)
        if let history, history.paths == paths, history.fingerprints == fingerprints { return history.index }
        let index = CodexHistoryIndex(titleFile: titleFile, database: database)
        history = (paths, fingerprints, index)
        return index
    }
}

public enum UsageError: LocalizedError, Sendable {
    case invalidData(String)
    case operation(String)

    public var errorDescription: String? {
        switch self {
        case .invalidData(let text), .operation(let text): text
        }
    }
}
