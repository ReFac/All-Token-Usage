import Foundation

enum CursorBillingCSV {
    static func read(_ url: URL, now: Date = Date()) throws -> CursorAccountUsage {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        var columns: [String: Int] = [:]
        var rows: [(Date, String?, String?, TokenCounts)] = []
        let required = ["date", "model", "input (w/ cache write)", "input (w/o cache write)",
                        "cache read", "output tokens", "total tokens"]
        try visitRows(data) { row in
            if columns.isEmpty {
                for (index, name) in row.enumerated() {
                    columns[name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()] = index
                }
                guard required.allSatisfy({ columns[$0] != nil }) else { throw invalidCSV() }
                return
            }
            func field(_ name: String) -> String? {
                guard let index = columns[name], row.indices.contains(index) else { return nil }
                return row[index].trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
            }
            if let product = field("product"), product.lowercased() != "cursor" { return }
            guard let date = JSONFields.date(field("date")),
                  let cached = JSONFields.integer(field("cache read")),
                  let write = JSONFields.integer(field("input (w/ cache write)")),
                  let fresh = JSONFields.integer(field("input (w/o cache write)")), fresh >= 0,
                  let output = JSONFields.integer(field("output tokens")),
                  let total = JSONFields.integer(field("total tokens")), total > 0,
                  let input = adding(adding(fresh, write), cached), adding(input, output) == total else { return }
            let tokens = TokenCounts(input: input, output: output, total: total, cachedInput: cached, cacheWrite: write)
            guard tokens.isValid else { return }
            let source = field("cloud agent id")?.hasPrefix("bc-") == true ? "cloud" : nil
            rows.append((date, CursorAccountUsageProbe.resolvedModel(field("model")), source, tokens))
        }
        guard let earliest = rows.map(\.0).min() else { throw invalidCSV() }
        return CursorAccountUsageProbe.accountReport(rows, start: CursorAccountUsageProbe.utcCalendar.startOfDay(for: earliest),
                                                     now: now, imported: true)
    }

    private static func invalidCSV() -> UsageError {
        .invalidData("No token events were found in a supported Cursor usage CSV.")
    }

    private static func visitRows(_ data: Data, _ consume: ([String]) throws -> Void) throws {
        var field: [UInt8] = []
        var row: [String] = []
        var quoted = false
        var closingQuote = false
        var previousCR = false
        let bytes = data.starts(with: [0xEF, 0xBB, 0xBF]) ? data.dropFirst(3) : data[...]
        func finishField() {
            row.append(String(decoding: field, as: UTF8.self))
            field.removeAll(keepingCapacity: true)
        }
        for byte in bytes {
            if previousCR, byte == 10 { previousCR = false; continue }
            previousCR = false
            if closingQuote {
                closingQuote = false
                if byte == 34 { field.append(byte); continue }
                guard byte == 44 || byte == 10 || byte == 13 else { throw invalidCSV() }
                quoted = false
            }
            if quoted {
                if byte == 34 { closingQuote = true } else { field.append(byte) }
            } else if byte == 34, field.isEmpty {
                quoted = true
            } else if byte == 44 {
                finishField()
            } else if byte == 10 || byte == 13 {
                finishField()
                if row.contains(where: { !$0.isEmpty }) { try consume(row) }
                row.removeAll(keepingCapacity: true)
                previousCR = byte == 13
            } else {
                field.append(byte)
            }
        }
        guard !quoted || closingQuote else { throw invalidCSV() }
        if !field.isEmpty || !row.isEmpty {
            finishField()
            try consume(row)
        }
    }
}
