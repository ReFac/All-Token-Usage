import Foundation

/// Prices and order are computed together against the same saved history.
struct NativeUsageHistory: Decodable, Sendable {
    var records: [UsageRecord] = []
    var costs: [String: Decimal] = [:]

    init() {}

    init(from decoder: Decoder) throws {
        struct Event: Decodable {
            let record: UsageRecord
            let cost: String?
        }
        var array = try decoder.unkeyedContainer()
        records.reserveCapacity(array.count ?? 0)
        while !array.isAtEnd {
            let row = try array.decode(Event.self)
            records.append(row.record)
            if let amount = row.cost.flatMap(NativeUsageAnalysis.decimal) { costs[row.record.id] = amount }
        }
    }

    static func load(directory: URL) throws -> Self {
        let manager = FileManager.default
        let scratch = manager.temporaryDirectory.appending(path: "AllTokenUsage-" + UUID().uuidString)
        try manager.createDirectory(at: scratch, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? manager.removeItem(at: scratch) }
        let output = scratch.appending(path: "history.json")
        guard RustCollector.run(["__ui-analysis", "history", output.path], dataDirectory: directory) != nil else {
            throw UsageError.operation("The Terminal could not prepare the usage history.")
        }
        let decoder = JSONDecoder()
        // Keep the native store's full Date precision. Imported ISO-8601 timestamps also work.
        decoder.dateDecodingStrategy = .custom { reader in
            if let seconds = try? reader.singleValueContainer().decode(Double.self) { return Date(timeIntervalSinceReferenceDate: seconds) }
            return try Interchange.timestamp(from: reader)
        }
        return try decoder.decode(Self.self, from: Data(contentsOf: output, options: .mappedIfSafe))
    }
}

enum NativeUsageAnalysis {
    static let locale = Locale(identifier: "en_US_POSIX")
    static func decimal(_ text: String) -> Decimal? { Decimal(string: text, locale: locale) }

    static func result<Input: Encodable, Output: Decodable>(_ action: String, _ input: Input, as: Output.Type, isoDates: Bool = false) -> Output? {
        let encoder = JSONEncoder()
        if isoDates {
            encoder.dateEncodingStrategy = .custom { date, writer in
                var box = writer.singleValueContainer()
                try box.encode(date.ISO8601Format(Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
            }
        }
        guard let bytes = try? encoder.encode(input),
              let data = RustCollector.run(["__ui-analysis", action], stdin: bytes) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { try Interchange.timestamp(from: $0) }
        return try? decoder.decode(Output.self, from: data)
    }
}
