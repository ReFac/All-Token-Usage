import SwiftUI
import UsageCore

struct MenuBarSettingsView: View {
    let model: UsageAppModel

    private var l: AppLanguage { model.language }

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
                Picker(l.text("Status item label", "状态栏标签"), selection: preference(\.label)) {
                    ForEach(MenuBarLabelStyle.allCases, id: \.self) { label in Text(label.title(l)).tag(label) }
                }
                Picker(l.text("Quota layout", "配额布局"), selection: preference(\.density)) {
                    ForEach(MenuBarDensity.allCases, id: \.self) { density in Text(density.title(l)).tag(density) }
                }
                Picker(l.text("Quota percentage", "配额百分比"), selection: preference(\.measure)) {
                    ForEach(MenuBarMeasure.allCases, id: \.self) { measure in Text(measure.title(l)).tag(measure) }
                }
                Picker(l.text("Quota sort", "配额排序"), selection: preference(\.order)) {
                    ForEach(MenuBarOrder.allCases, id: \.self) { order in Text(order.title(l)).tag(order) }
                }
            }
            .dashboardPanel()

            VStack(alignment: .leading, spacing: 11) {
                HStack {
                    Text(l.text("Provider visibility and order", "服务商显示与顺序")).font(.headline)
                    Spacer()
                    Button(l.text("Reset", "恢复默认")) {
                        model.modifySettings {
                            $0.providerOrder = nil
                            $0.menuBar.visibleProviders = nil
                        }
                    }
                    .disabled(model.settings.providerOrder == nil && model.settings.menuBar.visibleProviders == nil)
                }
                Toggle(l.text("Show configured accounts automatically", "自动显示已配置账户"), isOn: Binding(
                    get: { model.settings.menuBar.visibleProviders == nil },
                    set: { automatic in
                        model.modifySettings { settings in
                            settings.menuBar.visibleProviders = automatic ? nil : settings.orderedProviders
                        }
                    }
                ))
                Text(l.text("Configured order also applies to the dashboard and provider settings.",
                            "服务商顺序也适用于面板与服务商设置。"))
                    .font(.caption).foregroundStyle(.secondary)
                ForEach(Array(model.settings.orderedProviders.enumerated()), id: \.element) { position, provider in
                    Divider()
                    providerRow(provider, position: position)
                }
            }
            .dashboardPanel()
        }
    }

    private func providerRow(_ provider: Provider, position: Int) -> some View {
        HStack(spacing: 9) {
            ProviderMark(provider: provider)
            Text(provider.name).fontWeight(.medium)
            Spacer()
            Toggle(l.text("Show \(provider.name)", "显示 \(provider.name)"), isOn: visibility(provider))
                .labelsHidden().toggleStyle(.switch).controlSize(.small)
                .disabled(model.settings.menuBar.visibleProviders == nil)
                .help(l.text("Show \(provider.name) in the menu bar", "在菜单栏显示 \(provider.name)"))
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
                var providers = settings.orderedProviders
                guard providers.indices.contains(target), providers.indices.contains(position) else { return }
                providers.swapAt(position, target)
                settings.providerOrder = providers
            }
        } label: {
            Label(title, systemImage: change < 0 ? "chevron.up" : "chevron.down").labelStyle(.iconOnly)
        }
        .buttonStyle(.borderless)
        .help(title)
        .disabled(!model.settings.orderedProviders.indices.contains(target))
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
            Label(Self.todayTokens(model, compact: true), systemImage: "chart.bar.xaxis")
                .accessibilityLabel(l.text("Today's tokens", "今日 Token") + " " + Self.todayTokens(model, compact: false))
        case .quota:
            Label(quotaLabel, systemImage: "gauge.with.dots.needle.50percent")
                .accessibilityLabel(l.text("Account quota", "账户配额") + " " + quotaLabel)
        }
    }

    private var quotaLabel: String {
        let options = model.settings.menuBar
        let selected = Set(options.visibleProviders ?? model.settings.orderedProviders)
        let accounts = Dictionary(model.snapshot.accounts.map { ($0.provider, $0) }, uniquingKeysWith: { current, _ in current })
        let now = Date()
        for provider in model.settings.orderedProviders where selected.contains(provider) {
            guard let window = accounts[provider]?.windows.filter({ $0.resetsAt.map { $0 > now } ?? true })
                .max(by: { $0.usedPercent < $1.usedPercent }) else { continue }
            let used = min(100, max(0, window.usedPercent))
            let percent = (options.measure == .used ? used : 100 - used) / 100
            return provider.name + " " + percent.formatted(.percent.precision(.fractionLength(0...1)).locale(l.locale))
        }
        return "—"
    }

    static func todayTokens(_ model: UsageAppModel, compact: Bool) -> String {
        let calendar = Calendar.current
        let visible = Set(model.settings.menuBar.visibleProviders ?? model.settings.orderedProviders)
        var total: Int64 = 0
        var known = false
        var partial = false
        for record in model.snapshot.records where visible.contains(record.provider) && record.timestamp.map(calendar.isDateInToday) == true {
            guard let count = record.tokens.resolvedTotal else {
                partial = true
                continue
            }
            let (sum, overflow) = total.addingReportingOverflow(count)
            if overflow { return "—" }
            total = sum
            known = true
        }
        guard known else { return "—" }
        let style = IntegerFormatStyle<Int64>.number.locale(model.language.locale)
        return total.formatted(compact ? style.notation(.compactName) : style) + (partial ? " +" : "")
    }
}

extension MenuBarLabelStyle {
    func title(_ l: AppLanguage) -> String {
        switch self {
        case .iconOnly: l.text("Icon only", "仅图标")
        case .tokensToday: l.text("Today's tokens", "今日 Token")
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
        case .configured: l.text("Configured order", "自定义顺序")
        case .mostUsed: l.text("Most used", "已用比例最高")
        case .nearestReset: l.text("Next reset", "最早重置")
        case .name: l.text("Name", "名称")
        }
    }
}
