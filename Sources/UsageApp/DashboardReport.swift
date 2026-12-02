import SwiftUI
import UsageCore

extension EnvironmentValues {
    @Entry var dashboardWindowVisible = true
}

/// Builds analytics away from the UI thread. Only the currently visible report is retained.
/// A refresh keeps the last result visible, but switching host or period never shows the old scope.
struct PreparedUsageView<Scope: Equatable & Sendable, Result: Sendable, Content: View>: View {
    let scope: Scope
    let revision: Int?
    let prepare: @Sendable () throws -> Result
    @ViewBuilder let content: (Result) -> Content

    @Environment(\.dashboardWindowVisible) private var windowVisible

    private struct Request: Equatable {
        let visible: Bool
        let scope: Scope
        let revision: Int?
    }
    @State private var completed: (Request, Result)?

    var body: some View {
        let request = Request(visible: windowVisible, scope: scope, revision: revision)
        Group {
            if let completed, completed.0.scope == scope { content(completed.1) }
            else { ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity) }
        }
        .task(id: request) {
            guard request.visible else { completed = nil; return }
            guard completed?.0 != request else { return }
            let work = Task.detached(priority: .userInitiated, operation: prepare)
            do {
                let result = try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
                try Task.checkCancellation()
                completed = (request, result)
            } catch is CancellationError { } catch { assertionFailure(String(describing: error)) }
        }
        .onDisappear { completed = nil }
    }
}

struct DashboardScope: Equatable, Sendable {
    let provider: Provider?
    let origin: UsageOrigin
    let window: UsageWindow
    let from: Date?
    let until: Date?
    let day: Date
    let calendar: Calendar
    let excluded: UsageSourceExclusions
    var project: HistoryProjectKey? = nil

    func includes(_ provider: Provider, origin host: String?) -> Bool {
        (self.provider == nil || self.provider == provider) && origin.includes(host)
            && excluded.includes(provider, origin: host)
    }

    func records(in snapshot: UsageSnapshot) -> [UsageRecord] {
        let rows: [UsageRecord]
        if provider == nil, origin == .all, excluded.isEmpty, from == nil, until == nil {
            rows = snapshot.records
        } else {
            rows = snapshot.records.filter { row in
                guard includes(row.provider, origin: row.origin) else { return false }
                if let from, row.timestamp.map({ $0 >= from }) != true { return false }
                if let until, row.timestamp.map({ $0 < until }) != true { return false }
                return true
            }
        }
        guard let project else { return rows }
        return conversations(in: snapshot, records: rows).filter { HistoryProjectKey($0) == project }.flatMap(\.records)
    }

    func conversations(in snapshot: UsageSnapshot, records: [UsageRecord]) -> [ConversationUsage] {
        let inventory = snapshot.conversationInventory.filter { includes($0.provider, origin: $0.origin) }
        return ConversationUsage.group(records, inventory: inventory)
    }
}

struct DashboardOverviewScope: Equatable, Sendable {
    let selection: DashboardScope
    let sections: Set<DashboardSectionID>
    let months: Int
    let language: AppLanguage
}

struct DashboardOverviewReport: Sendable {
    let revision: Int?
    var summary = UsageSummary([], pricing: PricingCatalog())
    var eventCount = 0
    var conversationCount = 0
    var modelCount = 0
    var activeDays = 0
    var distribution: [TokenSeries: Double] = [:]
    var providers: [Provider: ProviderCardData] = [:]
    var projects: [UsageBreakdown] = []
    var models: [UsageBreakdown] = []
    var costs: [ModelSpend] = []
    var recent: [RecentConversationRow] = []
    var activity: [Date: MeasuredCount] = [:]
    var activityRecords: [UsageRecord] = []
    var chart: UsageChartBuckets?

    init(scope: DashboardOverviewScope, snapshot: UsageSnapshot) throws {
        revision = snapshot.usageRevision
        let selection = scope.selection
        let sections = scope.sections
        let records = selection.records(in: snapshot)
        eventCount = records.count
        try Task.checkCancellation()
        if sections.contains(.usageSummary) {
            summary = UsageSummary(records, pricing: snapshot.pricing)
            if selection.provider == nil {
                var days: Set<DateInterval> = []
                var previous: DateInterval?
                for row in records {
                    guard let date = row.timestamp, !contains(previous, date) else { continue }
                    previous = selection.calendar.dateInterval(of: .day, for: date)
                    if let previous { days.insert(previous) }
                }
                activeDays = days.count
            }
        }
        if sections.contains(.recentConversations) || sections.contains(.activitySummary)
            || (selection.provider != nil && sections.contains(.usageSummary)) {
            try Task.checkCancellation()
            let conversations = selection.conversations(in: snapshot, records: records)
            conversationCount = conversations.count
            if sections.contains(.recentConversations) {
                recent = conversations.prefix(5).map { RecentConversationRow($0, language: scope.language, pricing: snapshot.pricing) }
            }
        }
        if sections.contains(.activitySummary) { modelCount = Set(records.lazy.compactMap(\.model)).count }
        if sections.contains(.tokenDistribution) {
            distribution = records.reduce(into: [:]) { totals, row in
                for kind in TokenSeries.allCases {
                    if let count = kind.count(row.tokens) { totals[kind, default: 0] += count }
                }
            }
        }
        try Task.checkCancellation()
        if sections.contains(.providers) {
            for (provider, group) in Dictionary(grouping: records, by: \.provider) {
                providers[provider] = ProviderCardData(provider: provider, records: group, pricing: snapshot.pricing)
            }
        }
        if sections.contains(.byModel) {
            models = Dictionary(grouping: records, by: \.model).map { name, events in
                UsageBreakdown(id: name.map { "model:\($0)" } ?? "unknown",
                               title: name ?? scope.language.text("Unknown model", "未知模型"), events: events)
            }
        }
        try Task.checkCancellation()
        if sections.contains(.byProject) {
            projects = Dictionary(grouping: records) { HistoryProjectKey(path: $0.project, origin: $0.origin) }.map { key, events in
                UsageBreakdown(id: key.stableID, title: key.title(scope.language), detail: key.filterTitle(scope.language),
                               project: key, events: events, pricing: snapshot.pricing)
            }
        }
        if sections.contains(.modelCosts) { costs = ModelSpend.group(records, pricing: snapshot.pricing) }
        try Task.checkCancellation()
        let day = selection.day
        let calendar = selection.calendar
        if sections.contains(.dailyActivity) {
            let start = UsageTimeGrouping.activityCalendarStart(months: scope.months, through: day, calendar: calendar)
            let earliest = min(day, max(start, selection.from.map { calendar.startOfDay(for: $0) } ?? start))
            let rollingEnd = selection.window == .last24h ? selection.until : nil
            let grouping = rollingEnd.map { UsageTimeGrouping(rollingDayEnding: $0, calendar: calendar) }
                ?? UsageTimeGrouping(timestamps: [], start: earliest, end: day, calendar: calendar)
            let hours = selection.window.requiresHourlyChart || (selection.window == .custom && selection.from.map { calendar.isDate($0, inSameDayAs: day) } == true)
            activity = grouping.activity(in: records, granularity: hours ? .hour : .day)
            activityRecords = records
        }
        if sections.contains(.dailyUsage) {
            let start = selection.window == .all ? UsageTimeGrouping.recentDayStart(dayCount: 30, through: day, calendar: calendar) : selection.from
            chart = try UsageChartBuckets(records: records, start: start, end: day, calendar: calendar, rollingEnd: selection.window == .last24h ? selection.until : nil)
        }
    }
}

private func contains(_ bucket: DateInterval?, _ date: Date) -> Bool {
    guard let bucket else { return false }
    return date >= bucket.start && date < bucket.end
}

struct UsageChartBuckets: Sendable {
    typealias Bucket = (interval: DateInterval, amounts: [TokenSeries: Double])
    let grouping: UsageTimeGrouping
    let daily: [Bucket]
    let hourly: [Bucket]

    init(records: [UsageRecord], start: Date?, end: Date, calendar: Calendar = .current, rollingEnd: Date? = nil) throws {
        let grouping = rollingEnd.map { UsageTimeGrouping(rollingDayEnding: $0, calendar: calendar) }
            ?? UsageTimeGrouping(timestamps: [], start: start, end: end, calendar: calendar)
        self.grouping = grouping
        var days: [DateInterval: [TokenSeries: Double]] = [:]
        var hours: [DateInterval: [TokenSeries: Double]] = [:]
        var currentDay: DateInterval?
        var currentHour: DateInterval?
        for (index, record) in records.enumerated() {
            if index.isMultiple(of: 1024) { try Task.checkCancellation() }
            guard let date = record.timestamp, date >= grouping.domain.start, date < grouping.domain.end else { continue }
            if !contains(currentDay, date) { currentDay = grouping.interval(containing: date, granularity: .day) }
            if !contains(currentHour, date) { currentHour = grouping.interval(containing: date, granularity: .hour) }
            for series in TokenSeries.allCases {
                guard let count = series.count(record.tokens), count > 0 else { continue }
                if let currentDay { days[currentDay, default: [:]][series, default: 0] += count }
                if let currentHour { hours[currentHour, default: [:]][series, default: 0] += count }
            }
        }
        daily = days.sorted { $0.key.start < $1.key.start }.map { ($0.key, $0.value) }
        hourly = hours.sorted { $0.key.start < $1.key.start }.map { ($0.key, $0.value) }
    }
}

struct ModelSpend: Identifiable, Sendable {
    struct Key: Hashable, Sendable {
        let name: String?
        let vendor: String?
    }
    let id: Key
    let latest: Date?
    let providers: String
    let cost: CostSummary

    static func group(_ records: [UsageRecord], pricing: PricingCatalog) -> [Self] {
        Dictionary(grouping: records) { Key(name: $0.model, vendor: $0.modelVendor) }.map { key, events in
            Self(id: key, latest: events.lazy.compactMap(\.timestamp).max(),
                 providers: Set(events.lazy.map { $0.provider.name }).sorted().joined(separator: " · "),
                 cost: UsageSummary(events, pricing: pricing).cost)
        }.sorted { left, right in
            if left.latest != right.latest { return (left.latest ?? .distantPast) > (right.latest ?? .distantPast) }
            return [left.id.name ?? "", left.id.vendor ?? ""].lexicographicallyPrecedes([right.id.name ?? "", right.id.vendor ?? ""])
        }
    }
}

struct HistoryReport: Sendable {
    let revision: Int?
    let pricing: PricingCatalog
    let projects: [HistoryProjectGroup]
    let models: [ConversationKey: [String]]
    let titles: [ConversationKey: ConversationInventoryEntry]
    init(scope: DashboardScope, snapshot: UsageSnapshot) {
        revision = snapshot.usageRevision
        pricing = snapshot.pricing
        let items = scope.conversations(in: snapshot, records: scope.records(in: snapshot))
        projects = HistoryProjectGroup.group(items)
        models = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0.knownModelNames) })
        titles = Dictionary(snapshot.conversationInventory.map { ($0.id, $0) }, uniquingKeysWith: { first, second in
            (first.timestamp ?? .distantPast) >= (second.timestamp ?? .distantPast) ? first : second
        })
    }
}

struct UsageDetailReport: Sendable {
    let summary: UsageSummary
    let models: [ModelUsageRow]
    let members: [ConversationKey: UsageDetailReport]
    let title: String?

    init(_ records: [UsageRecord], pricing: PricingCatalog, withMembers: Bool = false, key: ConversationKey? = nil) {
        title = key.flatMap { key in records.lazy.compactMap(\.title).first { !$0.isEmpty && $0 != key.conversationID } }
        summary = UsageSummary(records, pricing: pricing)
        models = ModelUsageRow.group(records, pricing: pricing)
        members = withMembers ? Dictionary(grouping: records, by: \.memberKey).mapValues { Self($0, pricing: pricing, key: $0.first?.memberKey) } : [:]
    }
}

struct ProviderCardData: Identifiable, Sendable {
    let provider: Provider
    let hasData: Bool
    let summary: UsageSummary
    var id: Provider { provider }

    init(provider: Provider, records: [UsageRecord], pricing: PricingCatalog) {
        self.provider = provider
        hasData = !records.isEmpty
        summary = UsageSummary(records, pricing: pricing)
    }
}
