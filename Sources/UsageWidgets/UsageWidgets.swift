import SwiftUI
import WidgetKit

enum WidgetSnapshotReader {
    static func read() -> UsageWidgetSnapshot? {
        try? UsageWidgetSnapshot.load(from: UsageWidgetSnapshot.storageDirectory())
    }
}

struct UsageWidgetEntry: TimelineEntry {
    var date: Date
    let period: WidgetPeriod
    let provider: String?
    let host: WidgetHostEntity
    let accent: WidgetAccent
    let appearance: WidgetAppearance
    let data: UsageWidgetSnapshot?
    let isPlaceholder: Bool
    var material: WidgetMaterial = .app
    var quotaLayout: QuotaWidgetLayout = .automatic
    var speed: WidgetSpeedSnapshot?
}

struct UsageTimelineProvider<Options: WidgetOptions>: AppIntentTimelineProvider {
    typealias Intent = Options

    func placeholder(in context: Context) -> UsageWidgetEntry {
        entry(.init(), data: nil, placeholder: true)
    }

    func snapshot(for configuration: Options, in context: Context) async -> UsageWidgetEntry {
        let data = WidgetSnapshotReader.read()
        return entry(configuration, data: data, placeholder: data == nil && context.isPreview)
    }

    func timeline(for configuration: Options, in context: Context) async -> Timeline<UsageWidgetEntry> {
        let value = entry(configuration, data: WidgetSnapshotReader.read(), placeholder: false)
        if Options.self == OutputSpeedConfiguration.self {
            let next = value.date.addingTimeInterval(WidgetSpeedSnapshot.refreshInterval)
            if let speed = value.speed, speed.expiresAt > value.date {
                var expired = value
                expired.date = speed.expiresAt
                expired.speed = nil
                return Timeline(entries: [value, expired], policy: .after(next))
            }
            return Timeline(entries: [value], policy: .after(next))
        }
        if value.period == .last24h {
            // Shift the range even if the app publishes no new events. WidgetKit can render
            // the next hour of entries without repeatedly launching the extension.
            let step: TimeInterval = 15 * 60
            let entries = (0..<4).map { index in
                var entry = value
                entry.date = value.date.addingTimeInterval(Double(index) * step)
                return entry
            }
            return Timeline(entries: entries, policy: .after(value.date.addingTimeInterval(4 * step)))
        }
        let nextDay = Calendar.current.nextDate(after: value.date, matching: DateComponents(hour: 0), matchingPolicy: .nextTime)
        var nextRefresh = nextDay ?? value.date.addingTimeInterval(3_600)
        if Options.self == QuotaConfiguration.self {
            let expiration = value.data?.quotaAccounts(for: value.host.id).filter { value.provider == nil || $0.provider == value.provider }
                .flatMap(\.windows).compactMap(\.resetsAt).filter { $0 > value.date }.min()
            if let expiration { nextRefresh = min(nextRefresh, expiration) }
        }
        return Timeline(entries: [value], policy: .after(nextRefresh))
    }

    private func entry(_ config: Options, data: UsageWidgetSnapshot?, placeholder: Bool) -> UsageWidgetEntry {
        let speed = !placeholder && Options.self == OutputSpeedConfiguration.self
            ? try? WidgetSpeedSnapshot.load(from: UsageWidgetSnapshot.storageDirectory()) : nil
        return UsageWidgetEntry(date: Date(), period: config.period, provider: config.provider?.providerID, host: config.host ?? .local,
                                accent: config.accent, appearance: config.appearance, data: data, isPlaceholder: placeholder, material: config.material,
                                quotaLayout: (config as? QuotaConfiguration)?.quotaLayout ?? .automatic, speed: speed)
    }
}

@main
struct UsageWidgets: WidgetBundle {
    var body: some Widget {
        TokenTotalsWidget()
        ActivityCalendarWidget()
        UsageOverviewWidget()
        TopModelsWidget()
        AccountQuotaWidget()
        OutputTokenSpeedWidget()
    }
}

struct TokenTotalsWidget: Widget {
    var body: some WidgetConfiguration { usageConfiguration(for: .totals) }
}

struct UsageOverviewWidget: Widget {
    var body: some WidgetConfiguration { usageConfiguration(for: .overview) }
}

struct TopModelsWidget: Widget {
    var body: some WidgetConfiguration { usageConfiguration(for: .models) }
}

@MainActor
private func usageConfiguration(for layout: WidgetLayout) -> some WidgetConfiguration {
    AppIntentConfiguration(kind: layout.identifier, intent: UsageConfiguration.self, provider: UsageTimelineProvider<UsageConfiguration>()) {
        UsageWidgetView(entry: $0, layout: layout)
    }
    .configurationDisplayName(layout.title)
    .description(layout.description)
    .supportedFamilies(layout.families)
    .containerBackgroundRemovable(false)
}

struct ActivityCalendarWidget: Widget {
    private let layout = WidgetLayout.activity

    var body: some WidgetConfiguration {
        AppIntentConfiguration(kind: layout.identifier, intent: ActivityConfiguration.self, provider: UsageTimelineProvider<ActivityConfiguration>()) {
            UsageWidgetView(entry: $0, layout: layout)
        }
        .configurationDisplayName(layout.title)
        .description(layout.description)
        .supportedFamilies(layout.families)
        .containerBackgroundRemovable(false)
    }
}

struct AccountQuotaWidget: Widget {
    private let layout = WidgetLayout.quota

    var body: some WidgetConfiguration {
        AppIntentConfiguration(kind: layout.identifier, intent: QuotaConfiguration.self, provider: UsageTimelineProvider<QuotaConfiguration>()) {
            UsageWidgetView(entry: $0, layout: layout)
        }
        .configurationDisplayName(layout.title)
        .description(layout.description)
        .supportedFamilies(layout.families)
        .containerBackgroundRemovable(false)
    }
}

struct OutputTokenSpeedWidget: Widget {
    private let layout = WidgetLayout.speed

    var body: some WidgetConfiguration {
        AppIntentConfiguration(kind: layout.identifier, intent: OutputSpeedConfiguration.self,
                               provider: UsageTimelineProvider<OutputSpeedConfiguration>()) {
            UsageWidgetView(entry: $0, layout: layout)
        }
        .configurationDisplayName(layout.title)
        .description(layout.description)
        .supportedFamilies(layout.families)
        .containerBackgroundRemovable(false)
    }
}

enum WidgetLayout: String {
    case totals, activity, overview, models, quota, speed

    var identifier: String {
        switch self {
        case .quota: UsageWidgetSnapshot.quotaKind
        case .speed: WidgetSpeedSnapshot.kind
        default: "io.github.clis-token-usage.widgets." + rawValue
        }
    }

    var title: LocalizedStringResource {
        switch self {
        case .totals: "Token totals"
        case .activity: "Activity calendar"
        case .overview: "Usage overview"
        case .models: "Top models"
        case .quota: "Plan quota"
        case .speed: "Output token speed"
        }
    }

    var description: LocalizedStringResource {
        switch self {
        case .totals: "See token totals and measured cost with a daily trend."
        case .activity: "See active days and token usage on a calendar."
        case .overview: "See daily token usage, estimated costs, and the model mix."
        case .models: "See the most-used models for your selected period."
        case .quota: "See reported plan allowances and their reset times."
        case .speed: "See the latest measured CLI output speed in tokens per second."
        }
    }

    var families: [WidgetFamily] {
        switch self {
        case .totals, .models, .speed: [.systemSmall, .systemMedium]
        case .activity: [.systemMedium, .systemLarge]
        case .overview: [.systemMedium, .systemLarge, .systemExtraLarge]
        case .quota: [.systemSmall, .systemMedium, .systemLarge]
        }
    }

    func deepLink(provider: String?, host: WidgetHostEntity, period: WidgetPeriod) -> URL? {
        var components = URLComponents()
        components.scheme = "clis-token-usage"
        components.host = switch self {
        case .quota: "quota"
        case .speed: "speed"
        default: "dashboard"
        }
        var items = [URLQueryItem(name: "host", value: host.id)]
        if components.host == "dashboard", period != .halfYear {
            items.append(URLQueryItem(name: "period", value: period.rawValue))
        }
        if let provider { items.append(URLQueryItem(name: "provider", value: provider)) }
        components.queryItems = items
        return components.url
    }
}
