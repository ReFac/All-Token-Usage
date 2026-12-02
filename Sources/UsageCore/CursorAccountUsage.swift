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

struct CursorAccountUsageResult: Decodable, Sendable {
    var report: CursorAccountUsage? = nil
    var records: [UsageRecord] = []
    var message: String? = nil
    var credential: String? = nil
    var checkedAt: Double? = nil
}

enum CursorAccountUsageProbe {
    static let eventPrefix = "cursor-dashboard:"
    static let apiKeyMessage = "Account subscription quota is unavailable for this API or cloud credential."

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
        return await Task.detached(priority: .utility) {
            invoke(["action": "fetch", "cookie": session.cookie, "localIDEIDs": Array(localIDEIDs)])
        }.value
    }

    static func parse(_ rows: [JSONObject], start: Date, now: Date, localIDEIDs: Set<String>) -> CursorAccountUsageResult {
        invoke(["action": "parse", "rows": rows, "start": start.timeIntervalSince1970,
                "end": now.timeIntervalSince1970, "localIDEIDs": Array(localIDEIDs)])
    }

    static func parseLegacy(_ rows: [JSONObject], start: Date, end: Date, localIDEIDs: Set<String>) -> [UsageRecord] {
        invoke(["action": "legacy", "rows": rows, "start": start.timeIntervalSince1970,
                "end": end.timeIntervalSince1970, "localIDEIDs": Array(localIDEIDs)]).records
    }

    private static func invoke(_ request: JSONObject) -> CursorAccountUsageResult {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { reader in
            if reader.codingPath.last?.stringValue == "timestamp" { return try Interchange.timestamp(from: reader) }
            return try Date(from: reader)
        }
        guard let input = try? JSONSerialization.data(withJSONObject: request),
              let raw = RustCollector.run(["__cursor-billing"], stdin: input),
              let result = try? decoder.decode(CursorAccountUsageResult.self, from: raw) else {
            return CursorAccountUsageResult(message: "Cursor dashboard token usage is temporarily unavailable.")
        }
        return result
    }
}
