import SwiftUI
import UsageCore

struct MenuBarSettingsView: View {
    let model: UsageAppModel

    private var l: AppLanguage { model.language }
    private var namedProviders: [Provider] {
        model.settings.orderedMenuBarProviders.filter { model.snapshot.showsAccountNames(for: $0) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text(l.text("Menu bar appearance", "菜单栏外观")).font(.headline)
                    Spacer()
                    MenuBarStatusLabel(model: model)
                        .font(.system(.callout, design: .monospaced))
                        .padding(.vertical, 5).padding(.horizontal, 9)
                        .background(.quaternary.opacity(0.65), in: RoundedRectangle(cornerRadius: 7))
                        .help(l.text("Menu bar preview", "菜单栏预览"))
                }
                Toggle(l.text("Show menu bar icon", "显示菜单栏图标"), isOn: Binding(
                    get: { model.settings.showMenuBar },
                    set: { enabled in model.modifySettings { $0.showMenuBar = enabled } }
                ))
                Toggle(l.text("Show plan quotas", "显示套餐配额"), isOn: preference(\.showsPlanQuota))
                HStack {
                    let title = l.text("Preferred quota window", "优先显示的配额周期")
                    Text(title)
                    Spacer()
                    Picker(title, selection: preference(\.quotaWindowPreference)) {
                        Text(l.text("5 hours", "5 小时")).tag(QuotaWindowPreference.fiveHour)
                        Text(l.text("Other periods", "其他周期")).tag(QuotaWindowPreference.other)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(maxWidth: 210)
                }
                .help(l.text("Applies to the menu bar, dashboard and quota widget. If the preferred period is unavailable, another reported limit is shown.",
                             "适用于菜单栏、仪表盘和配额小组件。没有所选周期时，会显示其他可用的配额。"))
                Picker(l.text("Menu tab", "菜单标签页"), selection: preference(\.preferredTab)) {
                    ForEach(MenuBarTab.allCases) { tab in Text(tab.title(l)).tag(tab) }
                }
                .disabled(!model.settings.menuBar.showsPlanQuota)
                Picker(l.text("Status item label", "状态栏标签"), selection: preference(\.label)) {
                    ForEach(MenuBarLabelStyle.allCases, id: \.self) { label in Text(label.title(l)).tag(label) }
                }
                Toggle(l.text("Show multiple accounts in the status item", "在状态栏显示多个账户"),
                       isOn: preference(\.showsMultipleAccountLabels))
                    .disabled(!model.settings.menuBar.showsPlanQuota || model.settings.menuBar.label != .quota)
                Group {
                    Picker(l.text("Plans host", "套餐主机"), selection: Binding(
                        get: { model.menuPlanHost }, set: { model.menuPlanHost = $0 }
                    )) {
                        ForEach(model.menuPlanHosts, id: \.self) { origin in Text(origin.title(l)).tag(origin) }
                    }
                    Picker(l.text("Quota layout", "配额布局"), selection: preference(\.density)) {
                        ForEach(MenuBarDensity.allCases, id: \.self) { density in Text(density.title(l)).tag(density) }
                    }
                    Picker(l.text("Quota sort", "配额排序"), selection: preference(\.order)) {
                        ForEach(MenuBarOrder.allCases, id: \.self) { order in Text(order.title(l)).tag(order) }
                    }
                }
                .disabled(!model.settings.menuBar.showsPlanQuota)
            }
            .dashboardPanel()

            VStack(alignment: .leading, spacing: 10) {
                Text(l.text("Tokens tab", "用量标签页")).font(.headline)
                MenuTokenHostPicker(model: model)
                Toggle(l.text("Today, 7-day and 30-day totals", "今日、7 天和 30 天用量"), isOn: tokenSection(\.cards))
                Toggle(l.text("Activity calendar", "活动日历"), isOn: tokenSection(\.heatmap))
                ActivityCalendarSpanPicker(model: model).disabled(!model.settings.menuBar.tokenSections.heatmap)
                Toggle(l.text("Token trend", "Token 趋势"), isOn: tokenSection(\.trend))
                Toggle(l.text("Top models", "用量最多的模型"), isOn: tokenSection(\.models))
                Picker(l.text("Trend and model period", "趋势与模型时间范围"), selection: preference(\.tokenTrendRange)) {
                    ForEach(MenuTokenTrendRange.allCases) { range in Text(range.title(l)).tag(range) }
                }
                .disabled(!model.settings.menuBar.tokenSections.trend && !model.settings.menuBar.tokenSections.models)
            }
            .dashboardPanel()

            VStack(alignment: .leading, spacing: 11) {
                HStack {
                    Text(l.text("Provider visibility and order", "服务商显示与顺序")).font(.headline)
                    Spacer()
                    Button(l.text("Reset", "恢复默认")) {
                        model.modifySettings {
                            $0.menuBar.customOrder = nil
                            $0.menuBar.visibleProviders = nil
                        }
                    }
                    .disabled(model.settings.menuBar.customOrder == nil && model.settings.menuBar.visibleProviders == nil)
                }
                Text(l.text("The menu shows providers with quota polling enabled and a reported limit. Use the handles in the menu to arrange providers in Custom order.",
                            "菜单显示已启用配额检测且已报告额度的服务商。在自定义顺序下，拖动菜单中的手柄可调整顺序。"))
                    .font(.caption).foregroundStyle(.secondary)
                ForEach(Array(model.settings.orderedMenuBarProviders.enumerated()), id: \.element) { position, provider in
                    Divider()
                    providerRow(provider, position: position)
                }
            }
            .dashboardPanel()

            if !namedProviders.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    Text(l.text("Account display names", "账户显示名称")).font(.headline)
                    ForEach(namedProviders) { provider in
                        ForEach(model.snapshot.accountIdentities[provider] ?? []) { account in
                            HStack(spacing: 8) {
                                ProviderMark(provider: provider)
                                Text(provider.name).foregroundStyle(.secondary)
                                AccountRenameButton(
                                    model: model, provider: provider, profileID: account.profileID,
                                    name: model.snapshot.accountTitle(
                                        for: provider, profileID: account.profileID, settings: model.settings, language: l
                                    )
                                )
                            }
                        }
                    }
                }
                .dashboardPanel()
            }
        }
    }

    private func providerRow(_ provider: Provider, position: Int) -> some View {
        HStack(spacing: 9) {
            ProviderMark(provider: provider)
            Text(provider.name).fontWeight(.medium)
            Spacer()
            Toggle(l.text("Show \(provider.name) quotas", "显示 \(provider.name) 配额"), isOn: visibility(provider))
                .labelsHidden().toggleStyle(.switch).controlSize(.small)
                .disabled(!model.settings.menuBar.showsPlanQuota)
                .help(l.text("Show \(provider.name) quotas in the menu bar", "在菜单栏显示 \(provider.name) 配额"))
            moveButton(provider, position: position, change: -1)
            moveButton(provider, position: position, change: 1)
        }
    }

    private func moveButton(_ provider: Provider, position: Int, change: Int) -> some View {
        let target = position + change
        let title = change < 0 ? l.text("Move \(provider.name) up", "向上移 \(provider.name)")
            : l.text("Move \(provider.name) down", "向下移 \(provider.name)")
        return Button {
            model.modifySettings { settings in
                let providers = settings.orderedMenuBarProviders
                guard providers.indices.contains(target) else { return }
                settings.moveMenuBarProvider(provider, toward: providers[target])
            }
        } label: {
            Label(title, systemImage: change < 0 ? "chevron.up" : "chevron.down").labelStyle(.iconOnly)
        }
        .buttonStyle(.borderless)
        .help(title)
        .disabled(!model.settings.orderedMenuBarProviders.indices.contains(target))
    }

    private func preference<Value>(_ path: WritableKeyPath<MenuBarPreferences, Value>) -> Binding<Value> {
        Binding(get: { model.settings.menuBar[keyPath: path] }, set: { value in
            model.modifySettings { $0.menuBar[keyPath: path] = value }
        })
    }

    private func visibility(_ provider: Provider) -> Binding<Bool> {
        Binding(get: { model.settings.menuBar.visibleProviders?.contains(provider) ?? true }, set: { visible in
            model.modifySettings { settings in
                var selected = Set(settings.menuBar.visibleProviders ?? settings.orderedProviders)
                if visible { selected.insert(provider) }
                else { selected.remove(provider) }
                settings.menuBar.visibleProviders = settings.orderedProviders.filter(selected.contains)
            }
        })
    }

    private func tokenSection(_ key: WritableKeyPath<MenuTokenSections, Bool>) -> Binding<Bool> {
        Binding(get: { model.settings.menuBar.tokenSections[keyPath: key] }, set: { value in
            model.modifySettings { $0.menuBar.tokenSections[keyPath: key] = value }
        })
    }
}

struct MenuTokenHostPicker: View {
    let model: UsageAppModel

    var body: some View {
        let l = model.language
        Picker(l.text("Host", "主机"), selection: Binding(
            get: { model.settings.menuBar.tokenUsageHost },
            set: { value in model.modifySettings { $0.menuBar.tokenUsageHost = value } }
        )) {
            ForEach(model.menuTokenHosts, id: \.self) { origin in
                Text(origin.title(l)).tag(origin)
            }
        }
    }
}

extension MenuBarTab {
    func title(_ l: AppLanguage) -> String {
        switch self {
        case .plans: l.text("Plans", "套餐")
        case .tokens: l.text("Tokens", "用量")
        }
    }
}

struct MenuBarStatusLabel: View {
    let model: UsageAppModel

    private var l: AppLanguage { model.language }
    private var title: String { l.text("Token Usage", "Token 用量") }

    var body: some View {
        switch model.settings.menuBar.label {
        case .iconOnly:
            Label(title, systemImage: "chart.bar.xaxis").labelStyle(.iconOnly)
        case .tokensToday:
            let host = model.settings.menuBar.tokenUsageHost
            Label(Self.todayTokens(model, compact: true, origin: host), systemImage: "chart.bar.xaxis")
                .accessibilityLabel(l.text("Today's tokens", "今日 Token") + " " + Self.todayTokens(model, compact: false, origin: host))
        case .spendToday, .spendTotal:
            MenuSpendLabel(model: model, allTime: model.settings.menuBar.label == .spendTotal)
        case .quota:
            if let quotaLabels {
                Label(quotaLabels.visible, systemImage: "gauge.with.dots.needle.50percent")
                    .accessibilityLabel(l.text("Account quota", "账户配额") + ", " + quotaLabels.accessible)
                    .help(quotaLabels.accessible)
            } else {
                Label(title, systemImage: "chart.bar.xaxis").labelStyle(.iconOnly)
            }
        }
    }

    private var quotaLabels: (visible: String, accessible: String)? {
        let now = Date()
        let groups = QuotaMenuData.groups(snapshot: model.snapshot, settings: model.settings, now: now, origin: model.menuPlanHost)
        let accounts = QuotaMenuData.statusAccounts(groups, showingMultiple: model.settings.menuBar.showsMultipleAccountLabels)
        let maxName = accounts.count > 1 ? 13 : 16
        let labels = accounts.compactMap { account -> (String, String)? in
            guard let window = QuotaMenuData.primaryWindow(account.status, now: now, preference: model.settings.menuBar.quotaWindowPreference) else { return nil }
            let name = account.label ?? account.status.provider.name
            let accessibleName = model.menuPlanHost == .all ? name + " · " + account.host.title(l) : name
            let short = name.count > maxName ? String(name.prefix(maxName - 1)) + "…" : name
            let usage = QuotaPresentation(language: l).percentage(window, measure: .used)
            let visible = [short, window.isFiveHour ? l.text("5h", "5小时") : nil, usage].compactMap { $0 }.joined(separator: " ")
            return (visible, accessibleName + " · " + l.quotaTitle(window.name) + " · " + l.text("used", "已用") + " " + usage)
        }
        guard !labels.isEmpty else { return nil }
        return (labels.map(\.0).joined(separator: " · "), labels.map(\.1).joined(separator: ", "))
    }

    static func todayTokens(_ model: UsageAppModel, compact: Bool, origin: UsageOrigin = .all) -> String {
        let total = model.snapshot.todayTokens(origin: origin, settings: model.settings)
        guard total.knownEvents > 0, !total.overflowed else { return "—" }
        let style = IntegerFormatStyle<Int64>.number.locale(model.language.locale)
        return total.sum.formatted(compact ? style.notation(.compactName) : style) + (total.missingEvents > 0 ? " +" : "")
    }
}

private struct MenuSpendLabel: View {
    let model: UsageAppModel
    let allTime: Bool
    @State private var result: (Key, CostSummary)?

    private struct Key: Equatable {
        let revision: Int
        let allTime: Bool
        let day: DateInterval
        let origin: UsageOrigin
        let exclusions: UsageSourceExclusions
    }

    var body: some View {
        let snapshot = model.snapshot
        let language = model.language
        let key = Key(revision: snapshot.usageRevision ?? model.tokenMenuRevision, allTime: allTime,
                      day: Calendar.current.dateInterval(of: .day, for: Date())!, origin: model.settings.menuBar.tokenUsageHost,
                      exclusions: UsageSourceExclusions(snapshot: snapshot, settings: model.settings))
        Group {
            if let (lastKey, cost) = result, lastKey == key, cost.pricedEvents > 0 {
                let amount = cost.estimatedUSD.formatted(.currency(code: "USD").precision(.fractionLength(2...6)).locale(language.locale))
                let spend = "≈" + amount + (cost.unpricedEvents > 0 ? "+" : "")
                Label(spend, systemImage: "dollarsign.circle")
                    .accessibilityLabel((allTime ? language.text("Total estimated token spend", "累计估算 Token 成本")
                                         : language.text("Today's estimated token spend", "今日估算 Token 成本")) + " " + spend)
            } else {
                Label(language.text("Token Usage", "Token 用量"), systemImage: "chart.bar.xaxis").labelStyle(.iconOnly)
            }
        }
        .task(id: key) {
            let work = Task.detached(priority: .utility) {
                snapshot.estimatedSpend(origin: key.origin, exclusions: key.exclusions, interval: key.allTime ? nil : key.day)
            }
            let cost = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
            if !Task.isCancelled { result = (key, cost) }
        }
    }
}

extension MenuBarLabelStyle {
    func title(_ l: AppLanguage) -> String {
        switch self {
        case .iconOnly: l.text("Icon only", "仅图标")
        case .tokensToday: l.text("Today's tokens", "今日 Token")
        case .spendToday: l.text("Today's estimated spend", "今日估算成本")
        case .spendTotal: l.text("Total estimated spend", "累计估算成本")
        case .quota: l.text("Account quota", "账户配额")
        }
    }
}

extension MenuBarDensity {
    func title(_ l: AppLanguage) -> String {
        switch self {
        case .compact: l.text("Compact", "精简")
        case .detailed: l.text("Detailed", "详细")
        }
    }
}

extension MenuBarMeasure {
    func title(_ l: AppLanguage) -> String {
        switch self {
        case .used: l.text("Used", "已用")
        case .remaining: l.text("Remaining", "剩余")
        }
    }
}

extension MenuBarOrder {
    func title(_ l: AppLanguage) -> String {
        switch self {
        case .configured: l.text("Custom order", "自定义顺序")
        case .mostUsed: l.text("Most used", "已用比例最高")
        case .nearestReset: l.text("Next reset", "最早重置")
        case .name: l.text("Name", "名称")
        }
    }
}
