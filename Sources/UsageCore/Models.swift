import Foundation

public enum Provider: String, Codable, CaseIterable, Identifiable, Sendable {
    case codex, claude, grok, cursor, antigravity, opencode, zcode, kimi

    public var id: String { rawValue }

    public var name: String {
        switch self {
        case .codex: "Codex"
        case .claude: "Claude Code"
        case .grok: "Grok"
        case .cursor: "Cursor"
        case .antigravity: "Antigravity"
        case .opencode: "OpenCode"
        case .zcode: "ZCode"
        case .kimi: "Kimi CLI"
        }
    }

    public var initials: String {
        switch self {
        case .codex: "CX"
        case .claude: "CC"
        case .grok: "GK"
        case .cursor: "CR"
        case .antigravity: "AG"
        case .opencode: "OC"
        case .zcode: "ZC"
        case .kimi: "KM"
        }
    }
}

public struct TokenCounts: Codable, Equatable, Sendable {
    public let input: Int64?
    public let output: Int64?
    public let total: Int64?
    public let cachedInput: Int64?
    public let cacheWrite: Int64?
    public let reasoning: Int64?

    public init(
        input: Int64? = nil, output: Int64? = nil, total: Int64? = nil,
        cachedInput: Int64? = nil, cacheWrite: Int64? = nil, reasoning: Int64? = nil
    ) {
        self.input = input
        self.output = output
        self.total = total
        self.cachedInput = cachedInput
        self.cacheWrite = cacheWrite
        self.reasoning = reasoning
    }

    public var cacheMiss: Int64? {
        guard let input, let cachedInput, cachedInput <= input else { return nil }
        return input - cachedInput
    }

    public var resolvedTotal: Int64? {
        total ?? adding(input, output)
    }

    var hasUsage: Bool {
        [input, output, total, cachedInput, cacheWrite, reasoning].contains { $0 != nil }
    }

    var isValid: Bool {
        [input, output, total, cachedInput, cacheWrite, reasoning].allSatisfy { ($0 ?? 0) >= 0 }
            && input.map { (cachedInput ?? 0) <= $0 && (cacheWrite ?? 0) <= $0 - (cachedInput ?? 0) } != false
            && output.map { (reasoning ?? 0) <= $0 } != false
    }
}

func adding(_ lhs: Int64?, _ rhs: Int64?) -> Int64? {
    guard let lhs, let rhs else { return nil }
    let (sum, overflow) = lhs.addingReportingOverflow(rhs)
    return overflow ? nil : sum
}

public struct ConversationKey: Codable, Hashable, Sendable {
    public let provider: Provider
    public let conversationID: String
    public let origin: String?
}

public struct UsageRecord: Codable, Equatable, Identifiable, Sendable {
    public let provider: Provider
    public let conversationID: String
    public let eventID: String
    public let model: String?
    public let timestamp: Date?
    public let tokens: TokenCounts
    public let title: String?
    public let project: String?
    public let modelVendor: String?
    public let cacheWriteLong: Int64?
    public let origin: String?

    public init(
        provider: Provider, conversationID: String, eventID: String, model: String?,
        timestamp: Date?, tokens: TokenCounts, title: String? = nil, project: String? = nil,
        modelVendor: String? = nil, cacheWriteLong: Int64? = nil, origin: String? = nil
    ) {
        self.provider = provider
        self.conversationID = conversationID
        self.eventID = eventID
        self.model = model
        self.timestamp = timestamp
        self.tokens = tokens
        self.title = title
        self.project = project
        self.modelVendor = modelVendor
        self.cacheWriteLong = cacheWriteLong
        self.origin = origin
    }

    public var id: String {
        [provider.rawValue, conversationID, origin ?? "", eventID]
            .map { "\($0.utf8.count):\($0)" }.joined()
    }
    public var conversation: ConversationKey {
        ConversationKey(provider: provider, conversationID: conversationID, origin: origin)
    }
    public var modelName: String { model ?? "Unknown model" }

    func withMetadata(title: String? = nil, origin: String? = nil) -> Self {
        Self(
            provider: provider, conversationID: conversationID, eventID: eventID,
            model: model, timestamp: timestamp, tokens: tokens, title: title ?? self.title,
            project: project, modelVendor: modelVendor, cacheWriteLong: cacheWriteLong,
            origin: origin ?? self.origin
        )
    }

    var isValid: Bool {
        !conversationID.isEmpty && !eventID.isEmpty && tokens.hasUsage && tokens.isValid
            && (cacheWriteLong ?? 0) >= 0 && (cacheWriteLong ?? 0) <= (tokens.cacheWrite ?? 0)
    }
}

public struct SourceStatus: Codable, Equatable, Identifiable, Sendable {
    public let provider: Provider
    public let files: Int
    public let failures: Int
    public let events: Int
    public let note: String?

    public var id: Provider { provider }
    public var label: String {
        if failures > 0 { return "Read error" }
        if events > 0 { return "Usage available" }
        if files > 0 { return "No usage in source" }
        return "No source found"
    }
}

public struct UsageSnapshot: Sendable {
    public var records: [UsageRecord] = []
    public var sources: [SourceStatus] = []
    public var scannedAt: Date?
    public var pricing = PricingCatalog()
    public var settings = AppSettings()
    public var accounts: [AccountStatus] = []
    public var remoteStatus: [String: String] = [:]

    public init() {}

    public func filtered(
        provider: Provider? = nil, model: String? = nil, search: String = "",
        since: Date? = nil, until: Date? = nil
    ) -> [UsageRecord] {
        records.filter { record in
            guard provider == nil || provider == record.provider,
                  model == nil || model == record.modelName else { return false }
            if let since, !(record.timestamp.map { $0 >= since } ?? false) { return false }
            if let until, !(record.timestamp.map { $0 < until } ?? false) { return false }
            return search.isEmpty || [
                record.conversationID, record.modelName, record.title ?? "", record.project ?? "", record.origin ?? "",
            ].contains { $0.localizedStandardContains(search) }
        }
    }
}

public struct MeasuredCount: Codable, Sendable {
    public private(set) var sum: Int64 = 0
    public private(set) var knownEvents = 0
    public private(set) var missingEvents = 0
    public private(set) var overflowed = false

    mutating func append(_ count: Int64?) {
        guard let count else {
            missingEvents += 1
            return
        }
        knownEvents += 1
        if let updated = adding(sum, count) {
            sum = updated
        } else {
            overflowed = true
        }
    }

    public var text: String {
        guard knownEvents > 0, !overflowed else { return "—" }
        return sum.formatted() + (missingEvents > 0 ? " +" : "")
    }
}

public struct UsageSummary: Codable, Sendable {
    public private(set) var total = MeasuredCount()
    public private(set) var input = MeasuredCount()
    public private(set) var output = MeasuredCount()
    public private(set) var cacheHit = MeasuredCount()
    public private(set) var cacheMiss = MeasuredCount()
    public private(set) var cacheWrite = MeasuredCount()
    public private(set) var cacheTokens = MeasuredCount()
    public private(set) var reasoning = MeasuredCount()
    public private(set) var cost = CostSummary()
    public private(set) var eventCount = 0

    public init(_ records: [UsageRecord], pricing: PricingCatalog) {
        for record in records {
            eventCount += 1
            total.append(record.tokens.resolvedTotal)
            input.append(record.tokens.input)
            output.append(record.tokens.output)
            cacheHit.append(record.tokens.cachedInput)
            cacheMiss.append(record.tokens.cacheMiss)
            cacheWrite.append(record.tokens.cacheWrite)
            cacheTokens.append(adding(record.tokens.cachedInput, record.tokens.cacheWrite))
            reasoning.append(record.tokens.reasoning)
            cost.append(pricing.estimate(record))
        }
    }
}

public struct ConversationUsage: Identifiable, Sendable {
    public let id: ConversationKey
    public let title: String
    public let project: String?
    public let latest: Date?
    public let records: [UsageRecord]

    public var models: [String] { Set(records.map(\.modelName)).sorted() }

    public static func group(_ records: [UsageRecord]) -> [Self] {
        Dictionary(grouping: records, by: \.conversation).map { key, records in
            let ordered = records.sorted(by: UsageRecord.isNewer)
            return Self(
                id: key,
                title: ordered.compactMap(\.title).first { !$0.isEmpty } ?? key.conversationID,
                project: ordered.compactMap(\.project).first { !$0.isEmpty },
                latest: ordered.first?.timestamp,
                records: ordered
            )
        }.sorted { lhs, rhs in
            if lhs.latest == rhs.latest { return lhs.id.conversationID < rhs.id.conversationID }
            return (lhs.latest ?? .distantPast) > (rhs.latest ?? .distantPast)
        }
    }
}

public extension UsageRecord {
    static func isNewer(_ lhs: Self, _ rhs: Self) -> Bool {
        if lhs.timestamp == rhs.timestamp { return lhs.id < rhs.id }
        return (lhs.timestamp ?? .distantPast) > (rhs.timestamp ?? .distantPast)
    }
}
