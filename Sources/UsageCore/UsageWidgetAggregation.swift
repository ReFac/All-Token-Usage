import Foundation
import WidgetData

public extension UsageSnapshot {
    func widgetSnapshot(now: Date = Date(), calendar: Calendar = .current) -> UsageWidgetSnapshot {
        let today = calendar.startOfDay(for: now)
        let first = calendar.date(byAdding: .day, value: -364, to: today) ?? today
        let measured = records.filter { row in
            guard row.origin == nil, let timestamp = row.timestamp else { return false }
            return timestamp >= first && timestamp <= now && settings.sourcePreference(for: row.provider).mode != .removed
        }
        struct DayKey: Hashable {
            let day: Date
            let provider: Provider
        }
        let groups = Dictionary(grouping: measured) { event in
            DayKey(day: calendar.startOfDay(for: event.timestamp ?? now), provider: event.provider)
        }.sorted { lhs, rhs in
            if lhs.key.day != rhs.key.day { return lhs.key.day > rhs.key.day }
            return lhs.key.provider.rawValue < rhs.key.provider.rawValue
        }
        let inventory = conversationInventory.filter { $0.origin == nil }
        var roots: [String: ConversationKey] = [:]
        for family in ConversationUsage.group(measured, inventory: inventory) {
            for event in family.records where event.tokens.hasPositiveUsage { roots[event.id] = family.id }
        }
        func amount(_ count: MeasuredCount) -> Int64? {
            count.knownEvents > 0 && !count.overflowed ? count.sum : nil
        }
        func dollars(_ cost: CostSummary) -> Double? {
            guard cost.pricedEvents > 0 else { return nil }
            let numeric = NSDecimalNumber(decimal: cost.estimatedUSD).doubleValue
            return numeric.isFinite ? numeric : nil
        }
        let days = groups.map { key, events in
            let summary = UsageSummary(events, pricing: pricing)
            return UsageWidgetDay(day: key.day, provider: key.provider.rawValue, total: amount(summary.total),
                                  input: amount(summary.input), output: amount(summary.output), events: summary.eventCount,
                                  conversationCount: Set(events.compactMap { roots[$0.id] }).count,
                                  totalEvents: summary.total.knownEvents, cost: dollars(summary.cost), pricedEvents: summary.cost.pricedEvents)
        }
        let models = groups.flatMap { key, events in
            Dictionary(grouping: events, by: \.model).sorted { ($0.key ?? "") < ($1.key ?? "") }.map { model, events in
                let summary = UsageSummary(events, pricing: pricing)
                return UsageWidgetModelDay(day: key.day, provider: key.provider.rawValue, model: model,
                                           total: amount(summary.total), events: summary.eventCount, totalEvents: summary.total.knownEvents,
                                           cost: dollars(summary.cost), pricedEvents: summary.cost.pricedEvents)
            }
        }
        let quotas = QuotaMenuData.trackedGroups(snapshot: self, settings: settings).flatMap(\.rows).map { row in
            let account = row.status
            return UsageWidgetAccount(provider: account.provider.rawValue, planName: account.planName, windows: account.windows.map {
                UsageWidgetWindow(name: $0.name, usedPercent: $0.usedPercent, resetsAt: $0.resetsAt,
                                  remainingAmount: $0.remainingAmount, limitAmount: $0.limitAmount, unit: $0.unit)
            }, checkedAt: account.checkedAt, accountName: row.label)
        }
        return UsageWidgetSnapshot(generatedAt: now, days: days, models: models, accounts: quotas,
                                   glass: settings.appearance(for: .widgets) == .glass,
                                   darkAppearance: settings.theme(for: .widgets).prefersDark,
                                   language: settings.language.locale.identifier)
    }
}
