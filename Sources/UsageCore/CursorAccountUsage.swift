import CryptoKit
import Foundation

public struct CursorAccountUsageBucket: Codable, Equatable, Identifiable, Sendable {
    public let day: Date
    public let model: String?
    public let source: String?
    public let tokens: TokenCounts
    public let events: Int

    public struct ID: Hashable, Sendable {
        public let day: Date
        public let model: String?
        public let source: String?
    }

    public var id: ID { ID(day: day, model: model, source: source) }
}

public struct CursorAccountUsage: Codable, Equatable, Sendable {
    public let buckets: [CursorAccountUsageBucket]
    public let startAt: Date
    public let fetchedAt: Date
    public let importedFromCSV: Bool?

    init(buckets: [CursorAccountUsageBucket], startAt: Date, fetchedAt: Date, importedFromCSV: Bool? = nil) {
        self.buckets = buckets
        self.startAt = startAt
        self.fetchedAt = fetchedAt
        self.importedFromCSV = importedFromCSV
    }
}

struct CursorAccountUsageResult: Sendable {
    var report: CursorAccountUsage? = nil
    var records: [UsageRecord] = []
    var message: String? = nil
}

enum CursorAccountUsageProbe {
    static let eventPrefix = "cursor-dashboard:"
    static let apiKeyMessage = "Account subscription quota is unavailable for this API or cloud credential."

    private struct Event {
        let id: String
        let timestamp: Date
        let model: String?
        let source: String?
        let conversationID: String?
        let tokens: TokenCounts
    }

    static var utcCalendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        return calendar
    }

    static func scan(
        home: URL, environment: [String: String], localIDEIDs: Set<String>
    ) async -> CursorAccountUsageResult {
        if environment[AccountProfiles.authenticationEnvironment] == AccountLoginMethod.apiKey.rawValue {
            return CursorAccountUsageResult(message: apiKeyMessage)
        }
        let auth = await CursorAccountLogin.lookup(home: home, environment: environment, allowPrompt: false)
        let session: CursorAccountLogin.Session
        switch auth {
        case let .active(current): session = current
        case .accessDenied: return CursorAccountUsageResult(message: "Allow Cursor sign-in access to load dashboard token usage.")
        case .expired: return CursorAccountUsageResult(message: "The Cursor sign-in expired. Sign in again in Cursor.")
        case .missing: return CursorAccountUsageResult(message: "Sign in to Cursor to load dashboard token usage.")
        }
        let now = Date()
        let start = utcCalendar.date(byAdding: .day, value: -29, to: utcCalendar.startOfDay(for: now)) ?? now
        let formatter = ISO8601DateFormatter()
        let dates = [URLQueryItem(name: "startTime", value: formatter.string(from: start)),
                     URLQueryItem(name: "endTime", value: formatter.string(from: now))]
        let headers = ["Cookie": session.cookie, "Origin": "https://cursor.com", "Referer": "https://cursor.com/dashboard/usage"]
        var cursor: String?
        var cursors = Set<String>()
        var byID: [String: Event] = [:]
        var incomplete = false
        do {
            for _ in 0..<64 {
                if Task.isCancelled || Date().timeIntervalSince(now) > 35 { break }
                guard var endpoint = URLComponents(string: "https://cursor.com/api/dashboard/v2/query-billing-items") else { break }
                endpoint.queryItems = dates + [URLQueryItem(name: "scope", value: "user"), URLQueryItem(name: "pageSize", value: "500")]
                    + (cursor.map { [URLQueryItem(name: "cursor", value: $0)] } ?? [])
                guard let address = endpoint.url?.absoluteString else { break }
                let response = try await AccountProbe.getJSON(address, headers: headers)
                guard let data = response["data"] as? [JSONObject],
                      let pagination = response["pagination"] as? JSONObject,
                      let hasMore = pagination["hasMore"] as? Bool else { break }
                for row in data {
                    if let event = parseBillingItem(row), byID[event.id] == nil { byID[event.id] = event }
                }
                if !hasMore {
                    var reading = result(Array(byID.values), start: start, now: now, localIDEIDs: localIDEIDs)
                    let unresolved = localIDEIDs.subtracting(reading.records.map(\.conversationID))
                    reading.records += await legacyRecords(start: start, end: now, headers: headers, localIDEIDs: unresolved)
                    return reading
                }
                incomplete = true
                guard let next = pagination["nextCursor"] as? String, !next.isEmpty,
                      next.utf8.count <= 4096, cursors.insert(next).inserted else { break }
                cursor = next
            }
        } catch {
            let records = await legacyRecords(start: start, end: now, headers: headers, localIDEIDs: localIDEIDs)
            return CursorAccountUsageResult(records: records, message: "Cursor dashboard token usage is temporarily unavailable.")
        }
        return CursorAccountUsageResult(message: incomplete
            ? "Cursor dashboard returned an incomplete usage history."
            : "Cursor dashboard token usage is temporarily unavailable.")
    }

    static func parse(
        _ rows: [JSONObject], start: Date, now: Date, localIDEIDs: Set<String>
    ) -> CursorAccountUsageResult {
        var seen = Set<String>()
        let items = rows.compactMap(parseBillingItem).filter { seen.insert($0.id).inserted }
        return result(items, start: start, now: now, localIDEIDs: localIDEIDs)
    }

    private static func parseBillingItem(_ row: JSONObject) -> Event? {
        guard (row["product"] as? String) == "cursor", (row["chargeCategory"] as? String) == "usage",
              let id = (row["billingItemId"] as? String)?.nilIfEmpty,
              let timestamp = JSONFields.date(row["eventTime"]),
              let usage = row["usage"] as? JSONObject else { return nil }
        var meters: [String: Int64] = [:]
        for (key, raw) in usage {
            guard let value = JSONFields.integer(raw), value >= 0 else { continue }
            meters[key.lowercased().replacingOccurrences(of: " ", with: "-")] = value
        }
        let prompt = meters["prompt-text-tokens"]
        let read = meters["cached-prompt-text-tokens"]
        let write = meters["cache-write-text-tokens"]
        let input = [prompt, read, write].contains { $0 != nil }
            ? adding(adding(prompt ?? 0, read ?? 0), write ?? 0) : nil
        let output = meters["completion-text-tokens"]
        let extra = row["displayExtras"] as? JSONObject ?? [:]
        let total = JSONFields.integer(row["totalTokens"] ?? extra["totalTokens"])
        let tokens = TokenCounts(input: input, output: output, total: total, cachedInput: read, cacheWrite: write)
        guard tokens.hasUsage, tokens.isValid else { return nil }
        let rawSource = row["surface"] ?? extra["surface"] ?? row["clientType"] ?? extra["clientType"]
        let source: String?
        switch (rawSource as? String)?.lowercased() {
        case "desktop", "ide": source = "ide"
        case "cli": source = "cli"
        case "cloud_agent", "cloud-agent": source = "cloud"
        default: source = nil
        }
        let conversation = (row["conversationId"] ?? extra["conversationId"]) as? String
        return Event(id: id, timestamp: timestamp, model: resolvedModel(extra["model"]), source: source,
                     conversationID: conversation?.nilIfEmpty, tokens: tokens)
    }

    static func resolvedModel(_ candidate: Any?) -> String? {
        guard let model = (candidate as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty else { return nil }
        for prefix in ["auto-balance:", "auto-intelligence:"] where model.hasPrefix(prefix) {
            return String(model.dropFirst(prefix.count)).nilIfEmpty
        }
        return ["auto", "default", "unknown"].contains(model.lowercased()) ? nil : model
    }

    private static func legacyRecords(
        start: Date, end: Date, headers: [String: String], localIDEIDs: Set<String>
    ) async -> [UsageRecord] {
        guard !localIDEIDs.isEmpty else { return [] }
        let pageSize = 100
        var items: [JSONObject] = []
        do {
            for page in 1...10 {
                let params: JSONObject = [
                    "page": page, "pageSize": pageSize, "teamId": 0,
                    "startDate": String(Int64(start.timeIntervalSince1970 * 1000)),
                    "endDate": String(Int64(end.timeIntervalSince1970 * 1000)),
                ]
                let payload = try await AccountProbe.getJSON(
                    "https://cursor.com/api/dashboard/get-filtered-usage-events", headers: headers, method: "POST",
                    body: try JSONSerialization.data(withJSONObject: params)
                )
                guard let rows = (payload["usageEventsDisplay"] ?? payload["usageEvents"]) as? [JSONObject] else { return [] }
                items.append(contentsOf: rows)
                let pagination = payload["pagination"] as? JSONObject
                let count = JSONFields.integer(payload["totalUsageEventsCount"])
                let hasMore = (pagination?["hasNextPage"] as? Bool) ?? count.map { Int64(page * pageSize) < $0 } ?? (rows.count >= pageSize)
                if !hasMore { return parseLegacy(items, start: start, end: end, localIDEIDs: localIDEIDs) }
                if rows.isEmpty { return [] }
            }
        } catch { return [] }
        return []
    }

    static func parseLegacy(
        _ rows: [JSONObject], start: Date, end: Date, localIDEIDs: Set<String>
    ) -> [UsageRecord] {
        var generations: [String: Int] = [:]
        var seen = Set<String>()
        return rows.compactMap { row in
            guard let id = (row["conversationId"] ?? row["conversation_id"]) as? String, localIDEIDs.contains(id),
                  (row["isHeadless"] as? Bool) != true,
                  (row["product"] as? String).map({ $0 == "cursor" }) != false,
                  let fields = row["tokenUsage"] as? JSONObject,
                  let fresh = JSONFields.integer(fields["inputTokens"]), let output = JSONFields.integer(fields["outputTokens"]),
                  let timestamp = JSONFields.date(row["timestamp"]) ?? JSONFields.integer(row["timestamp"]).flatMap({ JSONFields.date($0) }),
                  timestamp >= start, timestamp <= end else { return nil }
            if let client = (row["clientType"] as? String)?.lowercased(),
               client == "cli" || client.hasSuffix("_cli") || client.hasSuffix("_cloud_agent") { return nil }
            let cacheRead = JSONFields.integer(fields["cacheReadTokens"])
            let cacheWrite = JSONFields.integer(fields["cacheWriteTokens"])
            guard fresh >= 0, let input = adding(adding(fresh, cacheRead ?? 0), cacheWrite ?? 0) else { return nil }
            let tokens = TokenCounts(input: input, output: output, cachedInput: cacheRead, cacheWrite: cacheWrite)
            guard tokens.isValid else { return nil }
            let model = resolvedModel(row["model"])
            let eventID: String
            if let reported = (row["usageEventId"] as? String)?.nilIfEmpty {
                guard seen.insert(reported).inserted else { return nil }
                eventID = "legacy-id:\(reported)"
            } else {
                // Older responses have no event ID. Every identical vendor row contributes to the
                // conversation total, so use the same fingerprint plus its multiplicity in the page set.
                let key = [id, String(timestamp.timeIntervalSince1970), model ?? "", String(fresh), String(output),
                           cacheRead.map(String.init) ?? "", cacheWrite.map(String.init) ?? ""].joined(separator: "\u{1f}")
                let digest = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
                let index = generations[digest, default: 0]
                generations[digest] = index + 1
                eventID = "legacy:\(digest):\(index)"
            }
            return UsageRecord(provider: .cursor, conversationID: id, eventID: eventPrefix + eventID,
                               model: model, timestamp: timestamp, tokens: tokens, source: "ide")
        }
    }

    private static func result(
        _ events: [Event], start: Date, now: Date, localIDEIDs: Set<String>
    ) -> CursorAccountUsageResult {
        let rows = events.filter { $0.timestamp >= start && $0.timestamp <= now }
        let report = accountReport(rows.map { ($0.timestamp, $0.model, $0.source, $0.tokens) }, start: start, now: now)
        let records = rows.compactMap { event -> UsageRecord? in
            guard let id = event.conversationID, localIDEIDs.contains(id),
                  event.source == nil || event.source == "ide" else { return nil }
            return UsageRecord(provider: .cursor, conversationID: id, eventID: eventPrefix + event.id,
                               model: event.model, timestamp: event.timestamp, tokens: event.tokens, source: "ide")
        }
        return CursorAccountUsageResult(report: report, records: records)
    }

    static func accountReport(
        _ rows: [(Date, String?, String?, TokenCounts)], start: Date, now: Date, imported: Bool? = nil
    ) -> CursorAccountUsage {
        let calendar = utcCalendar
        let groups = Dictionary(grouping: rows) {
            CursorAccountUsageBucket.ID(day: calendar.startOfDay(for: $0.0), model: $0.1, source: $0.2)
        }
        func sum(_ rows: [(Date, String?, String?, TokenCounts)], _ measure: (TokenCounts) -> Int64?) -> Int64? {
            var total: Int64? = 0
            for row in rows { total = adding(total, measure(row.3)) }
            return total
        }
        let buckets = groups.map { id, rows in
            CursorAccountUsageBucket(day: id.day, model: id.model, source: id.source, tokens: TokenCounts(
                input: sum(rows, \.input), output: sum(rows, \.output), total: sum(rows, \.resolvedTotal),
                cachedInput: sum(rows, \.cachedInput), cacheWrite: sum(rows, \.cacheWrite), reasoning: sum(rows, \.reasoning)
            ), events: rows.count)
        }.sorted {
            if $0.day != $1.day { return $0.day > $1.day }
            if $0.model != $1.model { return ($0.model ?? "") < ($1.model ?? "") }
            return ($0.source ?? "") < ($1.source ?? "")
        }
        return CursorAccountUsage(buckets: buckets, startAt: start, fetchedAt: now, importedFromCSV: imported)
    }
}
