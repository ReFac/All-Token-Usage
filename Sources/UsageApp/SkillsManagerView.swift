import SwiftUI
import UsageCore

struct SkillsManagerView: View {
    private enum Tab: Hashable { case installed, discover }

    let language: AppLanguage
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
    @State private var activeAction: SkillManagerClient.Action?
    @State private var message: String?
    @State private var syncReport: SkillManagerClient.SyncReport?
    @State private var preview: SkillManagerClient.Preview?
    @State private var localSource: String?
    @State private var chosen: Set<String> = []
    @State private var page = 0
    @State private var compactTargets = false

    private let targetSize: CGFloat = 30
    private let targetSpacing: CGFloat = 4
    private var busy: Bool { activeAction != nil }
    private var visibleTargets: [SkillManagerClient.Target] { targets.filter { !hiddenTargets.contains($0.id) } }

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
                if tab == .installed {
                    installedList
                } else {
                    discoverList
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
        .task { await perform(.list) }
        .onChange(of: tab) { _, value in
            message = nil
            syncReport = nil
            if value == .discover && catalog == nil { discover() }
        }
        .sheet(item: $preview) { item in installSheet(item) }
    }

    private var controls: some View {
        HStack(spacing: 14) {
            tabButton(.installed, title: language.text("My Skills", "我的"))
            tabButton(.discover, title: language.text("Discover", "发现"))
            Spacer(minLength: 12)
            if busy {
                ProgressView()
                    .controlSize(.small)
                    .accessibilityLabel(activeAction == .syncAll ? language.text("Syncing skills", "正在同步 Skill")
                                                                : language.text("Loading skills", "正在加载 Skill"))
            }
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                TextField(tab == .installed ? language.text("Search local skills", "搜索本机 Skill")
                          : language.text("Search or paste a GitHub / skills.sh link", "搜索或粘贴 GitHub / skills.sh 链接"),
                          text: tab == .installed ? $installedSearch : $discoverySearch)
                    .textFieldStyle(.plain)
                    .onSubmit { if tab == .discover { discover() } }
            }
            .padding(6)
            .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 6))
            .frame(maxWidth: 360)
            if tab == .discover {
                Button(language.text("Search", "搜索")) { discover() }
                    .disabled(busy)
            }
        }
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
                HStack {
                    resultCount(rows.count)
                    Spacer()
                    Button(language.text("Sync all skills", "一键同步全部"), systemImage: "arrow.down.circle") { load(.syncAll) }
                        .controlSize(.small)
                        .help(language.text("Sync all local skills to the selected CLI tools", "将全部本机 Skill 同步到所选 CLI"))
                        .disabled(busy || installed?.isEmpty != false || visibleTargets.isEmpty)
                }
            }
            if installed != nil && rows.isEmpty && !busy {
                ContentUnavailableView(term.isEmpty ? language.text("No local skills", "暂无本机 Skill")
                                       : language.text("No matching skills", "暂无匹配的 Skill"), systemImage: "puzzlepiece.extension")
            }
            ForEach(rows) { row in
                HStack(spacing: 16) {
                    details(row.entry)
                    if !visibleTargets.isEmpty { targetButtons(for: row) }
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
            if catalog != nil { resultCount(rows.count) }
            if catalog != nil && rows.isEmpty && !busy {
                ContentUnavailableView(language.text("No matching skills", "暂无匹配的 Skill"), systemImage: "magnifyingglass")
            }
            ForEach(rows[pages.range]) { entry in
                HStack(spacing: 14) {
                    details(entry, showRepository: true)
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
        let active = enabled || external
        let state = external ? language.text("Installed locally", "本机已安装")
            : enabled ? language.text("Synced", "已同步") : language.text("Off", "关闭")
        return Button {
            if external {
                load(.inspect, entry: row.entry, source: target.id)
            } else if row.managed {
                var selected = Set(row.enabled)
                if enabled { selected.remove(target.id) } else { selected.insert(target.id) }
                load(.set, entry: row.entry, targets: Array(selected))
            } else if let source = row.external.first {
                load(.inspect, entry: row.entry, source: source, targets: [target.id])
            }
        } label: {
            Group {
                if let provider = Provider(rawValue: target.id) { ProviderMark(provider: provider, size: 24) }
                else { Image(systemName: "terminal").frame(width: 24, height: 24) }
            }
            .saturation(active ? 1 : 0)
            .opacity(active ? 1 : 0.55)
            .frame(width: targetSize, height: targetSize)
            .background(active ? palette.accent.opacity(0.16) : Color.clear, in: RoundedRectangle(cornerRadius: 7))
            .overlay(alignment: .bottomTrailing) {
                if active {
                    Image(systemName: external ? "lock.fill" : "checkmark")
                        .font(.system(size: 7, weight: .bold))
                        .foregroundStyle(external ? Color.secondary : Color.green)
                        .frame(width: 12, height: 12)
                        .background(palette.panel, in: Circle())
                        .accessibilityHidden(true)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(busy)
        .accessibilityLabel(target.name)
        .accessibilityValue(state)
        .help(target.name + " · " + state)
    }

    private var cliSettings: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(language.text("Skill CLI settings", "Skill 栏设置")).font(.headline)
            Text(language.text("Choose which tools appear and receive skills when you sync all.",
                               "选择要显示并参与一键同步的 CLI。"))
                .font(.caption).foregroundStyle(.secondary)
            LazyVGrid(columns: [GridItem(.flexible(), alignment: .leading), GridItem(.flexible(), alignment: .leading)],
                      alignment: .leading, spacing: 9) {
                ForEach(targets) { target in
                    Toggle(target.name, isOn: Binding(
                        get: { !draftHiddenTargets.contains(target.id) },
                        set: { shown in
                            if shown { draftHiddenTargets.remove(target.id) } else { draftHiddenTargets.insert(target.id) }
                        }
                    )).toggleStyle(.checkbox)
                }
            }
            HStack {
                Button(language.text("Select all", "全选")) { draftHiddenTargets.removeAll() }
                    .disabled(draftHiddenTargets.isEmpty)
                Spacer()
                Button(language.text("Cancel", "取消")) { showsSettings = false }
                Button(language.text("Save", "保存")) {
                    showsSettings = false
                    load(.configure, targets: Array(draftHiddenTargets))
                }
                .keyboardShortcut(.defaultAction)
                .disabled(draftHiddenTargets == hiddenTargets)
            }
        }
        .padding(16)
        .frame(width: 320)
    }

    private func syncFeedback(_ report: SkillManagerClient.SyncReport) -> some View {
        let summary = if report.skills == 0 && report.errors.isEmpty {
            language.text("All selected CLI tools are up to date.", "所选 CLI 的 Skill 已是最新。")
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
        let existing = installed?.first { $0.entry.slug == item.entry.slug }
        let unavailable = Set(existing?.external ?? []).subtracting(existing?.enabled ?? [])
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
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 148), alignment: .leading)], alignment: .leading) {
                ForEach(visibleTargets) { target in
                    Toggle(unavailable.contains(target.id)
                           ? target.name + language.text(" · Installed locally", " · 本机已安装") : target.name,
                           isOn: Binding(
                        get: { chosen.contains(target.id) || unavailable.contains(target.id) },
                        set: { selected in
                            if selected { chosen.insert(target.id) } else { chosen.remove(target.id) }
                        }
                    ))
                    .toggleStyle(.checkbox)
                    .disabled(unavailable.contains(target.id) || busy)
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
                      source: String? = nil, targets: [String] = []) {
        Task { await perform(action, entry: entry, source: source, targets: targets) }
    }

    @discardableResult
    private func perform(_ action: SkillManagerClient.Action, query: String = "", refresh: Bool = false,
                         entry: SkillManagerClient.Entry? = nil, source: String? = nil, targets selected: [String] = []) async -> Bool {
        guard !busy else { return false }
        activeAction = action
        message = nil
        syncReport = nil
        defer { activeAction = nil }
        do {
            let response = try await SkillManagerClient.request(action, query: query, refresh: refresh,
                                                                entry: entry, source: source, targets: selected)
            if let installed = response.installed { self.installed = installed }
            if let targets = response.targets { self.targets = targets }
            if let hidden = response.hiddenTargets { hiddenTargets = Set(hidden) }
            if let report = response.syncReport { syncReport = report }
            if let canUndo = response.canUndo { self.canUndo = canUndo }
            if let entries = response.entries { catalog = entries }
            if let proposal = response.preview {
                localSource = source
                let existing = installed?.first { $0.entry.slug == proposal.entry.slug }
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
            message = language.text(error.localizedDescription, "Skill 操作失败 · " + error.localizedDescription)
            return false
        }
    }
}
