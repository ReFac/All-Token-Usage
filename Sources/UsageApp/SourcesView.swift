import AppKit
import SwiftUI
import UsageCore

struct SourcesView: View {
    @Bindable var model: UsageAppModel
    @State private var showAll = false
    @State private var search = ""
    @State private var editing: Provider?
    @State private var drag: SourceCardDrag?
    @State private var cardFrames: [Provider: CGRect] = [:]
    @Namespace private var cardsSpace
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var l: AppLanguage { model.language }

    var body: some View {
        let detected = model.snapshot.detectedSources()
        let active = Set(model.settings.activeSources(in: model.snapshot))
        let cardsSpace = cardsSpace
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let providers = model.settings.orderedProviders.filter {
            (showAll || !query.isEmpty || active.contains($0)) && SourceCatalog.matches($0, query: query)
        }
        let saved = model.snapshot.records.reduce(into: [Provider: Int]()) { counts, item in counts[item.provider, default: 0] += 1 }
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
                HStack(spacing: 14) {
                    TextField(l.text("Search the source catalog", "搜索数据源目录"), text: $search)
                        .textFieldStyle(.roundedBorder)
                    Toggle(l.text("Show all sources", "显示全部数据源"), isOn: $showAll)
                        .toggleStyle(.switch)
                        .fixedSize()
                }
                if providers.isEmpty {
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
                } else {
                    AdaptiveCardColumns(minimumCardWidth: 282) {
                        ForEach(drag?.order ?? providers) { provider in
                            SourceCard(model: model, provider: provider, peers: providers, detected: detected.contains(provider), active: active.contains(provider),
                                       saved: saved[provider, default: 0], reorderHandle: { session in handleDrag(session, provider: provider, visible: providers) },
                                       editPath: { editing = provider }, change: { change(provider, to: $0, path: $1) },
                                       restore: { model.modifySettings { $0.restoreSource(provider) } })
                                .opacity(drag?.provider == provider ? 0.55 : 1)
                                .onGeometryChange(for: CGRect.self) { proxy in
                                    proxy.frame(in: .named(cardsSpace))
                                } action: { frame in cardFrames[provider] = frame }
                                .contextMenu { ProviderMoveActions(provider: provider, peers: providers, model: model, preserveHidden: true) }
                        }
                    }
                    .coordinateSpace(name: cardsSpace)
                    .contentShape(Rectangle())
                    .dropDestination(for: String.self, isEnabled: providers.count > 1) { items, session in
                        guard session.localSession != nil, items.count == 1,
                              var drag, items.first == Self.dragPayload(drag.provider), drag.baseOrder == providers
                        else { return }
                        if let target = providers.first(where: { cardFrames[$0]?.contains(session.location) == true }) {
                            _ = drag.hover(over: target, at: session.location)
                        }
                        model.modifySettings { $0.applyVisibleProviderOrder(drag.order) }
                        self.drag = nil
                    }
                    .dropConfiguration { session in
                        DropConfiguration(operation: drag != nil && session.localSession != nil && session.itemsCount == 1 ? .move : .cancel)
                    }
                    .onDropSessionUpdated { session in
                        guard session.localSession != nil, var drag, drag.baseOrder == providers else { return }
                        switch session.phase {
                        case .entering, .active:
                            guard let target = providers.first(where: { cardFrames[$0]?.contains(session.location) == true }),
                                  drag.hover(over: target, at: session.location) else { return }
                            withAnimation(reorderAnimation) { self.drag = drag }
                        case .exiting:
                            drag.restore()
                            withAnimation(reorderAnimation) { self.drag = drag }
                        default:
                            break
                        }
                    }
                }
            }
            .padding(28)
            .frame(maxWidth: 1200)
            .frame(maxWidth: .infinity)
        }
        .onChange(of: providers) { drag = nil }
        .sheet(item: $editing) { provider in
            SourcePathSheet(provider: provider, initialPath: model.settings.sourcePreference(for: provider).path ?? "", language: l) { path in
                let preference = model.settings.sourcePreference(for: provider)
                let mode = preference.mode == .removed || !active.contains(provider) ? SourceMode.added : preference.mode
                return change(provider, to: mode, path: path)
            }
        }
    }

    private var reorderAnimation: Animation? { reduceMotion ? nil : .easeInOut(duration: 0.17) }

    fileprivate static func dragPayload(_ provider: Provider) -> String {
        "clis-token-usage/source-card/" + provider.rawValue
    }

    private func handleDrag(_ session: DragSession, provider: Provider, visible: [Provider]) {
        switch session.phase {
        case .initial, .active:
            guard visible.count > 1, drag?.id != session.id else { return }
            drag = SourceCardDrag(id: session.id, provider: provider, baseOrder: visible)
        case .ended(let operation):
            let id = session.id
            if operation == .move {
                // The destination may still be resolving its payload, or the
                // gesture may have been accepted by an unrelated destination.
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(600))
                    clearDrag(id)
                }
            } else {
                clearDrag(id)
            }
        case .dataTransferCompleted:
            let id = session.id
            Task { @MainActor in
                await Task.yield()
                clearDrag(id)
            }
        @unknown default:
            clearDrag(session.id)
        }
    }

    private func clearDrag(_ id: DragSession.ID) {
        if drag?.id == id { withAnimation(reorderAnimation) { drag = nil } }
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

private struct SourceCardDrag {
    let id: DragSession.ID
    let provider: Provider
    let baseOrder: [Provider]
    private(set) var order: [Provider]
    private var lastMove: CGPoint?

    init(id: DragSession.ID, provider: Provider, baseOrder: [Provider]) {
        self.id = id
        self.provider = provider
        self.baseOrder = baseOrder
        order = baseOrder
    }

    mutating func hover(over target: Provider, at point: CGPoint) -> Bool {
        // Cards move beneath the pointer during the animation. Wait for actual
        // pointer movement before making another change to the draft.
        if let lastMove, hypot(point.x - lastMove.x, point.y - lastMove.y) < 4 { return false }
        guard provider != target, let from = order.firstIndex(of: provider),
              let to = order.firstIndex(of: target) else { return false }
        order.remove(at: from)
        order.insert(provider, at: to)
        lastMove = point
        return true
    }

    mutating func restore() {
        order = baseOrder
        lastMove = nil
    }
}

private struct SourceCard: View {
    let model: UsageAppModel
    let provider: Provider
    let peers: [Provider]
    let detected: Bool
    let active: Bool
    let saved: Int
    let reorderHandle: (DragSession) -> Void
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
                if peers.count > 1 {
                    Image(systemName: "line.3.horizontal")
                        .font(.caption.weight(.medium)).foregroundStyle(.tertiary)
                        .padding(4)
                        .contentShape(Rectangle())
                        .draggable(SourcesView.dragPayload(provider)) {
                            Label(provider.name, systemImage: "line.3.horizontal").padding(8)
                        }
                        .dragConfiguration(DragConfiguration(
                            operationsWithinApp: .init(allowCopy: false, allowMove: true),
                            operationsOutsideApp: .init(allowCopy: false)
                        ))
                        .onDragSessionUpdated(reorderHandle)
                        .help(l.text("Drag to reorder this source", "拖动以重新排序此数据源"))
                        .accessibilityHidden(true)
                }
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
                        ForEach(row.status.windows) { window in quota(window) }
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

    private func quota(_ window: QuotaWindow) -> some View {
        let measure = model.settings.menuBar.measure
        let fraction = measure.fraction(for: window)
        return VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(l.quotaTitle(window.name)).fontWeight(.medium)
                Spacer(minLength: 2)
                Text(fraction, format: .percent.precision(.fractionLength(0...1)))
                    .monospacedDigit()
                Text(measure.title(l)).foregroundStyle(.secondary)
            }
            ProgressView(value: fraction).tint(quotaColor(window, provider: provider))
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
