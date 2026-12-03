import Foundation
import WidgetData

public struct OfficialRate: Codable, Equatable, Identifiable, Sendable {
    public let vendor: String
    public let model: String
    public let input: Decimal
    public let output: Decimal
    public let cacheRead: Decimal?
    public let cacheWrite: Decimal?
    public let longCacheWrite: Decimal?
    public let minimumInput: Int64
    public let offPeak: OffPeakPrice?

    public var id: String { "\(vendor):\(model):\(minimumInput)" }

    public init(
        vendor: String, model: String, input: Decimal, output: Decimal, cacheRead: Decimal? = nil,
        cacheWrite: Decimal? = nil, longCacheWrite: Decimal? = nil, minimumInput: Int64 = 0,
        offPeak: OffPeakPrice? = nil
    ) {
        self.vendor = vendor
        self.model = model
        self.input = input
        self.output = output
        self.cacheRead = cacheRead
        self.cacheWrite = cacheWrite
        self.longCacheWrite = longCacheWrite
        self.minimumInput = minimumInput
        self.offPeak = offPeak
    }

    func estimate(_ record: UsageRecord) -> Decimal? {
        struct Request: Encodable {
            let rate: OfficialRate
            let record: UsageRecord
        }
        return NativeUsageAnalysis.result("rate", Request(rate: self, record: record), as: String.self)
            .flatMap(NativeUsageAnalysis.decimal)
    }
}

public struct OfficialPriceSource: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public let name: String
    public let url: URL
    public var rates: [OfficialRate] = []
    public var fetchedAt: Date?
    public var message: String?

    public var displayName: String { id == "cursor" ? Provider.cursor.name : name }
}

public struct PricingCatalog: Codable, Equatable, Sendable {
    public private(set) var sources: [OfficialPriceSource] = PricingFeed.sources
    public private(set) var lastAttemptAt: Date?

    // Runtime-only costs are tied to the usage and price revisions loaded by the engine.
    var preparedCosts: [String: Decimal]?
    private enum CodingKeys: String, CodingKey { case sources, lastAttemptAt }
    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.sources == rhs.sources && lhs.lastAttemptAt == rhs.lastAttemptAt
    }

    public init() {}

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let cached = try values.decodeIfPresent([OfficialPriceSource].self, forKey: .sources) ?? []
        sources = PricingFeed.sources.map { configured in
            guard let entry = cached.first(where: { $0.id == configured.id }) else { return configured }
            var merged = configured
            merged.rates = entry.rates
            merged.fetchedAt = entry.fetchedAt
            merged.message = entry.message
            return merged
        }
        sources += cached.filter { entry in !PricingFeed.sources.contains { $0.id == entry.id } }
        lastAttemptAt = try values.decodeIfPresent(Date.self, forKey: .lastAttemptAt)
    }

    public var rates: [OfficialRate] { sources.flatMap(\.rates) }

    mutating func apply(_ results: [OfficialPriceSource], attempt: Date) {
        preparedCosts = nil
        for var source in results {
            if let prior = sources.first(where: { $0.id == source.id }) {
                let lostOffPeak = source.id == "deepseek" && !source.rates.isEmpty
                    && !source.rates.contains { $0.offPeak != nil }
                    && prior.rates.contains { $0.offPeak != nil }
                if source.rates.isEmpty || lostOffPeak {
                    source.rates = prior.rates
                    source.fetchedAt = prior.fetchedAt
                    if lostOffPeak {
                        source.message = "Could not refresh the official off-peak tariff."
                    }
                }
            }
            if let index = sources.firstIndex(where: { $0.id == source.id }) {
                sources[index] = source
            } else {
                sources.append(source)
            }
        }
        lastAttemptAt = attempt
    }

    func estimate(_ record: UsageRecord) -> Decimal? {
        RecordPricing(self, records: [record]).estimate(record)
    }
}

struct RecordPricing {
    private let costs: [String: Decimal]

    init(_ catalog: PricingCatalog, records: [UsageRecord]) {
        if let existing = catalog.preparedCosts {
            costs = existing
            return
        }
        struct Request: Encodable {
            let catalog: PricingCatalog
            let records: [UsageRecord]
        }
        guard !records.isEmpty, catalog.sources.contains(where: { !$0.rates.isEmpty }),
              let values = NativeUsageAnalysis.result("prices", Request(catalog: catalog, records: records), as: [String?].self),
              values.count == records.count else {
            costs = [:]
            return
        }
        var result: [String: Decimal] = [:]
        for (row, value) in zip(records, values) {
            if let amount = value.flatMap(NativeUsageAnalysis.decimal) { result[row.id] = amount }
        }
        costs = result
    }

    func estimate(_ record: UsageRecord) -> Decimal? {
        record.reportedCostUSD ?? costs[record.id]
    }
}

public extension UsageSnapshot {
    func estimatedSpend(origin: UsageOrigin, exclusions: UsageSourceExclusions, interval: DateInterval?) -> CostSummary {
        let prices = RecordPricing(pricing, records: records)
        var cost = CostSummary()
        for (index, row) in records.enumerated() {
            if index.isMultiple(of: 256), Task.isCancelled { break }
            guard origin.includes(row), exclusions.includes(row) else { continue }
            if let interval, !(row.timestamp.map { $0 >= interval.start && $0 < interval.end } ?? false) { continue }
            cost.append(prices.estimate(row))
        }
        return cost
    }
}

public struct CostSummary: Codable, Sendable {
    public private(set) var estimatedUSD: Decimal = 0
    public private(set) var pricedEvents = 0
    public private(set) var unpricedEvents = 0

    mutating func append(_ amount: Decimal?) {
        if let amount {
            estimatedUSD += amount
            pricedEvents += 1
        } else {
            unpricedEvents += 1
        }
    }

    public var text: String { formatted(locale: .current) }

    public func formatted(locale: Locale) -> String {
        guard pricedEvents > 0 else { return "—" }
        return USDDisplay.format(estimatedUSD, locale: locale)
    }
}

enum PricingFeed {
    static let sources = [
        source("openai", "OpenAI", "https://developers.openai.com/api/docs/pricing"),
        source("anthropic", "Anthropic", "https://platform.claude.com/docs/en/about-claude/pricing.md"),
        source("xai", "xAI", "https://docs.x.ai/developers/pricing"),
        source("google", "Google Gemini", "https://aistudio.google.com/docs/pricing.md"),
        source("cursor", Provider.cursor.name, "https://docs.grok.com/build/agents-window/models-and-pricing"),
        source("zai", "GLM · Z.ai", "https://docs.z.ai/guides/overview/pricing"),
        source("minimax", "MiniMax", "https://platform.minimax.io/docs/pricing/overview.md"),
        source("moonshot", "Kimi · Moonshot AI", "https://platform.kimi.ai/docs/pricing/chat"),
        source("deepseek", "DeepSeek", "https://api-docs.deepseek.com/quick_start/pricing/"),
        source("mimo", "Xiaomi MiMo", "https://mimo.mi.com/docs/en-US/price/pay-as-you-go"),
        source("muse", "Muse · Meta", "https://dev.meta.ai/docs/pricing-rate-limits"),
    ]

    private static func source(_ id: String, _ name: String, _ url: String) -> OfficialPriceSource {
        OfficialPriceSource(id: id, name: name, url: URL(string: url)!)
    }


}

enum PricingParser {
    static func parse(_ page: String, vendor: String, asOf: Date = Date()) -> [OfficialRate] {
        guard let data = RustCollector.run(["__parse-prices", vendor, asOf.ISO8601Format()], stdin: Data(page.utf8)) else { return [] }
        return (try? JSONDecoder().decode([OfficialRate].self, from: data)) ?? []
    }

    static func modelID(_ text: String) -> String {
        let raw = text.lowercased().split(separator: "/").last.map(String.init) ?? text.lowercased()
        var name = raw.replacingOccurrences(of: #"\s*\((?:deprecated|retired|limited availability)[^)]*\).*"#,
                                             with: "", options: .regularExpression)
        name = name.replacingOccurrences(of: #"[^a-z0-9.\-]+"#, with: "-", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        if name.hasPrefix("claude-") { name = name.replacingOccurrences(of: ".", with: "-") }
        return name
    }
}
