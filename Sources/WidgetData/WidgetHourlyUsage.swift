import Foundation

/// A compact sample lets a widget advance its rolling boundary between app refreshes.
public struct WidgetUsageSample: Codable, Equatable, Sendable {
    public let date: Date
    public let tokens: Int64?
    public let cost: Double?

    public init(date: Date, tokens: Int64?, cost: Double?) {
        self.date = date
        self.tokens = tokens
        self.cost = cost
    }

    public init(from decoder: Decoder) throws {
        var values = try decoder.unkeyedContainer()
        date = try values.decode(Date.self)
        tokens = try values.decode(Int64?.self)
        cost = try values.decode(Double?.self)
    }

    public func encode(to encoder: Encoder) throws {
        var values = encoder.unkeyedContainer()
        try values.encode(date)
        try values.encode(tokens)
        try values.encode(cost)
    }
}

public struct WidgetSampleSeries: Codable, Equatable, Sendable {
    public let provider: String
    public let origin: String?
    public let model: String?
    public let samples: [WidgetUsageSample]

    public init(provider: String, origin: String?, model: String?, samples: [WidgetUsageSample]) {
        self.provider = provider
        self.origin = origin
        self.model = model
        self.samples = samples
    }
}

public extension UsageWidgetSnapshot {
    func hourlyModels(in interval: DateInterval, host: String, provider: String?) -> [UsageWidgetModelDay] {
        struct Bucket {
            var events = 0
            var total: Int64? = 0
            var measured = 0
            var cost: Double = 0
            var priced = 0

            mutating func add(_ sample: WidgetUsageSample) {
                events += 1
                if let tokens = sample.tokens {
                    measured += 1
                    if let current = total {
                        let result = current.addingReportingOverflow(tokens)
                        total = result.overflow ? nil : result.partialValue
                    }
                }
                if let amount = sample.cost {
                    priced += 1
                    cost += amount
                }
            }
        }
        var result: [UsageWidgetModelDay] = []
        for series in recentUsage ?? [] where Self.includes(series.origin, in: host) && (provider == nil || series.provider == provider) {
            var buckets: [Int: Bucket] = [:]
            for sample in series.samples where sample.date >= interval.start && sample.date < interval.end {
                let hour = Int(sample.date.timeIntervalSince(interval.start) / 3600)
                buckets[hour, default: Bucket()].add(sample)
            }
            for (hour, bucket) in buckets {
                result.append(UsageWidgetModelDay(day: interval.start.addingTimeInterval(Double(hour) * 3600),
                    provider: series.provider, model: series.model, total: bucket.measured > 0 ? bucket.total : nil,
                    events: bucket.events, totalEvents: bucket.measured,
                    cost: bucket.priced > 0 && bucket.cost.isFinite ? bucket.cost : nil, pricedEvents: bucket.priced,
                    origin: series.origin))
            }
        }
        return result
    }
}
