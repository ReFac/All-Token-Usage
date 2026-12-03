import SwiftUI
import UsageCore

struct SkillsManagerView: View {
    private enum Tab: Hashable { case installed, discover, history }

    let language: AppLanguage
    let remoteHosts: [RemoteHost]
    @AppStorage("skills.selectedHost") private var host = ""
    @State private var operations: [SkillManagerClient.Operation] = []
    @State private var retention = 24
    @State private var draftRetention = 24
    @State private var selectedEntries: [String: SkillManagerClient.Entry] = [:]
    @State private var batchAction: SkillManagerClient.Action?
    @State private var batchTargets: Set<String> = []

    @Environment(\.appPalette) private var palette
    @State private var tab = Tab.installed
    @State private var installedSearch = ""
    @State private var discoverySearch = ""
    @State private var installed: [SkillManagerClient.Installed]?
    @State private var catalog: [SkillManagerClient.Entry]?
    @State private var targets: [SkillManagerClient.Target] = []
    @State private var hiddenTargets: Set<String> = []
    @State private var draftHiddenTargets: Set<String> = []
    @State private var showsSettings = false
    @State private var canUndo = false
    @State private var requestID: UUID?
    @State private var activeAction: SkillManagerClient.Action?
    @State private var message: String?
    @State private var lastUninstall = false
    @State private var syncReport: SkillManagerClient.SyncReport?
    @State private var preview: SkillManagerClient.Preview?
    @State private var localSource: String?
    @State private var chosen: Set<String> = []
    @State private var page = 0
    @State private var compactTargets = false

    private let targetSize: CGFloat = 30
    private let targetSpacing: CGFloat = 4
    private var busy: Bool { activeAction != nil }
    private var availableTargets: [SkillManagerClient.Target] { targets.filter { $0.available != false } }
    private var visibleTargets: [SkillManagerClient.Target] { availableTargets.filter { !hiddenTargets.contains($0.id) } }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            controls
            Divider()
            if let message, preview == nil {
                Label(message, systemImage: "exclamationmark.circle")
                    .foregroundStyle(Color.orange)
                    .font(.callout)
                    .textSelection(.enabled)
                    .padding(.vertical, 8)
            }
            if let syncReport { syncFeedback(syncReport) }
            ScrollView {
                switch tab {
                case .installed: installedList
                case .discover: discoverList
                case .history: historyList
                }
            }
        }
        .frame(maxWidth: 1080)
        .onGeometryChange(for: Bool.self) { $0.size.width < 560 } action: { compactTargets = $0 }
        .padding(.horizontal, 24)
        .padding(.top, 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .toolbar {
            ToolbarItemGroup(placement: .automatic) {
                Button(language.text("Skill CLI settings", "Skill 栏设置"), systemImage: "slider.horizontal.3") {
                    draftHiddenTargets = hiddenTargets
                    draftRetention = retention
                    showsSettings = true
                }
                .help(language.text("Choose CLI tools to show and sync", "选择显示和同步的 CLI"))
                .disabled(busy || targets.isEmpty)
                .popover(isPresented: $showsSettings) { cliSettings }
                if canUndo {
                    Button(language.text("Undo", "撤销"), systemImage: "arrow.uturn.backward") { load(.undo) }
                        .help(language.text("Undo the last sync change", "撤销最近一次同步更改"))
                        .disabled(busy)
                }
                Button(language.text("Refresh skills", "刷新 Skill"), systemImage: "arrow.clockwise") {
                    if tab == .discover { discover(refresh: true) } else { load(.list) }
                }
                .help(language.text("Refresh skills", "刷新 Skill"))
                .keyboardShortcut("r")
                .disabled(busy)
            }
        }
        .task(id: host) {
            if !host.isEmpty && !remoteHosts.contains(where: { $0.destination == host }) {
                host = ""
                return
            }
            requestID = nil
            activeAction = nil
            preview = nil
            batchAction = nil
            showsSettings = false
            installed = nil
            catalog = nil
            targets = []
            hiddenTargets = []
            operations = []
            canUndo = false
            selectedEntries = [:]
            page = 0
            if await perform(.list), tab == .discover { discover() }
        }
        .onChange(of: remoteHosts) { _, current in
            if !host.isEmpty && !current.contains(where: { $0.destination == host }) { host = "" }
        }
        .onChange(of: tab) { _, value in
            selectedEntries.removeAll()
            message = nil
            syncReport = nil
            if value == .discover && catalog == nil { discover() }
        }
        .sheet(item: $preview) { item in installSheet(item) }
        .sheet(isPresented: Binding(get: { batchAction != nil }, set: { if !$0 { batchAction = nil } })) {
            if let action = batchAction { batchSheet(action) }
        }
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 12) {
                tabButton(.installed, title: language.text("My Skills", "我的"))
                tabButton(.discover, title: language.text("Discover", "发现"))
                tabButton(.history, title: language.text("History", "操作记录"))
                Spacer(minLength: 0)
                Picker(language.text("Skill host", "Skill 主机"), selection: $host) {
                    Text(language.text("This Mac", "当前 Mac")).tag("")
                    ForEach(remoteHosts) { Text($0.destination).tag($0.destination) }
                }
                .labelsHidden()
                .frame(maxWidth: 180, alignment: .trailing)
                .disabled(busy && activeAction != .list && activeAction != .discover)
                if busy {
                    ProgressView().controlSize(.small)
                        .accessibilityLabel(language.text("Loading skills", "正在加载 Skill"))
                }
                if !compactTargets && tab != .history { skillSearch }
            }
            if compactTargets && tab != .history { skillSearch.padding(.bottom, 4) }
        }
    }

    private var skillSearch: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
            TextField(tab == .installed ? language.text("Search skills", "搜索 Skill")
                      : language.text("Search or paste a GitHub / skills.sh link", "搜索或粘贴 GitHub / skills.sh 链接"),
                      text: tab == .installed ? $installedSearch : $discoverySearch)
                .textFieldStyle(.plain)
                .onSubmit { if tab == .discover { discover() } }
            if tab == .discover {
                Button(language.text("Search", "搜索")) { discover() }.disabled(busy)
            }
        }
        .padding(6)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 6))
        .frame(maxWidth: 360)
    }

    private func tabButton(_ value: Tab, title: String) -> some View {
        let active = tab == value
        return Button { tab = value } label: {
            Text(title)
                .font(.callout.weight(active ? .semibold : .regular))
                .foregroundStyle(active ? .primary : .secondary)
                .fixedSize()
                .padding(.horizontal, 4)
                .padding(.vertical, 9)
                .overlay(alignment: .bottom) {
                    if active { Capsule().fill(palette.accent).frame(height: 2) }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(active ? .isSelected : [])
        .disabled(busy)
    }

    private var installedList: some View {
        let term = installedSearch.trimmingCharacters(in: .whitespacesAndNewlines)
        let rows = (installed ?? []).filter {
            term.isEmpty || [$0.entry.name, $0.entry.description, $0.entry.repository ?? ""]
                .contains { $0.localizedStandardContains(term) }
        }
        return LazyVStack(alignment: .leading, spacing: 0) {
            if installed != nil {
                selectionBar(count: rows.count)
            }
            if installed != nil && rows.isEmpty && !busy {
                ContentUnavailableView(term.isEmpty ? language.text("No skills on this host", "此主机暂无 Skill")
                                       : language.text("No matching skills", "暂无匹配的 Skill"), systemImage: "puzzlepiece.extension")
            }
            ForEach(rows) { row in
                HStack(spacing: 10) {
                    rowSelection(row.entry)
                    details(row.entry)
                    if !visibleTargets.isEmpty { targetButtons(for: row) }
                    let removable = visibleTargets.map(\.id).filter { row.isInstalled($0) && !row.isLocked($0) }
                    Button {
                        load(.bulkUninstall, targets: removable, slugs: [row.entry.slug])
                    } label: { Image(systemName: "trash") }
                    .buttonStyle(.borderless)
                    .help(language.text("Uninstall from removable CLI targets", "从可卸载的 CLI 中快速卸载"))
                    .accessibilityLabel(language.text("Uninstall ", "卸载 ") + row.entry.name)
                    .disabled(busy || removable.isEmpty)
                }
                .padding(.vertical, 10)
                Divider()
            }
        }
        .padding(.bottom, 12)
    }

    private func targetButtons(for row: SkillManagerClient.Installed) -> some View {
        let targets = visibleTargets
        let columns = compactTargets ? min(4, targets.count) : targets.count
        return Grid(alignment: .trailing, horizontalSpacing: targetSpacing, verticalSpacing: targetSpacing) {
            GridRow { ForEach(targets.prefix(columns)) { targetButton($0, for: row) } }
            if columns < targets.count {
                GridRow { ForEach(targets.dropFirst(columns)) { targetButton($0, for: row) } }
            }
        }
        .fixedSize()
    }

    private var discoverList: some View {
        let rows = catalog ?? []
        let pages = DashboardPagination(count: rows.count, selected: page)
        return LazyVStack(alignment: .leading, spacing: 0) {
            if catalog != nil { selectionBar(count: rows.count) }
            if catalog != nil && rows.isEmpty && !busy {
                ContentUnavailableView(language.text("No matching skills", "暂无匹配的 Skill"), systemImage: "magnifyingglass")
            }
            ForEach(rows[pages.range]) { entry in
                HStack(spacing: 10) {
                    rowSelection(entry)
                    details(entry, showRepository: true)
                    if let row = installedForEntry(entry) {
                        let active = visibleTargets.filter { row.isInstalled($0.id) }
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 28), spacing: 3)], spacing: 3) {
                            ForEach(active) { target in
                                targetMark(target, installed: true, locked: row.isLocked(target.id)).help(target.name)
                            }
                        }
                        .frame(width: CGFloat(min(active.count, 4)) * 31)
                    }
                    if let url = entry.url {
                        Link(destination: url) {
                            Image(systemName: "arrow.up.right.square")
                        }
                        .accessibilityLabel(language.text("Open source", "打开来源"))
                        .help(language.text("Open source", "打开来源"))
                    }
                    Button(language.text("Review", "预览")) { load(.inspect, entry: entry) }.disabled(busy)
                }
                .padding(.vertical, 10)
                Divider()
            }
            if pages.pages > 1 {
                HStack {
                    Spacer()
                    DashboardPageControls(pagination: pages, page: $page, language: language)
                }
                .padding(.vertical, 6)
            }
        }
        .padding(.bottom, 12)
    }

    private func installedForEntry(_ entry: SkillManagerClient.Entry) -> SkillManagerClient.Installed? {
        installed?.first { row in row.entry.slug == entry.slug &&
            (row.entry.repository == nil || entry.repository == nil || row.entry.repository == entry.repository) }
    }

    private func resultCount(_ count: Int) -> some View {
        let formatted = count.formatted(.number.locale(language.locale))
        return Text(language.text(count == 1 ? "1 skill" : "\(formatted) skills", "\(formatted) 项 Skill"))
            .font(.caption)
            .foregroundStyle(.secondary)
            .padding(.vertical, 10)
            .accessibilityAddTraits(.isHeader)
    }

    private func details(_ entry: SkillManagerClient.Entry, showRepository: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(entry.name).font(.headline).lineLimit(1).help(entry.name)
            if showRepository, let repo = entry.repository {
                Text(repo).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            if !entry.description.isEmpty {
                Text(entry.description).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    .help(entry.description)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func targetButton(_ target: SkillManagerClient.Target, for row: SkillManagerClient.Installed) -> some View {
        let enabled = row.enabled.contains(target.id)
        let external = !enabled && row.external.contains(target.id)
        let locked = row.isLocked(target.id)
        let state = locked ? language.text("Installed · protected", "已安装 · 受保护")
            : row.isInstalled(target.id) ? language.text("Installed · click to uninstall", "已安装 · 点击卸载") : language.text("Install", "安装")
        return Button {
            if locked, external {
                load(.inspect, entry: row.entry, source: target.id)
            } else if locked {
                message = language.text("This installed copy is in use or protected from removal.",
                                        "此安装副本正在使用或受卸载保护。")
            } else if enabled || external {
                load(.bulkUninstall, targets: [target.id], slugs: [row.entry.slug])
            } else if row.managed {
                load(.bulkInstall, targets: [target.id], slugs: [row.entry.slug])
            } else if let source = row.external.first {
                load(.inspect, entry: row.entry, source: source, targets: [target.id])
            }
        } label: {
            targetMark(target, installed: row.isInstalled(target.id), locked: locked)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(busy)
        .accessibilityLabel(target.name)
        .accessibilityValue(state)
        .help(target.name + " · " + state)
    }

    private func targetMark(_ target: SkillManagerClient.Target, installed: Bool, locked: Bool) -> some View {
        Group {
            if let provider = Provider(rawValue: target.id) { ProviderMark(provider: provider, size: 24) }
            else { Image(systemName: "terminal").frame(width: 24, height: 24) }
        }
        .saturation(installed ? 1 : 0)
        .opacity(installed ? 1 : 0.55)
        .frame(width: targetSize, height: targetSize)
        .background(installed ? palette.accent.opacity(0.16) : Color.clear, in: RoundedRectangle(cornerRadius: 7))
        .overlay(alignment: .bottomTrailing) {
            if installed { badge("checkmark", color: .green) }
        }
        .overlay(alignment: .topLeading) {
            if locked { badge("lock.fill", color: .orange) }
        }
        .accessibilityHidden(true)
    }

    private func badge(_ symbol: String, color: Color) -> some View {
        Image(systemName: symbol)
            .font(.system(size: 8, weight: .bold))
            .foregroundStyle(color)
            .frame(width: 13, height: 13)
            .background(palette.panel, in: Circle())
    }

    private func rowSelection(_ entry: SkillManagerClient.Entry) -> some View {
        Toggle(isOn: Binding(get: { selectedEntries[entry.id] != nil }, set: { select in
            if select { selectedEntries[entry.id] = entry } else { selectedEntries.removeValue(forKey: entry.id) }
        })) { Text(language.text("Select ", "选择 ") + entry.name) }
            .labelsHidden().toggleStyle(.checkbox).disabled(busy)
    }

    private func selectionBar(count: Int) -> some View {
        HStack {
            if selectedEntries.isEmpty { resultCount(count) }
            else {
                Text(language.text("\(selectedEntries.count) selected", "已选 \(selectedEntries.count) 项"))
                    .font(.caption).foregroundStyle(.secondary)
                Button(language.text("Clear", "清除选择")) { selectedEntries.removeAll() }.buttonStyle(.link)
            }
            Spacer()
            if tab == .installed && selectedEntries.isEmpty {
                Button(language.text("Sync all skills", "一键同步全部")) { load(.syncAll) }
                    .help(language.text("Sync every skill on this host to the configured CLI tools", "将此主机的全部 Skill 同步到已勾选的 CLI"))
                    .disabled(busy || installed?.isEmpty != false || visibleTargets.isEmpty)
            }
            Button(language.text("Install selected", "安装所选")) { beginBatch(.bulkInstall) }
                .disabled(busy || selectedEntries.isEmpty || eligibleTargets(.bulkInstall).isEmpty)
            if tab == .installed {
                Button(language.text("Uninstall selected", "卸载所选")) { beginBatch(.bulkUninstall) }
                    .disabled(busy || selectedEntries.isEmpty || eligibleTargets(.bulkUninstall).isEmpty)
            }
        }
        .controlSize(.small)
        .padding(.vertical, 4)
    }

    private func eligibleTargets(_ action: SkillManagerClient.Action) -> [SkillManagerClient.Target] {
        let selectedSlugs = Set(selectedEntries.values.map(\.slug))
        let installedRows = (installed ?? []).filter { selectedSlugs.contains($0.entry.slug) }
        return visibleTargets.filter { target in
            if action == .bulkUninstall {
                return installedRows.contains { $0.isInstalled(target.id) && !$0.isLocked(target.id) }
            }
            return !selectedEntries.isEmpty &&
                (installedRows.count < selectedSlugs.count || installedRows.contains { !$0.isInstalled(target.id) })
        }
    }

    private func beginBatch(_ action: SkillManagerClient.Action) {
        batchTargets = Set(eligibleTargets(action).map(\.id))
        batchAction = action
    }

    private func batchSheet(_ action: SkillManagerClient.Action) -> some View {
        let remove = action == .bulkUninstall
        let title = remove ? language.text("Uninstall selected", "卸载所选") : language.text("Install selected", "安装所选")
        return VStack(alignment: .leading, spacing: 14) {
            Text(title).font(.headline)
            Text(language.text("\(selectedEntries.count) skills", "\(selectedEntries.count) 项 Skill") + " · " +
                 (host.isEmpty ? language.text("This Mac", "当前 Mac") : host))
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(eligibleTargets(action)) { target in
                        Toggle(target.name, isOn: Binding(get: { batchTargets.contains(target.id) }, set: { on in
                            if on { batchTargets.insert(target.id) } else { batchTargets.remove(target.id) }
                        })).toggleStyle(.checkbox)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }.frame(maxHeight: 200)
            HStack {
                Spacer()
                Button(language.text("Cancel", "取消")) { batchAction = nil }
                Button(title) {
                    let entries = selectedEntries.values.sorted { $0.id < $1.id }
                    let destinations = batchTargets.sorted()
                    batchAction = nil
                    load(action, targets: destinations, slugs: tab == .installed ? entries.map(\.slug) : [],
                         entries: tab == .discover ? entries : [])
                }
                .keyboardShortcut(.defaultAction)
                .disabled(batchTargets.isEmpty)
            }
        }.padding(20).frame(width: 350)
    }

    private var historyList: some View {
        LazyVStack(alignment: .leading, spacing: 0) {
            if operations.isEmpty && !busy {
                ContentUnavailableView(language.text("No recent operations", "暂无操作记录"), systemImage: "clock.arrow.circlepath")
            }
            ForEach(operations) { op in
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(Self.operationTitle(op.kind, language)).font(.headline)
                        if let date = (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(op.timestamp)) ??
                            (try? Date.ISO8601FormatStyle().parse(op.timestamp)) {
                            Text(date.formatted(.dateTime.year().month().day().hour().minute().locale(language.locale)))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        DisclosureGroup(language.text("\(op.changes.count) changes", "\(op.changes.count) 项更改")) {
                            ForEach(Array(op.changes.enumerated()), id: \.offset) { _, change in
                                Text(operationChangeLabel(change))
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }.font(.caption)
                    }
                    Spacer()
                    Button(language.text("Roll back", "回滚")) { load(.undo, operationID: op.id) }
                        .disabled(!op.canUndo || busy)
                }.padding(.vertical, 8)
                Divider()
            }
        }
    }

    private func operationChangeLabel(_ change: SkillManagerClient.Operation.Change) -> String {
        let action = change.installed ? language.text("Installed", "安装") : language.text("Uninstalled", "卸载")
        let target = targets.first { $0.id == change.target }?.name ?? change.target
        return "\(action) · \(change.slug) · \(target)"
    }

    private static func operationTitle(_ kind: String, _ language: AppLanguage) -> String {
        switch kind {
        case "install": language.text("Installed", "安装")
        case "uninstall": language.text("Uninstalled", "卸载")
        case "rollback": language.text("Rollback", "回滚")
        default: language.text("Updated CLI targets", "更新 CLI 目标")
        }
    }

    private var cliSettings: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(language.text("Skill CLI settings", "Skill 栏设置")).font(.headline)
            Text(language.text("Choose the CLI tools available in the installation and uninstall lists.",
                               "选择安装和卸载面板中显示的 CLI。"))
                .font(.caption).foregroundStyle(.secondary)
            if availableTargets.isEmpty {
                Text(language.text("No supported CLI tools detected on this host.", "此主机未检测到支持的 CLI。"))
                    .font(.caption).foregroundStyle(.secondary)
            }
            LazyVGrid(columns: [GridItem(.flexible(), alignment: .leading), GridItem(.flexible(), alignment: .leading)],
                      alignment: .leading, spacing: 9) {
                ForEach(availableTargets) { target in
                    Toggle(target.name, isOn: Binding(
                        get: { !draftHiddenTargets.contains(target.id) },
                        set: { shown in
                            if shown { draftHiddenTargets.remove(target.id) } else { draftHiddenTargets.insert(target.id) }
                        }
                    )).toggleStyle(.checkbox)
                }
            }
            Picker(language.text("Keep history", "记录保留时间"), selection: $draftRetention) {
                Text(language.text("24 hours", "24 小时")).tag(24)
                Text(language.text("7 days", "7 天")).tag(168)
                Text(language.text("30 days", "30 天")).tag(720)
            }
            HStack {
                Button(language.text("Select all", "全选")) { draftHiddenTargets.subtract(availableTargets.map(\.id)) }
                    .disabled(!availableTargets.contains { draftHiddenTargets.contains($0.id) })
                Spacer()
                Button(language.text("Cancel", "取消")) { showsSettings = false }
                Button(language.text("Save", "保存")) {
                    showsSettings = false
                    load(.configure, targets: Array(draftHiddenTargets), retentionHours: draftRetention)
                }
                .keyboardShortcut(.defaultAction)
                .disabled(draftHiddenTargets == hiddenTargets && draftRetention == retention)
            }
        }
        .padding(16)
        .frame(width: 320)
    }

    private func syncFeedback(_ report: SkillManagerClient.SyncReport) -> some View {
        let summary = if report.skills == 0 && report.errors.isEmpty {
            language.text("All selected CLI tools are up to date.", "所选 CLI 的 Skill 已是最新。")
        } else if lastUninstall {
            language.text("Uninstalled \(report.installations) CLI copies", "已卸载 \(report.installations) 处 CLI 安装")
        } else {
            language.text("Synced \(report.skills) skills · \(report.installations) new installations",
                          "已同步 \(report.skills) 项 Skill · 新增 \(report.installations) 处安装")
        }
        return VStack(alignment: .leading, spacing: 6) {
            Text(summary)
            if !report.errors.isEmpty {
                DisclosureGroup(language.text("\(report.errors.count) sync issues", "\(report.errors.count) 项同步问题")) {
                    ScrollView {
                        Text(report.errors.joined(separator: "\n")).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 110)
                }
                .foregroundStyle(Color.orange)
            }
        }
        .font(.callout)
        .foregroundStyle(.secondary)
        .padding(.vertical, 8)
    }

    private func installSheet(_ item: SkillManagerClient.Preview) -> some View {
        let existing = installedForEntry(item.entry)
        let locked = Set(existing?.locked ?? existing?.external ?? [])
        let fixed = locked.union(existing?.external ?? [])
        return VStack(alignment: .leading, spacing: 14) {
            details(item.entry, showRepository: true)
            ScrollView {
                Text(item.manifest).font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
            }
            .frame(minHeight: 120, idealHeight: 250)
            .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 8))
            Text(language.text("Sync to", "同步到")).font(.headline)
            if visibleTargets.isEmpty {
                Text(language.text("No CLI targets available.", "没有可用的 CLI 目标。"))
                    .font(.caption).foregroundStyle(.secondary)
            }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 148), alignment: .leading)], alignment: .leading) {
                ForEach(visibleTargets) { target in
                    HStack(spacing: 5) {
                        Toggle(target.name, isOn: Binding(
                            get: { chosen.contains(target.id) || fixed.contains(target.id) },
                            set: { selected in
                                if selected { chosen.insert(target.id) } else { chosen.remove(target.id) }
                            }
                        )).labelsHidden().toggleStyle(.checkbox).disabled(fixed.contains(target.id) || busy)
                        targetMark(target, installed: existing?.isInstalled(target.id) == true,
                                   locked: locked.contains(target.id))
                        Text(target.name).lineLimit(1)
                    }
                }
            }
            if let message {
                Text(message).foregroundStyle(Color.orange).font(.caption).textSelection(.enabled)
            }
            HStack {
                if busy { ProgressView().controlSize(.small) }
                Spacer()
                Button(language.text("Cancel", "取消")) { preview = nil }.keyboardShortcut(.cancelAction)
                Button(language.text("Install and sync", "安装并同步")) {
                    let action: SkillManagerClient.Action = existing?.managed == true && localSource != nil ? .set : .install
                    load(action, entry: item.entry, source: localSource, targets: Array(chosen))
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!visibleTargets.contains(where: { chosen.contains($0.id) }) || busy)
            }
        }
        .padding(20)
        .frame(width: 550)
    }

    private func discover(refresh: Bool = false) {
        let query = discoverySearch.trimmingCharacters(in: .whitespacesAndNewlines)
        Task {
            if await perform(.discover, query: query, refresh: refresh) {
                page = 0
            }
        }
    }

    private func load(_ action: SkillManagerClient.Action, entry: SkillManagerClient.Entry? = nil,
                      source: String? = nil, targets: [String] = [], slugs: [String] = [],
                      entries: [SkillManagerClient.Entry] = [], retentionHours: Int? = nil, operationID: String? = nil) {
        Task { await perform(action, entry: entry, source: source, targets: targets, slugs: slugs,
                             entries: entries, retentionHours: retentionHours, operationID: operationID) }
    }

    @discardableResult
    private func perform(_ action: SkillManagerClient.Action, query: String = "", refresh: Bool = false,
                         entry: SkillManagerClient.Entry? = nil, source: String? = nil, targets selected: [String] = [],
                         slugs: [String] = [], entries: [SkillManagerClient.Entry] = [],
                         retentionHours: Int? = nil, operationID: String? = nil) async -> Bool {
        guard !busy else { return false }
        let destination = host
        let id = UUID()
        requestID = id
        activeAction = action
        message = nil
        syncReport = nil
        defer {
            if requestID == id {
                requestID = nil
                activeAction = nil
            }
        }
        do {
            let response = try await SkillManagerClient.request(action, query: query, refresh: refresh,
                                                                entry: entry, source: source, targets: selected, slugs: slugs,
                                                                entries: entries, host: destination.isEmpty ? nil : destination,
                                                                retentionHours: retentionHours, operationID: operationID)
            guard requestID == id && host == destination else { return false }
            if let history = response.history { operations = history }
            if let hours = response.retentionHours { retention = hours }
            if action == .bulkInstall || action == .bulkUninstall {
                if response.syncReport?.errors.isEmpty != false { selectedEntries.removeAll() }
                lastUninstall = action == .bulkUninstall
            } else { lastUninstall = false }
            if let installed = response.installed { self.installed = installed }
            if let targets = response.targets { self.targets = targets }
            if let hidden = response.hiddenTargets { hiddenTargets = Set(hidden) }
            if let report = response.syncReport { syncReport = report }
            if let canUndo = response.canUndo { self.canUndo = canUndo }
            if let entries = response.entries { catalog = entries }
            if let proposal = response.preview {
                localSource = source
                let existing = installedForEntry(proposal.entry)
                chosen = Set(existing?.enabled ?? [])
                let defaults = selected.isEmpty ? visibleTargets.map(\.id) : selected
                chosen.formUnion(Set(defaults).subtracting(existing?.external ?? []))
                preview = proposal
            }
            if action == .set { preview = nil }
            if action == .install {
                preview = nil
                installedSearch = ""
                tab = .installed
            }
            return true
        } catch {
            guard requestID == id && host == destination else { return false }
            message = language.text(error.localizedDescription, "Skill 操作失败 · " + error.localizedDescription)
            return false
        }
    }
}
