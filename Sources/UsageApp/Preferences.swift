import SwiftUI
import UsageCore

struct PreferencesView: View {
    @Bindable var model: UsageAppModel
    @State private var selected: SectionName = .general

    private var l: AppLanguage { model.language }

    private enum SectionName: String, CaseIterable, Identifiable {
        case general, checks, remote, pricing
        var id: Self { self }

        func title(_ l: AppLanguage) -> String {
            switch self {
            case .general: l.text("General", "通用")
            case .checks: l.text("Polling", "检测频率")
            case .remote: l.text("Remote hosts", "远程主机")
            case .pricing: l.text("Pricing", "价格")
            }
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                pageHeading(l.text("Settings", "设置"), subtitle: l.text("Manage how Token Usage runs and collects data.", "管理 Token 用量的运行与数据采集方式。"))
                Picker(l.text("Settings section", "设置分类"), selection: $selected) {
                    ForEach(SectionName.allCases) { item in Text(item.title(l)).tag(item) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(maxWidth: 495)

                switch selected {
                case .general: GeneralSettings(model: model)
                case .checks: polling
                case .remote: RemoteSettings(model: model)
                case .pricing: PricingSettings(model: model)
                }

                if let message = model.actionMessage {
                    Label(message, systemImage: "info.circle").font(.caption).foregroundStyle(.secondary)
                }
            }
            .padding(28)
            .frame(maxWidth: 930)
            .frame(maxWidth: .infinity)
        }
    }

    private var polling: some View {
        VStack(alignment: .leading, spacing: 13) {
            Text(l.text("Per-CLI checks", "按 CLI 设置检测")).font(.headline)
            Text(l.text("Set separate intervals for local and remote token usage, and for local account quota.",
                        "分别设置本机与远程 Token 用量以及本机账户配额的检测间隔。"))
                .foregroundStyle(.secondary)
            ForEach(Provider.allCases) { provider in
                Divider()
                PollingRow(model: model, provider: provider)
            }
        }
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
                Picker(l.text("Theme", "主题"), selection: Binding(
                    get: { model.settings.theme ?? .system },
                    set: { theme in model.modifySettings { $0.theme = theme } }
                )) {
                    Text(l.text("Match macOS", "跟随系统")).tag(DisplayTheme.system)
                    Text(l.text("Light", "浅色")).tag(DisplayTheme.light)
                    Text(l.text("Dark", "深色")).tag(DisplayTheme.dark)
                }
                .frame(maxWidth: 250)
                Toggle(l.text("Show menu bar icon", "显示菜单栏图标"), isOn: setting(\.showMenuBar))
                Toggle(l.text("Show Dock icon", "显示程序坞图标"), isOn: setting(\.showDock))
            }
            .dashboardPanel()

            VStack(alignment: .leading, spacing: 9) {
                Text(l.text("Terminal edition", "终端版")).font(.headline)
                Text(l.text("Run token-usage from ~/.local/bin in Terminal.", "在终端中运行 ~/.local/bin 下的 token-usage。"))
                    .foregroundStyle(.secondary)
                Button(l.text("Install Terminal command", "安装终端命令")) { model.installTerminal() }
                if let message = model.terminalMessage {
                    Text(message).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                }
            }
            .dashboardPanel()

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
            .dashboardPanel()
        }
        .onAppear { feed = model.settings.updateManifestURL?.absoluteString ?? "" }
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

private struct PollingRow: View {
    let model: UsageAppModel
    let provider: Provider
    @State private var usage = ""
    @State private var quota = ""
    @State private var useUsage = false
    @State private var useQuota = false

    private var l: AppLanguage { model.language }
    private var original: PollingSettings { model.settings.polling(for: provider) }

    private var candidate: PollingSettings? {
        let parsedUsage = PollingInterval.parse(minutes: usage)
        let parsedQuota = PollingInterval.parse(minutes: quota)
        guard !useUsage || parsedUsage != nil, !useQuota || parsedQuota != nil else { return nil }
        return PollingSettings(usageSeconds: useUsage ? parsedUsage : nil, quotaSeconds: useQuota ? parsedQuota : nil)
    }

    var body: some View {
        HStack(spacing: 13) {
            HStack(spacing: 7) {
                ProviderMark(provider: provider)
                Text(provider.name).fontWeight(.medium).lineLimit(1)
            }
            .frame(minWidth: 113, alignment: .leading)
            SpanField(title: l.text("Token usage", "Token 用量"), language: l, enabled: $useUsage, value: $usage)
            SpanField(title: l.text("Account quota", "账户配额"), language: l, enabled: $useQuota, value: $quota)
            Spacer(minLength: 0)
            Button(l.text("Save", "保存")) {
                if let candidate { model.modifySettings { $0.setPolling(candidate, for: provider) } }
            }
            .disabled(candidate == nil || candidate == original)
        }
        .onAppear(perform: reset)
        .onChange(of: original) { reset() }
        .help(PollingInterval.inputHint(l))
    }

    private func reset() {
        useUsage = original.usageSeconds != nil
        useQuota = original.quotaSeconds != nil
        usage = PollingInterval.format(minutesFrom: original.usageSeconds ?? 60)
        quota = PollingInterval.format(minutesFrom: original.quotaSeconds ?? 300)
    }
}

private struct SpanField: View {
    let title: String
    let language: AppLanguage
    @Binding var enabled: Bool
    @Binding var value: String

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            HStack(spacing: 5) {
                Toggle(title, isOn: $enabled).labelsHidden().toggleStyle(.switch).controlSize(.mini)
                TextField(title, text: $value)
                    .multilineTextAlignment(.trailing).monospacedDigit().frame(width: 62)
                    .disabled(!enabled)
                    .accessibilityLabel(title + " " + language.text("in minutes", "（分钟）"))
                Text(language.text("min", "分钟")).font(.caption).foregroundStyle(.secondary)
            }
        }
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
            Text(l.text("Connect to a Linux, Windows, or Mac host running the server collector. Use an SSH alias or user@host with key authentication.",
                        "连接运行服务端采集器的 Linux、Windows 或 Mac 主机。请使用支持密钥登录的 SSH 别名或 user@host。"))
                .foregroundStyle(.secondary)
            HStack {
                TextField("user@host", text: $destination).onSubmit(add)
                Button(l.text("Add host", "添加主机"), action: add)
                    .disabled(destination.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            if let validation { Label(validation, systemImage: "exclamationmark.circle").foregroundStyle(.orange) }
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
                    Button(role: .destructive) {
                        model.modifySettings { $0.remoteHosts.removeAll { $0.id == host.id } }
                    } label: {
                        Label(l.text("Remove host", "移除主机"), systemImage: "minus.circle").labelStyle(.iconOnly)
                    }
                    .buttonStyle(.borderless)
                }
            }
            Button(l.text("Refresh connections", "刷新连接")) { model.refresh() }
                .disabled(model.settings.remoteHosts.isEmpty || model.isRefreshing)
        }
        .dashboardPanel()
    }

    private func hostStatus(_ result: String?) -> String {
        guard let result else { return l.text("Waiting for first check", "等待首次检测") }
        return result == "Connected" ? l.text("Connected", "已连接") : result
    }

    private func add() {
        guard let host = try? RemoteHost(destination: destination) else {
            validation = l.text("Enter an SSH alias or user@host.", "请输入 SSH 别名或 user@host。")
            return
        }
        guard !model.settings.remoteHosts.contains(host) else {
            validation = l.text("This host is already listed.", "此主机已添加。")
            return
        }
        model.modifySettings { $0.remoteHosts.append(host) }
        destination = ""
        validation = nil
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
                        Link(source.name, destination: source.url)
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
