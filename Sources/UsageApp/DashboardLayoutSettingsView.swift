import SwiftUI
import UsageCore

struct DashboardLayoutSettingsView: View {
    @Bindable var model: UsageAppModel

    private var l: AppLanguage { model.language }
    private var scope: DashboardLayoutScope { model.dashboardLayoutScope }
    private var preferences: DashboardDisplayPreferences { model.settings.dashboardDisplay }
    private var layout: DashboardLayoutPreferences { preferences.layout(for: scope) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 10) {
                Text(l.text("Activity calendar", "活动日历")).font(.headline)
                ActivityCalendarSpanPicker(model: model).frame(maxWidth: 320)
                Text(l.text("Applies to the menu bar and the All Time view in Overview.",
                            "适用于菜单栏及概览的“全部时间”视图。"))
                    .font(.caption).foregroundStyle(.secondary)
            }
            .dashboardPanel()
            appearance
            modules
                .disabled(!preferences.enabled)
        }
    }

    private var appearance: some View {
        VStack(alignment: .leading, spacing: 12) {
            Toggle(l.text("Use custom dashboard layouts", "使用自定义仪表盘布局"), isOn: Binding(
                get: { preferences.enabled },
                set: { enabled in model.modifySettings { $0.dashboardDisplay.enabled = enabled } }
            ))
            .font(.headline)
            .toggleStyle(.switch)

            Divider()

            Picker(l.text("Dashboard view", "仪表盘视图"), selection: $model.dashboardLayoutScope) {
                Text(DashboardLayoutScope.overall.layoutTitle(l)).tag(DashboardLayoutScope.overall)
                Text(DashboardLayoutScope.provider.layoutTitle(l)).tag(DashboardLayoutScope.provider)
            }
            .pickerStyle(.segmented)
            .frame(maxWidth: 440)

            VStack(alignment: .leading, spacing: 10) {
                Picker(l.text("Density", "显示密度"), selection: Binding(
                    get: { layout.density },
                    set: { value in updateLayout { $0.density = value } }
                )) {
                    Text(l.text("Comfortable", "宽松")).tag(DashboardLayoutDensity.comfortable)
                    Text(l.text("Compact", "紧凑")).tag(DashboardLayoutDensity.compact)
                }
                .frame(maxWidth: 300)

                Picker(l.text("Columns", "栏数"), selection: Binding(
                    get: { layout.columns },
                    set: { value in updateLayout { $0.columns = value } }
                )) {
                    Text(l.text("Automatic", "自动")).tag(DashboardLayoutColumns.automatic)
                    Text(l.text("One column", "单栏")).tag(DashboardLayoutColumns.single)
                    Text(l.text("Two columns", "双栏")).tag(DashboardLayoutColumns.double)
                }
                .frame(maxWidth: 300)

                if layout.columns != .single {
                    Text(l.text("Wide sections span both columns. Narrow windows stack sections in a single column.",
                                "较宽的模块跨两栏显示。窗口较窄时，模块以单栏排列。"))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .disabled(!preferences.enabled)
        }
        .dashboardPanel()
    }

    private var modules: some View {
        let ordered = layout.orderedSections(in: scope)
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(l.text("Dashboard sections", "仪表盘模块")).font(.headline)
                Spacer()
                Button(l.text("Reset this layout", "恢复此布局的默认设置")) { updateLayout { $0 = .init() } }
                    .disabled(layout == DashboardLayoutPreferences())
                    .help(l.text("Restore the default layout for \(scope.layoutTitle(l)).",
                                 "恢复“\(scope.layoutTitle(l))”的默认布局。"))
            }
            ForEach(Array(ordered.enumerated()), id: \.element) { index, section in
                Divider()
                module(section, first: index == ordered.startIndex, last: index == ordered.count - 1)
            }
        }
        .dashboardPanel()
    }

    private func module(_ section: DashboardSectionID, first: Bool, last: Bool) -> some View {
        let title = section.layoutTitle(l)
        return HStack(spacing: 10) {
            Image(systemName: section.layoutIcon)
                .foregroundStyle(.secondary)
                .frame(width: 19)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).fontWeight(.medium)
                if section == .cursorAccount {
                    Text(l.text("Shown when viewing local Grok Build data.", "查看本机 Grok Build 数据时显示。"))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 10)
            Toggle(l.text("Show \(title)", "显示\(title)"), isOn: Binding(
                get: { layout.visibleSections(in: scope).contains(section) },
                set: { visible in
                    let scope = self.scope
                    updateLayout { layout in
                        var hidden = Set(layout.hiddenSections)
                        if visible { hidden.remove(section) }
                        else { hidden.insert(section) }
                        layout.hiddenSections = layout.orderedSections(in: scope).filter(hidden.contains)
                    }
                }
            ))
            .labelsHidden()
            .toggleStyle(.switch)
            .controlSize(.small)
            .help(l.text("Show \(title)", "显示\(title)"))
            moveButton(section, direction: -1).disabled(first)
            moveButton(section, direction: 1).disabled(last)
        }
        .padding(.vertical, 2)
    }

    private func moveButton(_ section: DashboardSectionID, direction: Int) -> some View {
        let title = section.layoutTitle(l)
        let action = direction < 0 ? l.text("Move \(title) up", "上移\(title)") : l.text("Move \(title) down", "下移\(title)")
        return Button {
            let scope = self.scope
            updateLayout { layout in
                var sections = layout.orderedSections(in: scope)
                guard let current = sections.firstIndex(of: section), sections.indices.contains(current + direction) else { return }
                sections.swapAt(current, current + direction)
                let standardOrder = DashboardLayoutPreferences().orderedSections(in: scope)
                layout.sectionOrder = sections == standardOrder ? [] : sections
            }
        } label: {
            Label(action, systemImage: direction < 0 ? "chevron.up" : "chevron.down")
                .labelStyle(.iconOnly)
                .frame(width: 22, height: 24)
        }
        .buttonStyle(.borderless)
        .accessibilityLabel(action)
        .help(action)
    }

    private func updateLayout(_ update: (inout DashboardLayoutPreferences) -> Void) {
        let scope = self.scope
        model.modifySettings { settings in
            var layout = settings.dashboardDisplay.layout(for: scope)
            update(&layout)
            settings.dashboardDisplay.setLayout(layout, for: scope)
        }
    }
}

extension DashboardLayoutScope {
    func layoutTitle(_ l: AppLanguage) -> String {
        switch self {
        case .overall: l.text("All CLIs", "所有 CLI")
        case .provider: l.text("Individual CLI views", "单个 CLI 视图")
        }
    }
}

extension DashboardSectionID {
    func layoutTitle(_ l: AppLanguage) -> String {
        switch self {
        case .activitySummary: l.text("Activity summary", "活动摘要")
        case .usageSummary: l.text("Usage summary", "用量概要")
        case .dailyActivity: l.text("Daily activity", "每日活动")
        case .tokenDistribution: l.text("Token distribution", "Token 分布")
        case .providers: l.text("CLI overview", "CLI 概览")
        case .dailyUsage: l.text("Daily usage", "每日用量")
        case .byModel: l.text("Usage by model", "按模型统计")
        case .byProject: l.text("Usage by project", "按项目统计")
        case .subscriptionQuota: l.text("Remaining plan allowance", "套餐剩余额度")
        case .cursorAccount: l.text("Grok Build account usage", "Grok Build 账户用量")
        case .modelCosts: l.text("Estimated cost by model", "各模型预估成本")
        case .recentConversations: l.text("Recent conversations", "最近对话")
        }
    }

    var layoutIcon: String {
        switch self {
        case .activitySummary: "gauge.with.dots.needle.50percent"
        case .usageSummary: "chart.bar.xaxis"
        case .dailyActivity: "calendar"
        case .tokenDistribution: "chart.donut"
        case .providers: "terminal"
        case .dailyUsage: "chart.line.uptrend.xyaxis"
        case .byModel: "cpu"
        case .byProject: "folder"
        case .subscriptionQuota: "gauge.with.dots.needle.50percent"
        case .cursorAccount: "person.crop.circle"
        case .modelCosts: "dollarsign.circle"
        case .recentConversations: "bubble.left.and.bubble.right"
        }
    }
}
