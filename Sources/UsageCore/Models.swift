import Foundation

public enum Provider: String, Codable, CaseIterable, Identifiable, Sendable {
    case codex, claude, antigravity, grok, cursor, opencode, zcode, kimi, devin, minimax
    case acode, kiro, gemini, opensquilla, openclaw
    case everyCode = "every-code"
    case hermes, copilot
    case copilotChat = "copilot-chat"
    case omp, codebuddy, workbuddy
    case workbuddyAI = "workbuddy-ai"
    case kiloCLI = "kilo-cli"
    case kilocode, omo, pi, dots
    case primeAgent = "prime-agent"
    case craft, reasonix, muse, roocode, zed, goose, droid, mimo, dumate, qoder
    case qoderCN = "qoder-cn"
    case lmstudio, unsloth, anythingllm, cline
    case minimaxCode = "minimax-code"
    case commandCode = "command-code"
    case deepai
    case claudeScience = "claude-science"
    case dsh, trae
    case traeCN = "trae-cn"

    public var id: String { rawValue }
    public static let usageProviders: [Provider] = Provider.allCases.filter { $0 != .minimax }

    public var name: String {
        switch self {
        case .codex: "Codex"
        case .claude: "Claude Code"
        case .grok: "Grok Build CLI"
        case .cursor: "Grok Build"
        case .antigravity: "Antigravity"
        case .opencode: "OpenCode"
        case .zcode: "ZCode"
        case .kimi: "KIMI"
        case .devin: "Devin"
        case .minimax: "MiniMax"
        default: SourceCatalog.additionalNames[self] ?? rawValue
        }
    }

    public var initials: String {
        switch self {
        case .codex: "CX"
        case .claude: "CC"
        case .grok: "GK"
        case .cursor: "GB"
        case .antigravity: "AG"
        case .opencode: "OC"
        case .zcode: "ZC"
        case .kimi: "KM"
        case .devin: "DV"
        case .minimax: "MM"
        default: String(name.prefix(2)).uppercased()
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

    public var hasPositiveUsage: Bool {
        (input ?? 0) > 0 || (output ?? 0) > 0 || (total ?? 0) > 0
            || (cachedInput ?? 0) > 0 || (cacheWrite ?? 0) > 0 || (reasoning ?? 0) > 0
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

public struct ConversationInventoryEntry: Codable, Hashable, Identifiable, Sendable {
    public let provider: Provider
    public let conversationID: String
    public let title: String?
    public let project: String?
    public let timestamp: Date?
    public let source: String?
    public let origin: String?
    public let parentConversationID: String?

    public init(
        provider: Provider, conversationID: String, title: String?, project: String?, timestamp: Date?,
        source: String?, origin: String? = nil, parentConversationID: String? = nil
    ) {
        self.provider = provider
        self.conversationID = conversationID
        self.title = title
        self.project = project
        self.timestamp = timestamp
        self.source = source
        self.origin = origin
        self.parentConversationID = parentConversationID
    }

    public var id: ConversationKey {
        ConversationKey(provider: provider, conversationID: conversationID, origin: origin)
    }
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
    public let reportedCostUSD: Decimal?
    public let cacheWriteLong: Int64?
    public let origin: String?
    public let source: String?

    public let parentConversationID: String?
    public let parentTitle: String?
    public let agentID: String?
    public let isAutomaticReview: Bool?

    public var memberKey: ConversationKey {
        ConversationKey(provider: provider, conversationID: agentID ?? conversationID, origin: origin)
    }

    public init(
        provider: Provider, conversationID: String, eventID: String, model: String?,
        timestamp: Date?, tokens: TokenCounts, title: String? = nil, project: String? = nil,
        modelVendor: String? = nil, cacheWriteLong: Int64? = nil, origin: String? = nil, source: String? = nil,
        parentConversationID: String? = nil, parentTitle: String? = nil, agentID: String? = nil, isAutomaticReview: Bool? = nil, reportedCostUSD: Decimal? = nil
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
        self.reportedCostUSD = reportedCostUSD
        self.cacheWriteLong = cacheWriteLong
        self.origin = origin
        self.parentConversationID = parentConversationID
        self.parentTitle = parentTitle
        self.agentID = agentID
        self.isAutomaticReview = isAutomaticReview
        self.source = source
    }

    public var id: String {
        let tool = provider.rawValue
        let host = origin ?? ""
        return "\(tool.utf8.count):\(tool)\(conversationID.utf8.count):\(conversationID)\(host.utf8.count):\(host)\(eventID.utf8.count):\(eventID)"
    }
    public var conversation: ConversationKey {
        ConversationKey(provider: provider, conversationID: conversationID, origin: origin)
    }
    public var modelName: String { model ?? "Unknown model" }

    func withMetadata(title: String? = nil, project: String? = nil, origin: String? = nil, parentID: String? = nil, parentTitle: String? = nil,
                      agentID: String? = nil, automaticReview: Bool? = nil) -> Self {
        Self(
            provider: provider, conversationID: conversationID, eventID: eventID,
            model: model, timestamp: timestamp, tokens: tokens, title: title ?? self.title,
            project: project, modelVendor: modelVendor, cacheWriteLong: cacheWriteLong,
            origin: origin ?? self.origin, source: source, parentConversationID: parentID ?? parentConversationID,
            parentTitle: parentTitle ?? self.parentTitle, agentID: agentID ?? self.agentID, isAutomaticReview: automaticReview ?? isAutomaticReview, reportedCostUSD: reportedCostUSD
        )
    }

    var isValid: Bool {
        !conversationID.isEmpty && !eventID.isEmpty && tokens.hasUsage && tokens.isValid
            && (reportedCostUSD ?? 0) >= 0 && (cacheWriteLong ?? 0) >= 0 && (cacheWriteLong ?? 0) <= (tokens.cacheWrite ?? 0)
    }
}

public struct SourceStatus: Codable, Equatable, Identifiable, Sendable {
    public let provider: Provider
    public let files: Int
    public let failures: Int
    public let events: Int
    public let note: String?
    public var detected: Bool? = nil

    public init(provider: Provider, files: Int, failures: Int, events: Int, note: String?, detected: Bool? = nil) {
        self.provider = provider
        self.files = files
        self.failures = failures
        self.events = events
        self.note = note
        self.detected = detected
    }

    public var id: Provider { provider }
    public var label: String {
        if events > 0 && failures > 0 { return "Usage available with read errors" }
        if failures > 0 { return "Read error" }
        if events > 0 { return "Usage available" }
        if files > 0 { return "No usage in source" }
        if detected == true { return "Installed without usage" }
        return "No source found"
    }
}

struct UsageRecordIndex: Sendable {
    var counts: [String?: [Provider: Int]] = [:]
    var providers: Set<Provider> = []
    let day: DateInterval
    var dailyTokens: [String?: [Provider: MeasuredCount]] = [:]

    init(_ records: [UsageRecord], day: DateInterval = UsageRecordIndex.currentDay()) {
        self.day = day
        for row in records {
            counts[row.origin, default: [:]][row.provider, default: 0] += 1
            if let timestamp = row.timestamp, timestamp >= day.start && timestamp < day.end {
                dailyTokens[row.origin, default: [:]][row.provider, default: MeasuredCount()].append(row.tokens.resolvedTotal)
            }
        }
        for group in counts.values { providers.formUnion(group.keys) }
    }

    static func currentDay() -> DateInterval {
        Calendar.current.dateInterval(of: .day, for: Date())!
    }
}

public struct UsageSnapshot: Sendable {
    /// Process-local cache key for views derived from the same saved readings and local day.
    public var presentationRevision: Int?

    /// Changes only when event history, prices or conversation metadata change.
    public internal(set) var usageRevision: Int?

    public var records: [UsageRecord] = [] {
        didSet { recordIndex = nil; usageRevision = nil }
    }
    var recordIndex: UsageRecordIndex?
    var indexedRecords: UsageRecordIndex { recordIndex ?? UsageRecordIndex(records) }

    public var measuredProviders: Set<Provider> { indexedRecords.providers }
    public var localEventCounts: [Provider: Int] { indexedRecords.counts[nil] ?? [:] }

    public func todayTokens(origin: UsageOrigin, settings preferences: AppSettings) -> MeasuredCount {
        let today = UsageRecordIndex.currentDay()
        let index = recordIndex.flatMap { $0.day == today ? $0 : nil } ?? UsageRecordIndex(records, day: today)
        var total = MeasuredCount()
        for (host, groups) in index.dailyTokens where origin.includes(host) {
            for (provider, count) in groups {
                let removed = !preferences.tracksCLIUsage(provider, on: host.map(UsageOrigin.remote) ?? .local)
                    || (host == nil ? preferences.sourcePreference(for: provider).mode == .removed : isSourceRemoved(provider, origin: host))
                if !removed { total.merge(count) }
            }
        }
        return total
    }

    public var conversationInventory: [ConversationInventoryEntry] = [] { didSet { usageRevision = nil } }
    public var cursorAccountUsage: CursorAccountUsage?
    public var cursorImportedUsage: CursorAccountUsage?
    public var cursorAccountUsageMessage: String?
    public var sources: [SourceStatus] = []
    public var scannedAt: Date?
    public var pricing = PricingCatalog() { didSet { usageRevision = nil } }
    public var settings = AppSettings()
    public var accounts: [AccountStatus] = []
    public var codexAccounts: [CodexAccountQuota] = []
    public var accountProfiles: [Provider: [AccountProfile]] = [:]
    public var accountIdentities: [Provider: [UsageAccountIdentity]] = [:]
    public var activeAccountProfiles: [Provider: AccountProfile] = [:]
    public var remoteStatus: [String: String] = [:]
    public var remoteHostSettings: [String: RemoteHostSettings] = [:]
    public var remoteHostSettingsErrors: [String: String] = [:]

    public init() {}

    public var remoteOrigins: [String] {
        Set(indexedRecords.counts.keys.compactMap { $0 }).union(settings.remoteHosts.map(\.destination)).sorted()
    }

    public var lastSyncedAt: Date? {
        var dates = accounts.compactMap(\.checkedAt)
        dates += codexAccounts.compactMap(\.status.checkedAt)
        dates += remoteHostSettings.values.compactMap(\.checkedAt)
        dates += pricing.sources.compactMap(\.fetchedAt)
        if let scannedAt { dates.append(scannedAt) }
        return dates.max()
    }

    public func filteredInventory(
        provider: Provider? = nil, search: String = "", since: Date? = nil, until: Date? = nil
    ) -> [ConversationInventoryEntry] {
        let scoped = provider.map { selected in conversationInventory.filter { $0.provider == selected } } ?? conversationInventory
        guard since != nil || until != nil || !search.isEmpty else { return scoped }
        var matches = scoped.filter { entry in
            if let since, !(entry.timestamp.map { $0 >= since } ?? false) { return false }
            if let until, !(entry.timestamp.map { $0 < until } ?? false) { return false }
            return search.isEmpty || [entry.conversationID, entry.title ?? "", entry.project ?? "", entry.origin ?? ""]
                .contains { $0.localizedStandardContains(search) }
        }
        let indexed = Dictionary(scoped.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var included = Set(matches.map(\.id))
        for entry in matches where entry.parentConversationID != nil {
            var next = entry.parentConversationID
            while let parent = next {
                let key = ConversationKey(provider: entry.provider, conversationID: parent, origin: entry.origin)
                guard let ancestor = indexed[key], included.insert(key).inserted else { break }
                matches.append(ancestor)
                next = ancestor.parentConversationID
            }
        }
        return matches
    }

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

    mutating func merge(_ other: Self) {
        knownEvents += other.knownEvents
        missingEvents += other.missingEvents
        if let updated = adding(sum, other.sum) { sum = updated } else { overflowed = true }
        overflowed = overflowed || other.overflowed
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
    public private(set) var cacheHitRate: Double?
    public private(set) var cacheHitRateEvents = 0

    public init(_ records: [UsageRecord], pricing: PricingCatalog) {
        let prices = RecordPricing(pricing, records: records)
        var eligibleInput = MeasuredCount()
        var eligibleHits = MeasuredCount()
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
            cost.append(prices.estimate(record))
            if let input = record.tokens.input, let hit = record.tokens.cachedInput, hit <= input {
                eligibleInput.append(input)
                eligibleHits.append(hit)
                cacheHitRateEvents += 1
            }
        }
        if eligibleInput.sum > 0, !eligibleInput.overflowed, !eligibleHits.overflowed {
            cacheHitRate = Double(eligibleHits.sum) / Double(eligibleInput.sum)
        }
    }
}

struct ConversationHierarchy {
    private var parents: [ConversationKey: ConversationKey] = [:]
    private var roots: [ConversationKey: ConversationKey] = [:]

    init(_ records: [UsageRecord], inventory: [ConversationInventoryEntry], including: (UsageRecord) -> Bool = { _ in true }) {
        for entry in inventory {
            if let parent = entry.parentConversationID, parent != entry.conversationID {
                parents[entry.id] = ConversationKey(provider: entry.provider, conversationID: parent, origin: entry.origin)
            }
        }
        for record in records {
            if let parent = record.parentConversationID, parent != record.conversationID, including(record) {
                parents[record.conversation] = ConversationKey(provider: record.provider, conversationID: parent, origin: record.origin)
            }
        }
    }

    mutating func root(_ key: ConversationKey) -> ConversationKey {
        if let cached = roots[key] { return cached }
        var current = key
        var visited = Set<ConversationKey>()
        while let parent = parents[current], visited.insert(current).inserted {
            if let cached = roots[parent] { current = cached; break }
            current = parent
        }
        if visited.contains(current) { current = visited.min { $0.conversationID < $1.conversationID } ?? key }
        for member in visited { roots[member] = current }
        roots[key] = current
        return current
    }

    mutating func root(for row: UsageRecord) -> ConversationKey {
        if row.isAutomaticReview == true && row.parentConversationID == nil && parents[row.conversation] == nil {
            return ConversationKey(provider: row.provider, conversationID: "unlinked-reviews:" + (row.project ?? ""), origin: row.origin)
        }
        return root(row.conversation)
    }
}

public struct ConversationUsage: Identifiable, Sendable {
    public let id: ConversationKey
    public let title: String
    public let project: String?
    public let latest: Date?
    public let records: [UsageRecord]
    public let source: String?

    public let members: [ConversationKey]
    public let isUnlinkedReviewGroup: Bool

    public var models: [String] { Set(records.map(\.modelName)).sorted() }

    public static func matching(
        sessionID: String, records: [UsageRecord], inventory: [ConversationInventoryEntry]
    ) -> (records: [UsageRecord], inventory: [ConversationInventoryEntry]) {
        var hierarchy = ConversationHierarchy(records, inventory: inventory)
        return (records.filter { $0.conversationID == sessionID || $0.agentID == sessionID || hierarchy.root(for: $0).conversationID == sessionID },
                inventory.filter { $0.conversationID == sessionID || hierarchy.root($0.id).conversationID == sessionID })
    }

    public static func count(_ records: [UsageRecord], inventory: [ConversationInventoryEntry] = []) -> Int {
        var hierarchy = ConversationHierarchy(records, inventory: inventory)
        var keys = Set<ConversationKey>()
        for row in records where row.tokens.hasPositiveUsage { keys.insert(hierarchy.root(for: row)) }
        return keys.count
    }

    public static func group(_ records: [UsageRecord], inventory: [ConversationInventoryEntry] = []) -> [Self] {
        var hierarchy = ConversationHierarchy(records, inventory: inventory)
        let groups = Dictionary(grouping: records) { hierarchy.root(for: $0) }
        let listed = Dictionary(grouping: inventory) { hierarchy.root($0.id) }
        return groups.compactMap { key, events -> Self? in
            let measured = Set(events.lazy.filter { $0.tokens.hasPositiveUsage }.map(\.memberKey))
            guard !measured.isEmpty else { return nil }
            let ordered = events.filter { measured.contains($0.memberKey) }.sorted(by: UsageRecord.isNewer)
            let entries = listed[key] ?? []
            let entry = entries.first { $0.id == key }
            // An unmeasured coordinator can supply the family's title and project.
            let main = events.first { $0.conversation == key && $0.agentID == nil && $0.title?.nilIfEmpty != nil }
                ?? events.first { $0.conversation == key && $0.agentID == nil }
            let reviewGroup = main == nil && !ordered.isEmpty && ordered.allSatisfy { $0.isAutomaticReview == true }
            let parentName = ordered.lazy.compactMap(\.parentTitle).first { !$0.isEmpty }
            let title = entry?.title?.nilIfEmpty ?? main?.title?.nilIfEmpty ?? parentName
                ?? (reviewGroup ? "Automatic reviews" : ordered.first(where: { $0.conversation == key && $0.title?.nilIfEmpty != nil })?.title)
                ?? key.conversationID
            var members = measured.filter { $0 != key }.sorted { $0.conversationID < $1.conversationID }
            if measured.contains(key) { members.insert(key, at: 0) }
            let memberActivity = entries.lazy.filter { measured.contains($0.id) }.compactMap(\.timestamp).max()
            return Self(id: key, title: title, project: entry?.project?.nilIfEmpty ?? main?.project ?? ordered.lazy.compactMap(\.project).first,
                        latest: [ordered.first?.timestamp, memberActivity].compactMap { $0 }.max(),
                        records: ordered, source: entry?.source ?? ordered.lazy.compactMap(\.source).first ?? entries.first?.source,
                        members: members, isUnlinkedReviewGroup: reviewGroup)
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
