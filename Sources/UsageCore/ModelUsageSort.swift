import Foundation

public enum ModelUsageSort: String, CaseIterable, Codable, Identifiable, Sendable {
    case tokens, cost, cacheHitRate, name, recent, input, output, cacheHit, cacheMiss, cacheWrite, cacheTokens, reasoning, events
    public var id: Self { self }
    public var defaultAscending: Bool { self == .name }
}

public struct ModelUsageSortValue: Sendable {
    let name: String?
    let provider: Provider?
    let vendor: String?
    let summary: UsageSummary
    let latest: Date?

    public init(name: String?, provider: Provider?, vendor: String?, summary: UsageSummary, latest: Date?) {
        self.name = name
        self.provider = provider
        self.vendor = vendor
        self.summary = summary
        self.latest = latest
    }

    public func precedes(_ other: Self, by field: ModelUsageSort, ascending: Bool) -> Bool {
        func compare<T: Comparable>(_ a: T?, _ b: T?) -> Bool? {
            switch (a, b) {
            case let (a?, b?) where a != b: return ascending ? a < b : b < a
            case (_?, nil): return true
            case (nil, _?): return false
            default: return nil
            }
        }
        func measured(_ value: MeasuredCount) -> Int64? {
            value.knownEvents > 0 && !value.overflowed ? value.sum : nil
        }
        func cost(_ value: UsageSummary) -> Decimal? {
            value.cost.pricedEvents > 0 ? value.cost.estimatedUSD : nil
        }
        let ordered: Bool? = switch field {
        case .tokens: compare(measured(summary.total), measured(other.summary.total))
        case .input: compare(measured(summary.input), measured(other.summary.input))
        case .output: compare(measured(summary.output), measured(other.summary.output))
        case .cacheHit: compare(measured(summary.cacheHit), measured(other.summary.cacheHit))
        case .cacheMiss: compare(measured(summary.cacheMiss), measured(other.summary.cacheMiss))
        case .cacheWrite: compare(measured(summary.cacheWrite), measured(other.summary.cacheWrite))
        case .cacheTokens: compare(measured(summary.cacheTokens), measured(other.summary.cacheTokens))
        case .reasoning: compare(measured(summary.reasoning), measured(other.summary.reasoning))
        case .events: compare(summary.eventCount, other.summary.eventCount)
        case .cost: compare(cost(summary), cost(other.summary))
        case .cacheHitRate: compare(summary.cacheHitRate, other.summary.cacheHitRate)
        case .recent: compare(latest, other.latest)
        case .name: compare(name?.lowercased(), other.name?.lowercased())
        }
        if let ordered { return ordered }
        return [name ?? "", provider?.rawValue ?? "", vendor ?? ""]
            .lexicographicallyPrecedes([other.name ?? "", other.provider?.rawValue ?? "", other.vendor ?? ""])
    }
}
