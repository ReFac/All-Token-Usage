import Foundation
import WidgetData

/// Only the compact series survive a refresh. Account polls can reuse them.
public struct WidgetUsageCache: Sendable {
    fileprivate struct Key: Equatable, Sendable {
        let revision: Int
        let day: Date
        let calendar: Calendar
        let exclusions: UsageSourceExclusions
    }
    fileprivate var key: Key?
    fileprivate var days: [UsageWidgetDay] = []
    fileprivate var models: [UsageWidgetModelDay] = []
    fileprivate var recentUsage: [WidgetSampleSeries] = []
    fileprivate var measuredAt = Date.distantPast
    fileprivate var nextEvent = Date.distantFuture

    public init() {}
}

private struct WidgetBucket {
    var total = MeasuredCount()
    var cost = CostSummary()
    var events = 0

    mutating func add(_ tokens: Int64?, amount: Decimal?) {
        total.append(tokens)
        cost.append(amount)
        events += 1
    }

    var dollars: Double? {
        guard cost.pricedEvents > 0 else { return nil }
        let numeric = NSDecimalNumber(decimal: cost.estimatedUSD).doubleValue
        return numeric.isFinite ? numeric : nil
    }
}

private extension MeasuredCount {
    var widgetAmount: Int64? { knownEvents > 0 && !overflowed ? sum : nil }
}

private struct WidgetSeriesKey: Hashable {
    let provider: String
    let origin: String?
    let model: String?
}

private struct WidgetDayKey: Hashable {
    let day: Date
    let provider: Provider
    let origin: String?
}

private struct WidgetDayBucket {
    var all = WidgetBucket()
    var input = MeasuredCount()
    var output = MeasuredCount()
    var roots: Set<ConversationKey> = []
    var models: [String?: WidgetBucket] = [:]

    mutating func add(_ row: UsageRecord, amount: Decimal?, root: ConversationKey?) {
        let tokens = row.tokens.resolvedTotal
        all.add(tokens, amount: amount)
        input.append(row.tokens.input)
        output.append(row.tokens.output)
        if let root { roots.insert(root) }
        models[row.model, default: WidgetBucket()].add(tokens, amount: amount)
    }
}

public extension UsageSnapshot {
    func widgetSnapshot(now: Date = Date(), calendar: Calendar = .current) -> UsageWidgetSnapshot {
        var cache = WidgetUsageCache()
        return widgetSnapshot(now: now, calendar: calendar, cache: &cache)
    }

    func widgetSnapshot(now: Date = Date(), calendar: Calendar = .current, cache: inout WidgetUsageCache) -> UsageWidgetSnapshot {
        let today = calendar.startOfDay(for: now)
        let exclusions = UsageSourceExclusions(snapshot: self, settings: settings)
        let key = usageRevision.map { WidgetUsageCache.Key(revision: $0, day: today, calendar: calendar, exclusions: exclusions) }
        if key == nil || cache.key != key || now < cache.measuredAt || now >= cache.nextEvent {
            let first = calendar.date(byAdding: .day, value: -364, to: today) ?? today
            var hierarchy = ConversationHierarchy(records, inventory: conversationInventory) { row in
                guard let date = row.timestamp else { return false }
                return date >= first && date <= now && exclusions.includes(row)
            }
            let prices = RecordPricing(pricing, records: records)
            var groups: [WidgetDayKey: WidgetDayBucket] = [:]
            let recentStart = min(today, now.addingTimeInterval(-86400))
            var recent: [WidgetSeriesKey: [WidgetUsageSample]] = [:]
            var nextEvent = Date.distantFuture
            // History is normally newest first. Reuse the civil day for its adjacent events.
            var dayInterval: DateInterval?
            for row in records {
                guard let date = row.timestamp, date >= first, exclusions.includes(row) else { continue }
                guard date <= now else { nextEvent = min(nextEvent, date); continue }
                if dayInterval.map({ date >= $0.start && date < $0.end }) != true {
                    dayInterval = calendar.dateInterval(of: .day, for: date)
                }
                let day = dayInterval?.start ?? calendar.startOfDay(for: date)
                let bucket = WidgetDayKey(day: day, provider: row.provider, origin: row.origin)
                let root = row.tokens.hasPositiveUsage ? hierarchy.root(for: row) : nil
                let amount = prices.estimate(row)
                groups[bucket, default: WidgetDayBucket()].add(row, amount: amount, root: root)
                if date >= recentStart {
                    let series = WidgetSeriesKey(provider: row.provider.rawValue, origin: row.origin, model: row.model)
                    let cost = amount.map { NSDecimalNumber(decimal: $0).doubleValue }
                    recent[series, default: []].append(WidgetUsageSample(date: date, tokens: row.tokens.resolvedTotal,
                                                                        cost: cost.flatMap { $0.isFinite ? $0 : nil }))
                }
            }
            let ordered = groups.sorted { lhs, rhs in
                if lhs.key.day != rhs.key.day { return lhs.key.day > rhs.key.day }
                if lhs.key.provider != rhs.key.provider { return lhs.key.provider.rawValue < rhs.key.provider.rawValue }
                return (lhs.key.origin ?? "") < (rhs.key.origin ?? "")
            }
            cache.days = ordered.map { key, value in
                UsageWidgetDay(day: key.day, provider: key.provider.rawValue, total: value.all.total.widgetAmount,
                               input: value.input.widgetAmount, output: value.output.widgetAmount, events: value.all.events,
                               conversationCount: value.roots.count, totalEvents: value.all.total.knownEvents,
                               cost: value.all.dollars, pricedEvents: value.all.cost.pricedEvents, origin: key.origin)
            }
            cache.models = ordered.flatMap { key, value in
                value.models.sorted { ($0.key ?? "") < ($1.key ?? "") }.map { model, group in
                    UsageWidgetModelDay(day: key.day, provider: key.provider.rawValue, model: model,
                                        total: group.total.widgetAmount, events: group.events, totalEvents: group.total.knownEvents,
                                        cost: group.dollars, pricedEvents: group.cost.pricedEvents, origin: key.origin)
                }
            }
            cache.recentUsage = recent.map { key, values in
                WidgetSampleSeries(provider: key.provider, origin: key.origin, model: key.model, samples: values)
            }.sorted { ($0.provider, $0.origin ?? "", $0.model ?? "") < ($1.provider, $1.origin ?? "", $1.model ?? "") }
            cache.measuredAt = now
            cache.nextEvent = nextEvent
            cache.key = key
        }
        func quotas(_ scope: UsageOrigin) -> [UsageWidgetAccount] {
            QuotaMenuData.trackedGroups(snapshot: self, settings: settings, origin: scope).flatMap(\.rows).map { row in
                let account = row.status
                let origin: String? = if case .remote(let host) = row.host { host } else { nil }
                let windows = QuotaMenuData.orderedWindows(account, now: now, preference: settings.menuBar.quotaWindowPreference)
                return UsageWidgetAccount(provider: account.provider.rawValue, planName: account.planName, windows: windows.map {
                    UsageWidgetWindow(name: $0.name, usedPercent: $0.usedPercent, resetsAt: $0.resetsAt,
                                      remainingAmount: $0.remainingAmount, limitAmount: $0.limitAmount, unit: $0.unit)
                }, checkedAt: account.checkedAt, accountName: row.label, origin: origin)
            }
        }
        let hosts = remoteOrigins
        let scopes: [UsageOrigin] = hosts.isEmpty ? [] : [.all] + hosts.map(UsageOrigin.remote)
        let quotaScopes = Dictionary(uniqueKeysWithValues: scopes.map { ($0.storageValue, quotas($0)) })
        return UsageWidgetSnapshot(generatedAt: now, days: cache.days, models: cache.models, accounts: quotas(.local),
                                   glass: settings.appearance(for: .widgets).isGlass,
                                   darkAppearance: settings.theme(for: .widgets).prefersDark,
                                   language: settings.language.locale.identifier,
                                   remoteHosts: hosts.isEmpty ? nil : hosts, quotaScopes: quotaScopes.isEmpty ? nil : quotaScopes,
                                   monochromeLogos: settings.providerLogoStyle == .monochrome ? true : nil,
                                   clearGlass: settings.appearance(for: .widgets) == .clearGlass ? true : nil, recentUsage: cache.recentUsage)
    }
}
