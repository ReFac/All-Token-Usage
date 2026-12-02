import AppKit
import SwiftUI
import UsageCore

struct SourcesView: View {
    @Bindable var model: UsageAppModel
    @State private var search = ""
    @State private var editing: Provider?

    private var l: AppLanguage { model.language }
    private var showAll: Bool {
        get { model.interface.showAllSources ?? false }
        nonmutating set { model.interface.showAllSources = newValue }
    }

    var body: some View {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let origin = model.settingsHost
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                HStack(alignment: .top) {
                    pageHeading(l.text("CLI sources and quotas", "CLI 数据源与配额"),
                                subtitle: l.text("Check CLI installations, usage records, and account limits.", "查看 CLI 安装状态、用量记录和账户配额。"))
                    SettingsHostPicker(model: model)
                    Button(l.text("Manage accounts", "管理账户"), systemImage: "person.crop.circle") {
                        model.settingsPage = .accounts
                        model.page = .settings
                    }
                }
                if origin == .local {
                    HStack {
                        Picker(l.text("File format", "文件格式"), selection: $model.importProvider) {
                            Text(l.text("Token Usage JSON", "Token 用量 JSON")).tag(Provider?.none)
                            ForEach([Provider.cursor, .grok, .codex, .claude]) { provider in
                                Text(provider.name).tag(Optional(provider))
                            }
                        }
                        .fixedSize()
                        Button(l.text("Import usage file…", "导入用量文件…")) { model.showImporter = true }
                        Spacer(minLength: 4)
                        Button(l.text("Export all usage…", "导出全部用量…")) { model.startExport() }
                            .disabled(model.snapshot.records.isEmpty)
                    }
                }
                if let message = model.actionMessage {
                    Text(message).font(.callout).foregroundStyle(.secondary)
                }
                HStack(spacing: 14) {
                    TextField(l.text("Search the source catalog", "搜索数据源目录"), text: $search)
                        .textFieldStyle(.roundedBorder)
                    Toggle(l.text("Show all sources", "显示全部数据源"), isOn: Binding(get: { showAll }, set: { showAll = $0 }))
                        .toggleStyle(.switch)
                        .fixedSize()
                }
                if origin == .local {
                    localSources(query)
                } else {
                    SettingsHostAvailability(model: model, origin: origin)
                    hostedSources(origin, query: query)
                }
            }
            .padding(28)
            .frame(maxWidth: 1200)
            .frame(maxWidth: .infinity)
        }
        .sheet(item: $editing) { provider in
            SourcePathSheet(provider: provider, initialPath: model.settings.sourcePreference(for: provider).path ?? "", language: l) { path in
                let preference = model.settings.sourcePreference(for: provider)
                let active = model.settings.activeSources(in: model.snapshot, matchingOrigin: UsageOrigin.local.includes)
                let mode = preference.mode == .removed || !active.contains(provider) ? SourceMode.added : preference.mode
                return change(provider, to: mode, path: path)
            }
        }
    }

    @ViewBuilder
    private func localSources(_ query: String) -> some View {
        let detected = model.snapshot.detectedSources(matchingOrigin: UsageOrigin.local.includes)
        let active = Set(model.settings.activeSources(in: model.snapshot, matchingOrigin: UsageOrigin.local.includes))
        let providers = model.settings.orderedProviders.filter {
            (showAll || !query.isEmpty || active.contains($0)) && SourceCatalog.matches($0, query: query)
        }
        let saved = model.snapshot.localEventCounts
        if providers.isEmpty {
            emptySources(query)
        } else {
            ReorderableProviderCards(model: model, providers: providers, minimumCardWidth: 282) { provider, handle in
                SourceCard(model: model, provider: provider, peers: providers, detected: detected.contains(provider), active: active.contains(provider),
                           saved: saved[provider, default: 0], reorderHandle: handle,
                           editPath: { editing = provider }, change: { change(provider, to: $0, path: $1) },
                           restore: { model.modifySettings { $0.restoreSource(provider) } })
                    .contextMenu { ProviderMoveActions(provider: provider, peers: providers, model: model, preserveHidden: true) }
            }
        }
    }

    @ViewBuilder
    private func hostedSources(_ origin: UsageOrigin, query: String) -> some View {
        let sourceRows = model.snapshot.hostSources(for: origin).filter {
            showAll || !query.isEmpty || $0.preference.mode != .removed
        }
        let accountRows = model.snapshot.hostAccounts(for: origin, settings: model.settings).filter {
            SourceCatalog.quotaProviders.contains($0.provider) || !$0.status.windows.isEmpty || $0.label != nil
        }
        let sources = Dictionary(grouping: sourceRows, by: \.provider)
        let accounts = Dictionary(grouping: accountRows, by: \.provider)
        let providers = model.settings.orderedProviders.filter {
            (showAll || !query.isEmpty || sources[$0] != nil || accounts[$0] != nil) && SourceCatalog.matches($0, query: query)
        }
        if providers.isEmpty {
            emptySources(query)
        } else {
            ReorderableProviderCards(model: model, providers: providers, minimumCardWidth: 282) { provider, handle in
                HostedSourceCard(model: model, provider: provider, sources: sources[provider] ?? [],
                                 accounts: accounts[provider] ?? [], reorderHandle: handle)
                    .contextMenu { ProviderMoveActions(provider: provider, peers: providers, model: model, preserveHidden: true) }
            }
        }
    }

    private func emptySources(_ query: String) -> some View {
        ContentUnavailableView {
            Label(query.isEmpty ? l.text("No sources detected yet", "尚未发现数据源")
                                : l.text("No matching sources", "没有匹配的数据源"), systemImage: "magnifyingglass")
        } actions: {
            if query.isEmpty && !showAll {
                Button(l.text("Browse all sources", "浏览全部数据源")) { showAll = true }
            } else if !query.isEmpty {
                Button(l.text("Clear search", "清除搜索")) { search = "" }
            }
        }
        .frame(maxWidth: .infinity)
    }

    @discardableResult
    private func change(_ provider: Provider, to mode: SourceMode, path: String? = nil) -> Bool {
        var candidate = model.settings
        do { try candidate.setSource(provider, mode: mode, path: path) }
        catch { return false }
        model.modifySettings { $0.sourceOptions = candidate.sourceOptions }
        if mode != .removed && (path != nil || Provider.usageProviders.contains(provider)) {
            model.refreshChecks(for: provider, usage: true, quota: false)
        }
        return true
    }
}

private struct HostedSourceCard: View {
    let model: UsageAppModel
    let provider: Provider
    let sources: [HostedSource]
    let accounts: [HostedAccount]
    let reorderHandle: ProviderCardHandle

    private var l: AppLanguage { model.language }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                ProviderMark(provider: provider)
                Text(provider.name).font(.headline)
                Spacer()
                reorderHandle
            }
            if sources.isEmpty && accounts.isEmpty {
                Text(l.text("No data from the selected hosts", "所选主机暂无数据"))
                    .font(.caption).foregroundStyle(.secondary)
            }
            ForEach(sources) { source in
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Label(source.host.title(l), systemImage: "externaldrive")
                            .font(.caption.weight(.medium))
                        Spacer(minLength: 5)
                        if let status = source.status {
                            let count = status.events.formatted(.number.locale(l.locale))
                            Text(l.text("\(count) events", "\(count) 个事件"))
                                .font(.caption).foregroundStyle(.secondary).monospacedDigit()
                        }
                    }
                    Text(statusLabel(for: source)).font(.caption).foregroundStyle(.secondary)
                    if let path = source.preference.path ?? source.executablePath {
                        Text(path).font(.system(.caption2, design: .monospaced)).lineLimit(1).truncationMode(.middle)
                            .foregroundStyle(.secondary).textSelection(.enabled).help(path)
                    }
                    if let note = source.status?.note {
                        Text(l.sourceNote(note)).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            if !accounts.isEmpty {
                Divider()
                Text(l.text("Account quota", "账户配额")).font(.subheadline.weight(.medium))
                ForEach(accounts) { account in
                    HostedSettingsAccountRow(model: model, account: account)
                }
            }
        }
        .dashboardPanel()
    }

    private func statusLabel(for source: HostedSource) -> String {
        if source.preference.mode == .removed { return l.text("Removed", "已移除") }
        guard let status = source.status else {
            if source.executablePath != nil { return l.text("CLI detected", "已发现 CLI") }
            if source.preference.mode == .added { return l.text("Added manually", "手动添加") }
            return l.text("Waiting for first scan", "等待首次扫描")
        }
        if status.events > 0, status.failures > 0 { return l.text("Usage available · partial read", "已读取用量 · 部分来源失败") }
        if status.events > 0 { return l.text("Usage available", "已读取用量") }
        if status.failures > 0 { return l.text("Some files could not be read", "部分文件无法读取") }
        if status.files > 0 || status.detected == true || source.executablePath != nil {
            return l.text("Detected · no usage recorded yet", "已发现数据源 · 尚无用量记录")
        }
        return l.text("No source found", "未发现数据源")
    }
}

private struct SourceCard: View {
    let model: UsageAppModel
    let provider: Provider
    let peers: [Provider]
    let detected: Bool
    let active: Bool
    let saved: Int
    let reorderHandle: ProviderCardHandle
    let editPath: () -> Void
    let change: (SourceMode, String?) -> Void
    let restore: () -> Void
    @State private var hookMessage: String?

    private var l: AppLanguage { model.language }
    private var source: SourceStatus? { model.snapshot.sources.first { $0.provider == provider } }
    private var account: AccountStatus? { model.snapshot.accounts.first { $0.provider == provider } }
    private var choice: SourcePreference { model.settings.sourcePreference(for: provider) }
    private var supportsUsage: Bool { Provider.usageProviders.contains(provider) || choice.path != nil }
    private var supportsQuota: Bool { SourceCatalog.quotaProviders.contains(provider) || account?.windows.isEmpty == false }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                ProviderMark(provider: provider)
                Text(provider.name).font(.headline)
                Spacer()
                if active && (supportsUsage || supportsQuota) {
                    Button {
                        model.refreshChecks(for: provider, usage: supportsUsage, quota: supportsQuota)
                    } label: {
                        Label(l.text("Refresh source", "刷新数据源"), systemImage: "arrow.clockwise").labelStyle(.iconOnly)
                    }
                    .buttonStyle(.borderless)
                    .disabled(model.isRefreshing)
                }
                if active { sourceActions }
                if peers.count > 1 { reorderHandle }
            }
            if active {
                sourceStatus
            } else {
                HStack {
                    Text(choice.mode == .removed ? l.text("Removed", "已移除") : l.text("Available in catalog", "目录可添加"))
                        .font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    if choice.mode == .removed { Button(l.text("Restore source", "恢复数据源"), action: restore) }
                    else {
                        Button(l.text("Set path…", "设置路径…"), action: editPath).buttonStyle(.link)
                        Button(l.text("Add source", "添加数据源")) { change(.added, nil) }
                    }
                }
                .controlSize(.small)
            }
        }
        .dashboardPanel()
    }

    private var sourceActions: some View {
        Menu {
            Button(l.text("Set custom path…", "设置自定义路径…"), action: editPath)
            if choice.path != nil {
                Button(l.text("Clear custom path", "清除自定义路径")) { change(choice.mode, "-") }
            }
            if choice.mode == .automatic {
                Button(l.text("Keep added", "保留为手动添加")) { change(.added, nil) }
            } else if detected && choice.path == nil {
                Button(l.text("Use automatic detection", "使用自动检测")) { change(.automatic, nil) }
            }
            if !supportsUsage {
                Button(l.text("Import Token Usage JSON…", "导入 Token 用量 JSON…")) {
                    model.importProvider = nil
                    model.showImporter = true
                }
            }
            if SourceCatalog.hookProviders.contains(provider) {
                Divider()
                Button(l.text("Check hook status", "检查钩子状态")) { updateHook("status") }
                Button(l.text("Enable capture hook", "启用采集钩子")) { updateHook("enable") }
                Button(l.text("Disable capture hook", "停用采集钩子")) { updateHook("disable") }
            }
            Divider()
            ProviderMoveActions(provider: provider, peers: peers, model: model, preserveHidden: true)
            Divider()
            Button(l.text("Remove source", "移除数据源"), role: .destructive) { change(.removed, nil) }
        } label: {
            Label(l.text("Source actions", "数据源操作"), systemImage: "ellipsis.circle").labelStyle(.iconOnly)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
    }

    private func updateHook(_ action: String) {
        Task {
            do { hookMessage = try await model.updateSourceHook(provider, action: action) }
            catch { hookMessage = l.text("Could not update the source capture hook.", "无法更新数据源采集钩子。") }
        }
    }

    @ViewBuilder
    private var sourceStatus: some View {
            HStack(spacing: 7) {
                Circle().fill(detected ? Color.green : Color.secondary).frame(width: 6, height: 6)
                Text(installationStatus).font(.caption).foregroundStyle(.secondary)
            }
            if let path = choice.path {
                Label(path, systemImage: "folder")
                    .font(.system(.caption2, design: .monospaced)).lineLimit(1).truncationMode(.middle)
                    .foregroundStyle(.secondary).textSelection(.enabled).help(path)
            }
            if let path = account?.executablePath {
                Text(path).font(.system(.caption2, design: .monospaced)).lineLimit(1).truncationMode(.middle)
                    .foregroundStyle(.secondary).textSelection(.enabled)
                    .help(path)
            }
            HStack {
                Text(usageStatus)
                    .foregroundStyle(source?.failures ?? 0 > 0 ? Color.orange : Color.secondary)
                Spacer()
                if source != nil || saved > 0 {
                    let eventCount = max(source?.events ?? 0, saved)
                    Text(eventCount.formatted(.number.locale(l.locale)) + (l.isChinese ? " 个事件" : " events"))
                        .monospacedDigit().foregroundStyle(.secondary)
                }
            }
            .font(.caption)
            if let note = source?.note {
                Text(l.sourceNote(note)).font(.caption).foregroundStyle(.secondary)
            }
            if let hookMessage { Text(hookMessage).font(.caption).foregroundStyle(.secondary) }
            if provider == .cursor {
                CursorCaptureGuide(model: model, executablePath: account?.executablePath, installationChecked: account != nil)
            }
            if supportsQuota {
                let rows = QuotaMenuData.rows(for: provider, snapshot: model.snapshot, settings: model.settings)
                Divider()
                Text(l.text("Account quota", "账户配额")).font(.subheadline.weight(.medium))
                if !rows.isEmpty {
                    ForEach(rows) { row in
                        if let name = row.label {
                            if row.canRename {
                                AccountRenameButton(model: model, provider: provider, profileID: row.profileID, name: name)
                                    .font(.caption.weight(.medium))
                            } else {
                                Text(name).font(.caption.weight(.medium))
                            }
                        }
                        let windows = QuotaMenuData.orderedWindows(row.status, now: .now, preference: model.settings.menuBar.quotaWindowPreference)
                        ForEach(windows) { window in
                            HostedSettingsQuotaBar(model: model, provider: provider, window: window)
                        }
                    }
                } else {
                    Text(account?.message.map(l.accountNote) ?? l.text("Waiting for first check", "等待首次检测"))
                        .foregroundStyle(.secondary).font(.caption)
                }
                AccountNamesView(model: model, provider: provider, excluding: Set(rows.map { $0.profileID ?? "default" }))
            } else {
                AccountNamesView(model: model, provider: provider)
            }
            if provider == .cursor, account?.message == "Allow Cursor sign-in access to load account quota." {
                Button(l.text("Use Grok Build sign-in…", "使用 Grok Build 登录状态…")) {
                    model.requestCursorQuotaAccess()
                }
                .font(.caption)
                .disabled(model.isRefreshing)
            }
            if let date = account?.checkedAt {
                HStack(spacing: 4) {
                    Text(l.text("Checked", "检测于"))
                    Text(date, format: .dateTime.month(.abbreviated).day().hour().minute())
                }
                .font(.caption2).foregroundStyle(.secondary)
            }
    }

    private var installationStatus: String {
        if account?.executablePath != nil { return l.text("Installed locally", "已安装在本机") }
        if detected { return l.text("Source detected", "已发现数据源") }
        return l.text("Added manually", "手动添加")
    }

    private var usageStatus: String {
        if saved > 0 && (source?.events ?? 0) == 0 {
            return l.text("Saved usage available", "已保存用量")
        }
        if !supportsUsage {
            return supportsQuota ? l.text("Account quota only", "仅支持账户配额")
                : l.text("Import normalized Token Usage JSON for this source.", "可为此数据源导入标准 Token 用量 JSON。")
        }
        guard let source else { return l.text("Waiting for first scan", "等待首次扫描") }
        if source.events > 0 && source.failures > 0 {
            return l.text("Usage available · partial read", "已读取用量 · 部分来源失败")
        }
        if source.failures > 0 { return l.text("Some files could not be read", "部分文件无法读取") }
        if source.events > 0 { return l.text("Usage available", "已读取用量") }
        if source.files > 0 { return l.text("No usage in source", "数据源暂无用量") }
        if source.detected == true { return l.text("No usage recorded yet", "尚无用量记录") }
        return l.text("No source found", "未发现数据源")
    }

}

private struct SourcePathSheet: View {
    let provider: Provider
    let initialPath: String
    let language: AppLanguage
    let save: (String) -> Bool
    @Environment(\.dismiss) private var dismiss
    @State private var path = ""
    @State private var invalidPath = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(language.text("\(provider.name) source path", "\(provider.name) 数据源路径")).font(.headline)
            HStack {
                TextField(language.text("Absolute file or folder path", "文件或文件夹绝对路径"), text: $path)
                    .textFieldStyle(.roundedBorder)
                Button(language.text("Browse…", "浏览…"), action: browse)
            }
            Text(language.text("Choose the provider's local usage file or a folder containing usage files.",
                               "请选择服务商的本地用量文件，或包含用量文件的文件夹。"))
                .font(.caption).foregroundStyle(.secondary)
            if invalidPath {
                Text(language.text("Enter an absolute path to a local file or folder.", "请输入本地文件或文件夹的绝对路径。"))
                    .font(.caption).foregroundStyle(.red)
            }
            HStack {
                Spacer()
                Button(language.text("Cancel", "取消")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(language.text("Save path", "保存路径")) {
                    if save(path) { dismiss() }
                    else { invalidPath = true }
                }
                    .disabled(path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(22)
        .frame(width: 530)
        .onAppear { path = initialPath }
    }

    private func browse() {
        let picker = NSOpenPanel()
        picker.canChooseFiles = true
        picker.canChooseDirectories = true
        picker.allowsMultipleSelection = false
        picker.begin { response in
            if response == .OK, let url = picker.url { path = url.path }
        }
    }
}
