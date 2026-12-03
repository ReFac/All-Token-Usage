import SwiftUI
import UsageCore

enum SettingsPage: String, CaseIterable, Codable, Identifiable {
    case general, layout, accounts, menuBar, sidebar, checks, remote, pricing
    var id: Self { self }

    func title(_ l: AppLanguage) -> String {
        switch self {
        case .general: l.text("General", "通用")
        case .layout: l.text("Layout", "布局")
        case .accounts: l.text("Accounts", "账户")
        case .menuBar: l.text("Menu bar", "菜单栏")
        case .sidebar: l.text("Sidebar", "侧栏")
        case .checks: l.text("Polling", "检测频率")
        case .remote: l.text("Remote hosts", "远程主机")
        case .pricing: l.text("Pricing", "价格")
        }
    }
}

struct PreferencesView: View {
    @Bindable var model: UsageAppModel
    @State private var search = ""
    @State private var destination: SettingsLocation?

    private var l: AppLanguage { model.language }

    var body: some View {
        ScrollViewReader { scroll in
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    pageHeading(l.text("Settings", "设置"), subtitle: l.text("Manage how All Token Usage runs and collects data.", "管理 All Token Usage 的运行与数据采集方式。"))
                    searchField
                    if search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        categories
                        section
                    } else {
                        searchResults
                    }
                    if let message = model.actionMessage {
                        Label(message, systemImage: "info.circle").font(.caption).foregroundStyle(.secondary)
                    }
                }
                .padding(28)
                .frame(maxWidth: 930)
                .frame(maxWidth: .infinity)
            }
            .onChange(of: destination) { _, location in
                if let location { scroll.scrollTo(location, anchor: .top) }
            }
        }
    }

    private var categories: some View {
        Picker(l.text("Settings section", "设置分类"), selection: $model.settingsPage) {
            ForEach(SettingsPage.allCases) { item in Text(item.title(l)).tag(item) }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .frame(maxWidth: 640)
    }

    @ViewBuilder private var section: some View {
        switch model.settingsPage {
        case .general: GeneralSettings(model: model)
        case .layout: DashboardLayoutSettingsView(model: model)
        case .accounts: AccountSettingsView(model: model).id(SettingsLocation.accounts)
        case .menuBar: MenuBarSettingsView(model: model)
        case .sidebar: SidebarSettingsView(model: model).id(SettingsLocation.sidebar)
        case .checks: polling
        case .remote: RemoteSettings(model: model).id(SettingsLocation.remote)
        case .pricing: PricingSettings(model: model).id(SettingsLocation.pricing)
        }
    }

    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
            TextField(l.text("Search settings", "搜索设置"), text: $search)
                .textFieldStyle(.plain)
                .onSubmit {
                    if let first = SettingsLocation.allCases.first(where: { $0.matches(search) }) {
                        open(first)
                    }
                }
            if !search.isEmpty {
                Button(l.text("Clear search", "清除搜索"), systemImage: "xmark.circle.fill") { search = "" }
                    .labelStyle(.iconOnly).buttonStyle(.borderless)
            }
        }
        .padding(9)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 7))
        .frame(maxWidth: 360)
        .onChange(of: search) { if !search.isEmpty { destination = nil } }
    }

    private var searchResults: some View {
        let hits = SettingsLocation.allCases.filter { $0.matches(search) }
        return VStack(alignment: .leading, spacing: 8) {
            if hits.isEmpty {
                Text(l.text("No settings found", "未找到设置")).foregroundStyle(.secondary)
            }
            ForEach(hits) { location in
                Button { open(location) } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(location.title(l)).fontWeight(.medium)
                            Text(location.page.title(l)).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Image(systemName: "chevron.right").foregroundStyle(.secondary)
                    }.padding(6).contentShape(Rectangle())
                }.buttonStyle(.plain)
            }
        }.dashboardPanel()
    }

    private func open(_ location: SettingsLocation) {
        if location == .liveSpeed { model.settingsHost = .local }
        model.settingsPage = location.page
        search = ""
        destination = location
    }

    private var polling: some View {
        let origin = model.settingsHost
        return VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 5) {
                    Text(l.text("Polling frequency", "检测频率")).font(.headline)
                    if origin != .local {
                        Text(l.text("Changes are saved on the selected SSH host.", "更改会保存到所选 SSH 主机。"))
                            .font(.callout).foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 5)
                SettingsHostPicker(model: model)
            }.id(SettingsLocation.polling)
            if origin == .local {
                LiveOutputSpeedPreferences(model: model).id(SettingsLocation.liveSpeed)
                BatchPollingControls(model: model)
                VStack(alignment: .leading, spacing: 12) {
                    Text(l.text("Per-CLI checks", "按 CLI 设置检测")).font(.headline)
                    ForEach(model.settings.orderedProviders) { provider in
                        Divider()
                        PollingRow(model: model, provider: provider)
                    }
                }
                .dashboardPanel()
            } else {
                SettingsHostAvailability(model: model, origin: origin)
                if origin == .all {
                    let detected = Set(model.settings.activeSources(in: model.snapshot, matchingOrigin: UsageOrigin.local.includes))
                    let providers = model.settings.orderedProviders.filter {
                        detected.contains($0) || model.settings.polling[$0.rawValue] != nil
                    }
                    HostedPollingCard(model: model, host: .local, providers: providers)
                }
                ForEach(model.settingsHosts, id: \.self) { host in
                    if case .remote(let name) = host, origin.includes(name) {
                        let details = model.snapshot.remoteHostSettings[name]
                        let installed = Set(model.snapshot.hostSources(for: host).map(\.provider))
                        let providers = model.settings.orderedProviders.filter {
                            installed.contains($0) || details?.polling[$0.rawValue] != nil
                        }
                        HostedPollingCard(model: model, host: host, providers: providers, checkedAt: details?.checkedAt)
                    }
                }
            }
        }
    }
}

private struct HostedPollingCard: View {
    let model: UsageAppModel
    let host: UsageOrigin
    let providers: [Provider]
    var checkedAt: Date?

    private var l: AppLanguage { model.language }

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack {
                Label(host.title(l), systemImage: "externaldrive").font(.headline).foregroundStyle(.primary)
                Spacer(minLength: 5)
                if let checkedAt {
                    Text(l.text("Checked", "检测于"))
                    Text(checkedAt, format: .dateTime.month(.abbreviated).day().hour().minute())
                }
            }
            .font(.caption).foregroundStyle(.secondary)
            LiveOutputSpeedPreferences(model: model, host: host).id(host)
            BatchPollingControls(model: model, host: host)
                .id(host)
            if providers.isEmpty {
                Text(l.text("No CLI settings detected", "未检测到 CLI 设置"))
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                ForEach(providers) { provider in
                    Divider()
                    PollingRow(model: model, provider: provider, host: host)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .dashboardPanel()
    }

}

private struct GeneralSettings: View {
    let model: UsageAppModel
    @State private var feed = ""

    private var l: AppLanguage { model.language }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 12) {
                Text(l.text("Appearance", "外观")).font(.headline)
                Picker(l.text("Language", "语言"), selection: setting(\.language)) {
                    Text(l.text("Match macOS", "跟随 macOS")).tag(AppLanguage.system)
                    Text("English").tag(AppLanguage.english)
                    Text("简体中文").tag(AppLanguage.simplifiedChinese)
                }
                .frame(maxWidth: 250)
                Divider()
                Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 9) {
                    GridRow {
                        Color.clear.frame(width: 0, height: 0)
                        Text(l.text("Theme", "主题"))
                        Text(l.text("Material", "材质"))
                    }
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                    ForEach(UsageSurface.allCases) { surface in
                        GridRow {
                            Text(surfaceTitle(surface))
                            themePicker(surface)
                            materialPicker(surface)
                        }
                    }
                }
                Divider()
                Picker(l.text("Provider icons", "服务商图标"), selection: setting(\.providerLogoStyle)) {
                    Text(l.text("Official logos", "官方标志")).tag(ProviderLogoStyle.official)
                    Text(l.text("Monochrome", "单色")).tag(ProviderLogoStyle.monochrome)
                }
                .frame(maxWidth: 250)
                HStack(spacing: 10) {
                    Text(l.text("App icon", "应用图标"))
                    Picker(l.text("App icon", "应用图标"), selection: setting(\.appIconStyle)) {
                        Text(l.text("Liquid Glass (Dark)", "液态玻璃（深色）")).tag(AppIconStyle.dark)
                        Text(l.text("Ceramic (Light)", "陶瓷玻璃（浅色）")).tag(AppIconStyle.light)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(maxWidth: 280)
                    if let preview = AppIconAsset.image(for: model.settings.appIconStyle) {
                        Image(nsImage: preview)
                            .resizable()
                            .interpolation(.high)
                            .frame(width: 24, height: 24)
                            .accessibilityHidden(true)
                    }
                }
                Toggle(l.text("Show menu bar icon", "显示菜单栏图标"), isOn: setting(\.showMenuBar))
                    .id(SettingsLocation.launch)
                Toggle(l.text("Keep Dock icon after closing the window", "关闭窗口后保留程序坞图标"), isOn: setting(\.showDock))
            }
            .dashboardPanel().id(SettingsLocation.appearance)

            VStack(alignment: .leading, spacing: 9) {
                Text(l.text("Terminal edition", "终端版")).font(.headline)
                Text(l.text("Run token-usage from ~/.local/bin in Terminal.", "在终端中运行 ~/.local/bin 下的 token-usage。"))
                    .foregroundStyle(.secondary)
                Button(l.text("Install Terminal command", "安装终端命令")) { model.installTerminal() }
                if let message = model.terminalMessage {
                    Text(message).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                }
            }
            .dashboardPanel().id(SettingsLocation.terminal)

            VStack(alignment: .leading, spacing: 9) {
                HStack {
                    Text(l.text("App updates", "应用更新")).font(.headline)
                    Spacer()
                    Text("v\(UpdateFeed.version)").monospacedDigit().foregroundStyle(.secondary)
                }
                Toggle(l.text("Automatically install GitHub updates", "自动安装 GitHub 更新"), isOn: Binding(
                    get: { model.settings.automaticUpdatesEnabled },
                    set: { enabled in model.modifySettings { $0.installUpdatesAutomatically = enabled } }
                ))
                HStack {
                    Button(l.text("Check for updates", "检查更新")) { model.checkForUpdate() }
                        .disabled(model.isCheckingUpdate || model.isInstallingUpdate)
                    Link(l.text("GitHub Releases", "GitHub 发行页"), destination: GitHubUpdates.releasesURL)
                    if model.isCheckingUpdate || model.isInstallingUpdate { ProgressView().controlSize(.small) }
                    if let message = model.updateMessage { Text(message).font(.caption).foregroundStyle(.secondary) }
                }
                if let release = model.availableUpdate {
                    HStack {
                        if release.canInstallDesktop {
                            Button(l.text("Install and relaunch", "安装并重新启动")) { model.installUpdate(release) }
                                .disabled(model.isInstallingUpdate)
                        }
                        Link(l.text("Version", "版本") + " " + release.version, destination: release.url)
                    }
                }
                DisclosureGroup(l.text("Custom release notice", "自定义版本通知")) {
                    HStack {
                        TextField(l.text("HTTPS update manifest URL", "HTTPS 更新清单网址"), text: $feed)
                            .onSubmit(saveFeed)
                        Button(l.text("Save", "保存"), action: saveFeed)
                            .disabled(feed == (model.settings.updateManifestURL?.absoluteString ?? ""))
                    }
                }
            }
            .dashboardPanel().id(SettingsLocation.updates)
        }
        .onAppear { feed = model.settings.updateManifestURL?.absoluteString ?? "" }
    }

    private func themePicker(_ surface: UsageSurface) -> some View {
        Picker(l.text("\(surfaceTitle(surface)) theme", "\(surfaceTitle(surface))主题"), selection: Binding(
            get: { model.settings.theme(for: surface) },
            set: { value in model.modifySettings { $0.setTheme(value, for: surface) } }
        )) {
            Text(l.text("Follow system", "跟随系统")).tag(DisplayTheme.system)
            Text(l.text("Light", "浅色")).tag(DisplayTheme.light)
            Text(l.text("Dark", "深色")).tag(DisplayTheme.dark)
        }
        .labelsHidden()
        .frame(width: 135)
    }

    private func materialPicker(_ surface: UsageSurface) -> some View {
        Picker(l.text("\(surfaceTitle(surface)) material", "\(surfaceTitle(surface))材质"), selection: Binding(
            get: { model.settings.appearance(for: surface) },
            set: { value in model.modifySettings { $0.setAppearance(value, for: surface) } }
        )) {
            Text(l.text("Standard", "标准")).tag(SurfaceAppearance.standard)
            Text(l.text("Liquid Glass", "液态玻璃")).tag(SurfaceAppearance.glass)
            Text(l.text("Clear Glass", "更透明的玻璃")).tag(SurfaceAppearance.clearGlass)
        }
        .labelsHidden()
        .frame(width: 135)
    }

    private func surfaceTitle(_ surface: UsageSurface) -> String {
        switch surface {
        case .app: l.text("Main window", "主窗口")
        case .menu: l.text("Menu bar", "菜单栏")
        case .sidebar: l.text("Sidebar", "侧栏")
        case .widgets: l.text("Widgets", "小组件")
        }
    }

    private func setting<Value>(_ path: WritableKeyPath<AppSettings, Value>) -> Binding<Value> {
        Binding(get: { model.settings[keyPath: path] }, set: { value in
            model.modifySettings { $0[keyPath: path] = value }
        })
    }

    private func saveFeed() {
        let text = feed.trimmingCharacters(in: .whitespacesAndNewlines)
        let url = URL(string: text)
        guard text.isEmpty || (url?.scheme?.lowercased() == "https" && url?.host != nil && url?.user == nil && url?.password == nil)
        else {
            model.updateMessage = l.text("Enter a valid HTTPS URL.", "请输入有效的 HTTPS 网址。")
            return
        }
        model.updateMessage = nil
        model.availableUpdate = nil
        model.modifySettings { $0.updateManifestURL = text.isEmpty ? nil : url }
    }
}

struct ActivityCalendarSpanPicker: View {
    let model: UsageAppModel
    var menuBar = false

    var body: some View {
        let l = model.language
        Picker(l.text("Activity calendar span", "活动日历范围"), selection: Binding(
            get: { menuBar ? model.settings.menuActivityCalendarMonths : model.settings.activityCalendarMonths },
            set: { months in
                model.modifySettings {
                    if menuBar { $0.menuActivityCalendarMonths = months }
                    else { $0.activityCalendarMonths = months }
                }
            }
        )) {
            ForEach(AppSettings.activityCalendarMonthRange, id: \.self) { months in
                Text(l.text("\(months) months", "\(months) 个月")).tag(months)
            }
        }
        .help(menuBar ? l.text("Applies to the menu bar's Tokens tab.", "适用于菜单栏的「用量」标签页。")
                      : l.text("Applies to the All Time view in Overview.", "适用于概览的「全部时间」视图。"))
    }
}

private struct BatchPollingControls: View {
    let model: UsageAppModel
    var host: UsageOrigin = .local
    @State private var usage = PollingDraft()
    @State private var quota = PollingDraft()

    private var l: AppLanguage { model.language }
    private var recommended: Int { model.snapshot.defaultPollingSeconds(on: host) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Text(l.text("All CLIs", "所有 CLI")).font(.headline)
                Spacer()
                if model.isRefreshing { ProgressView().controlSize(.small) }
                Button(l.text("Refresh all now", "立即全部刷新"), systemImage: "arrow.clockwise") {
                    model.refreshChecks(origin: host)
                }
                .disabled(model.isRefreshing)
                .help(l.text("Refresh token usage and account quota for all supported CLIs.",
                             "刷新所有受支持 CLI 的 Token 用量和账户配额。"))
            }
            Text(l.text("Apply both automatic check intervals to all supported CLIs.",
                        "将两种自动检测频率应用到所有受支持的 CLI。"))
                .font(.callout).foregroundStyle(.secondary)

            PollingControl(model: model, provider: nil, kind: .usage, host: host, draft: $usage)
            PollingControl(model: model, provider: nil, kind: .quota, host: host, draft: $quota)

            HStack(spacing: 9) {
                Button(l.text("Apply to all CLIs", "应用到所有 CLI"), action: apply)
                    .buttonStyle(.borderedProminent)
                    .disabled(model.isRefreshing || !usage.isValid || !quota.isValid
                              || matchesSaved(usage: usage.seconds, quota: quota.seconds))
                Button(l.text("Reset both to defaults", "恢复两种默认频率"), action: reset)
                    .disabled(model.isRefreshing || (usage == PollingDraft(recommended) && quota == PollingDraft(recommended)
                              && matchesSaved(usage: recommended, quota: recommended)))
            }

            Text(PollingInterval.inputHint(l)).font(.caption).foregroundStyle(.secondary)
            if host == .local, model.settingsHost == .local, let message = model.checkRefreshMessage {
                Text(message).font(.caption).foregroundStyle(.secondary)
                    .accessibilityAddTraits(.updatesFrequently)
            }
        }
        .dashboardPanel()
        .onChange(of: recommended, initial: true) { loadDefaults() }
    }

    private func apply() {
        guard usage.isValid, quota.isValid else { return }
        model.savePolling(on: host, provider: nil, changes: [(.usage, usage.seconds), (.quota, quota.seconds)])
    }

    private func reset() {
        loadDefaults()
        apply()
    }

    private func loadDefaults() {
        usage = PollingDraft(recommended)
        quota = PollingDraft(recommended)
    }

    private func matchesSaved(usage: Int?, quota: Int?) -> Bool {
        model.settings.orderedProviders.allSatisfy { provider in
            let saved = host == .local ? model.settings.polling(for: provider) : model.snapshot.polling(for: provider, on: host)
            return (!SourceCatalog.quotaProviders.contains(provider) || saved.quotaSeconds == quota)
                && (!Provider.usageProviders.contains(provider) || saved.usageSeconds == usage)
        }
    }
}

private struct PollingRow: View {
    let model: UsageAppModel
    let provider: Provider
    var host: UsageOrigin = .local
    @State private var usage = PollingDraft()
    @State private var quota = PollingDraft()

    private var l: AppLanguage { model.language }
    private var original: PollingSettings {
        host == .local ? model.settings.polling(for: provider) : model.snapshot.polling(for: provider, on: host)
    }
    private var supportsUsage: Bool { Provider.usageProviders.contains(provider) }
    private var supportsQuota: Bool { SourceCatalog.quotaProviders.contains(provider) }

    private var canSave: Bool {
        guard !model.isRefreshing, !supportsQuota || quota.isValid, !supportsUsage || usage.isValid else { return false }
        return (supportsQuota && quota.seconds != original.quotaSeconds) || (supportsUsage && usage.seconds != original.usageSeconds)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 8) {
                ProviderMark(provider: provider)
                Text(provider.name).fontWeight(.semibold)
                Spacer()
                Button(l.text("Save intervals", "保存频率"), action: save)
                    .accessibilityLabel(l.text("Save \(provider.name) intervals", "保存 \(provider.name) 的检测频率"))
                    .disabled(!canSave)
            }
            if supportsUsage {
                PollingControl(model: model, provider: provider, kind: .usage, host: host, draft: $usage)
            }
            if supportsQuota {
                PollingControl(model: model, provider: provider, kind: .quota, host: host, draft: $quota)
            }
        }
        .onAppear(perform: reset)
        .onChange(of: original) { reset() }
    }

    private func save() {
        guard canSave else { return }
        var changes: [(PollingKind, Int?)] = []
        if supportsUsage && usage.seconds != original.usageSeconds { changes.append((.usage, usage.seconds)) }
        if supportsQuota && quota.seconds != original.quotaSeconds { changes.append((.quota, quota.seconds)) }
        model.savePolling(on: host, provider: provider, changes: changes)
    }

    private func reset() {
        usage = PollingDraft(original.usageSeconds)
        quota = PollingDraft(original.quotaSeconds)
    }
}

private struct PollingDraft: Equatable {
    var enabled: Bool
    var minutes: String

    init(_ seconds: Int? = PollingSettings.defaultIntervalSeconds) {
        enabled = seconds != nil
        minutes = PollingInterval.format(minutesFrom: seconds ?? PollingSettings.defaultIntervalSeconds)
    }

    var seconds: Int? { enabled ? PollingInterval.parse(minutes: minutes) : nil }
    var isValid: Bool { !enabled || seconds != nil }
}

private struct PollingControl: View {
    let model: UsageAppModel
    let provider: Provider?
    let kind: PollingKind
    let host: UsageOrigin
    @Binding var draft: PollingDraft

    private var l: AppLanguage { model.language }
    private var isUsage: Bool { kind == .usage }
    private var title: String { isUsage ? l.text("Token usage", "Token 用量") : l.text("Account quota", "账户配额") }
    private var scope: String { provider?.name ?? l.text("all CLIs", "所有 CLI") }
    private var refreshTitle: String {
        if isUsage { return provider == nil ? l.text("Refresh all usage", "刷新所有用量") : l.text("Refresh usage", "刷新用量") }
        return provider == nil ? l.text("Refresh all quotas", "刷新所有配额") : l.text("Refresh quota", "刷新配额")
    }

    var body: some View {
        HStack(spacing: 9) {
            Text(title).frame(minWidth: 104, alignment: .leading)
            Toggle(l.text("Automatic \(title) checks for \(scope)", "自动检测 \(scope) 的\(title)"), isOn: $draft.enabled)
                .labelsHidden().toggleStyle(.switch).controlSize(.small)
                .help(l.text("Enable automatic checks", "启用自动检测"))
            TextField(title, text: $draft.minutes)
                .multilineTextAlignment(.trailing).monospacedDigit().frame(width: 62)
                .disabled(!draft.enabled)
                .accessibilityLabel(l.text("\(title) interval in minutes for \(scope)", "\(scope) 的\(title)检测间隔（分钟）"))
                .help(PollingInterval.inputHint(l))
            Text(l.text("min", "分钟")).font(.caption).foregroundStyle(.secondary)
            Spacer(minLength: 4)
            Button(refreshTitle, systemImage: "arrow.clockwise") {
                model.refreshChecks(for: provider, usage: isUsage, quota: !isUsage, origin: host)
            }
            .accessibilityLabel(l.text("\(refreshTitle) now for \(scope)", "立即为\(scope)\(refreshTitle)"))
            .disabled(model.isRefreshing)
        }
        .controlSize(.small)
    }
}

private struct RemoteSettings: View {
    let model: UsageAppModel
    @State private var destination = ""
    @State private var validation: String?

    private var l: AppLanguage { model.language }

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            Text(l.text("SSH connections", "SSH 连接")).font(.headline)
            Text(l.text("Install the native collector on a Linux, Windows, or Mac host over SSH. Connect once with SSH to verify the host and set up key-based sign-in.",
                        "通过 SSH 在 Linux、Windows 或 Mac 上安装原生采集器。请先用 SSH 连接一次，确认主机并配置密钥登录。"))
                .foregroundStyle(.secondary)
            HStack {
                TextField("user@host", text: $destination).font(.system(.body, design: .monospaced)).onSubmit(add)
                Menu {
                    if model.remoteAliases.isEmpty {
                        Text(l.text("No SSH aliases found", "未找到 SSH 别名"))
                    } else {
                        ForEach(model.remoteAliases, id: \.self) { alias in
                            Button(alias) { destination = alias }
                        }
                    }
                    Divider()
                    Button(l.text("Refresh SSH aliases", "刷新 SSH 别名")) { model.discoverSSHAliases() }
                } label: {
                    Label(l.text("SSH aliases", "SSH 别名"), systemImage: "list.bullet")
                }
                .fixedSize()
                Button(l.text("Add and install", "添加并安装"), action: add)
                    .disabled(destination.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || model.isRefreshing)
            }
            if let validation { Label(validation, systemImage: "exclamationmark.circle").foregroundStyle(.orange) }
            if let installing = model.remoteDeployment {
                HStack(spacing: 7) {
                    ProgressView().controlSize(.small)
                    Text(l.text("Preparing collector on \(installing.destination)…", "正在 \(installing.destination) 上准备采集器…"))
                }
                .font(.caption).foregroundStyle(.secondary)
            } else if let message = model.remoteSetupMessage {
                Text(message).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            }
            ForEach(model.settings.remoteHosts) { host in
                Divider()
                HStack(spacing: 10) {
                    Image(systemName: "network").foregroundStyle(.indigo)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(host.destination).font(.system(.body, design: .monospaced))
                        Text(hostStatus(model.snapshot.remoteStatus[host.destination]))
                            .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                    }
                    Spacer()
                    Button {
                        model.deployRemoteAgent(host)
                    } label: {
                        Label(l.text("Install or repair collector", "安装或修复采集器"), systemImage: "arrow.down.circle")
                            .labelStyle(.iconOnly)
                    }
                    .buttonStyle(.borderless)
                    .disabled(model.isRefreshing)
                    Button(role: .destructive) {
                        model.modifySettings { $0.remoteHosts.removeAll { $0.id == host.id } }
                    } label: {
                        Label(l.text("Remove host", "移除主机"), systemImage: "minus.circle").labelStyle(.iconOnly)
                    }
                    .buttonStyle(.borderless)
                    .disabled(model.remoteDeployment == host)
                }
            }
            Button(l.text("Refresh connections", "刷新连接")) { model.refresh() }
                .disabled(model.settings.remoteHosts.isEmpty || model.isRefreshing)
        }
        .dashboardPanel()
        .onAppear { model.discoverSSHAliases() }
        .onChange(of: model.settings.remoteHosts) {
            if model.settings.remoteHosts.contains(where: { $0.destination == destination }) { destination = "" }
        }
    }

    private func hostStatus(_ result: String?) -> String {
        guard let result else { return l.text("Waiting for first check", "等待首次检测") }
        if result == "Connected" { return l.text("Connected", "已连接") }
        let reasons = result.components(separatedBy: .newlines).map { line in
            line.components(separatedBy: ": ").dropFirst().joined(separator: ": ")
        }
        if let first = reasons.first, !first.isEmpty, reasons.allSatisfy({ $0 == first }) { return l.remoteError(first) }
        return result
    }

    private func add() {
        guard !model.isRefreshing else { return }
        guard let host = try? RemoteHost(destination: destination) else {
            validation = l.text("Enter an SSH alias or user@host.", "请输入 SSH 别名或 user@host。")
            return
        }
        guard !model.settings.remoteHosts.contains(host) else {
            validation = l.text("This host is already listed.", "此主机已添加。")
            return
        }
        validation = nil
        model.deployRemoteAgent(host)
    }
}

extension AppLanguage {
    func remoteError(_ message: String) -> String {
        guard isChinese else { return message }
        switch message {
        case "SSH authentication or host verification failed (exit 255).": return "SSH 身份验证或主机校验失败（退出码 255）。"
        case "SSH connected, but the remote collector could not be installed.": return "SSH 已连接，但无法安装远程采集器。"
        case "SSH request timed out.": return "SSH 请求超时。"
        case "OpenSSH client is not installed.": return "尚未安装 OpenSSH 客户端。"
        case "The bundled server collector is unavailable.": return "找不到应用内的服务端采集器。"
        case "TOKEN_USAGE_SSH_CONFIG must be an absolute path.": return "TOKEN_USAGE_SSH_CONFIG 必须是绝对路径。"
        case "Process timed out.": return "SSH 操作超时。"
        default: return message
        }
    }
}

private struct PricingSettings: View {
    let model: UsageAppModel

    private var l: AppLanguage { model.language }

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            Text(l.text("Official API pricing", "官方 API 价格")).font(.headline)
            Text(l.text("Costs are estimates based on published API rates. Subscription usage and quotas come from the provider.",
                        "按公开 API 价格估算成本。订阅用量和配额以服务商数据为准。"))
                .foregroundStyle(.secondary)
            Text(l.text("DeepSeek estimates use the published peak tariff. MiMo uses international real-time USD rates.",
                        "DeepSeek 按官网峰时价格估算。MiMo 使用国际站实时 API 美元价格。"))
                .font(.caption).foregroundStyle(.secondary)
            Toggle(l.text("Refresh official prices daily", "每日更新官方价格"), isOn: Binding(
                get: { model.settings.refreshPricesAutomatically },
                set: { value in model.modifySettings { $0.refreshPricesAutomatically = value } }
            ))
            HStack {
                Button(l.text("Refresh prices now", "立即更新价格")) { model.refreshPricing() }
                    .disabled(model.isRefreshingPrices)
                if model.isRefreshingPrices { ProgressView().controlSize(.small) }
                if let checked = model.snapshot.pricing.lastAttemptAt {
                    Text(l.text("Last checked", "上次检查"))
                    Text(checked, format: .dateTime.month(.abbreviated).day().hour().minute())
                }
            }
            .foregroundStyle(.secondary)
            ForEach(model.snapshot.pricing.sources, id: \.id) { source in
                Divider()
                HStack(spacing: 8) {
                    Image(systemName: "link").foregroundStyle(.indigo)
                    VStack(alignment: .leading, spacing: 4) {
                        Link(source.displayName, destination: source.url)
                        if source.message != nil {
                            Text(l.text("The price page could not be refreshed.", "暂时无法刷新该价格页面。"))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    VStack(alignment: .trailing, spacing: 4) {
                        if let fetched = source.fetchedAt {
                            Text(fetched, format: .dateTime.month(.abbreviated).day().hour().minute())
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Text(source.rates.count.formatted(.number.locale(l.locale)) + l.text(" rates", " 项价格"))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }
        .dashboardPanel()
    }
}
