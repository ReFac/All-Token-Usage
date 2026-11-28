import SwiftUI
import UsageCore

struct SourcesView: View {
    @Bindable var model: UsageAppModel

    private var l: AppLanguage { model.language }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                HStack(alignment: .top) {
                    pageHeading(l.text("CLI sources and quotas", "CLI 数据源与配额"),
                                subtitle: l.text("Check local installations, usage records, and account limits.", "查看本机 CLI 安装状态、用量记录和账户配额。"))
                    Button(l.text("Manage accounts", "管理账户"), systemImage: "person.crop.circle") {
                        model.settingsPage = .accounts
                        model.page = .settings
                    }
                }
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
                if let message = model.actionMessage {
                    Text(message).font(.callout).foregroundStyle(.secondary)
                }
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 282), spacing: 12, alignment: .top)], spacing: 12) {
                    ForEach(model.settings.orderedProviders) { provider in
                        SourceCard(model: model, provider: provider)
                    }
                }
            }
            .padding(28)
            .frame(maxWidth: 1200)
            .frame(maxWidth: .infinity)
        }
    }
}

private struct SourceCard: View {
    let model: UsageAppModel
    let provider: Provider

    private var l: AppLanguage { model.language }
    private var source: SourceStatus? { model.snapshot.sources.first { $0.provider == provider } }
    private var account: AccountStatus? { model.snapshot.accounts.first { $0.provider == provider } }
    private var supportsUsage: Bool { Provider.usageProviders.contains(provider) }
    private var savedCursorEvents: Int {
        provider == .cursor ? model.snapshot.records.count { $0.provider == .cursor } : 0
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                ProviderMark(provider: provider)
                Text(provider.name).font(.headline)
                Spacer()
                Button {
                    if supportsUsage { model.refresh(provider) }
                    else { model.refreshQuota(provider) }
                } label: {
                    Label(supportsUsage ? l.text("Refresh source", "刷新数据源") : l.text("Refresh quota", "刷新配额"),
                          systemImage: "arrow.clockwise").labelStyle(.iconOnly)
                }
                .buttonStyle(.borderless)
                .disabled(model.isRefreshing)
            }
            HStack(spacing: 7) {
                Circle().fill(account?.executablePath == nil ? Color.secondary : Color.green).frame(width: 6, height: 6)
                Text(installationStatus).font(.caption).foregroundStyle(.secondary)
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
                if source != nil || savedCursorEvents > 0 {
                    let eventCount = max(source?.events ?? 0, savedCursorEvents)
                    Text(eventCount.formatted(.number.locale(l.locale)) + (l.isChinese ? " 个事件" : " events"))
                        .monospacedDigit().foregroundStyle(.secondary)
                }
            }
            .font(.caption)
            if let note = source?.note {
                Text(l.sourceNote(note)).font(.caption).foregroundStyle(.secondary)
            }
            if provider == .cursor {
                CursorCaptureGuide(model: model, executablePath: account?.executablePath, installationChecked: account != nil)
            }
            Divider()
            Text(l.text("Account quota", "账户配额")).font(.subheadline.weight(.medium))
            if let account, !account.windows.isEmpty {
                ForEach(account.windows) { window in quota(window) }
            } else {
                Text(account?.message.map(l.accountNote) ?? l.text("Waiting for first check", "等待首次检测"))
                    .foregroundStyle(.secondary).font(.caption)
            }
            if provider == .cursor, account?.message == "Allow Cursor sign-in access to load account quota." {
                Button(l.text("Use Cursor sign-in…", "使用 Cursor 登录状态…")) {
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
        .dashboardPanel()
    }

    private var installationStatus: String {
        guard let account else { return l.text("Installation not checked", "尚未检测安装状态") }
        if account.executablePath != nil { return l.text("Installed locally", "已安装在本机") }
        return l.text("CLI executable not found", "未找到 CLI 可执行文件")
    }

    private var usageStatus: String {
        if !supportsUsage { return l.text("Account quota only", "账户配额") }
        if savedCursorEvents > 0 && (source?.events ?? 0) == 0 {
            return l.text("Saved usage available", "已保存用量")
        }
        guard let source else { return l.text("Waiting for first scan", "等待首次扫描") }
        if source.events > 0 && source.failures > 0 {
            return l.text("Usage available · partial read", "已读取用量 · 部分来源失败")
        }
        if source.failures > 0 { return l.text("Some files could not be read", "部分文件无法读取") }
        if source.events > 0 { return l.text("Usage available", "已读取用量") }
        if source.files > 0 { return l.text("No usage in source", "数据源暂无用量") }
        return l.text("No source found", "未发现数据源")
    }

    private func quota(_ window: QuotaWindow) -> some View {
        let remaining = max(0, min(1, 1 - window.usedPercent / 100))
        let tint: Color = remaining <= 0.2 ? .orange : providerColor(provider)
        return VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(l.quotaTitle(window.name)).fontWeight(.medium)
                Spacer(minLength: 2)
                Text(remaining, format: .percent.precision(.fractionLength(0...1)))
                    .monospacedDigit()
                Text(l.text("left", "剩余")).foregroundStyle(.secondary)
            }
            ProgressView(value: remaining).tint(tint)
            if let reset = window.resetsAt {
                HStack(spacing: 4) {
                    Text(l.text("Resets", "重置于"))
                    Text(reset, format: .dateTime.month(.abbreviated).day().hour().minute())
                }
                .foregroundStyle(.secondary)
            }
        }
        .font(.caption)
    }
}
