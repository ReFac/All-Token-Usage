import AppKit
import SwiftUI
import UsageCore

private extension PlanKind {
    func displayTitle(_ language: AppLanguage) -> String {
        self == .kimi ? language.text("Kimi Membership", "Kimi 会员") : name
    }
}

struct AccountSettingsView: View {
    let model: UsageAppModel
    @State private var search = ""

    private var l: AppLanguage { model.language }
    private var plans: [PlanKind] {
        let order = model.settings.orderedProviders
        return PlanKind.allCases.sorted { first, second in
            (order.firstIndex(of: first.provider) ?? .max) < (order.firstIndex(of: second.provider) ?? .max)
        }
    }

    var body: some View {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let origin = model.settingsHost

        return VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 5) {
                    Text(l.text("CLI accounts", "CLI 账户")).font(.headline)
                    if origin != .local {
                        Text(l.text("Manage remote sign-ins on the host where the CLI runs.",
                                    "请在 CLI 所在的远程主机上管理登录。"))
                            .font(.callout).foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 5)
                SettingsHostPicker(model: model)
            }
            HStack(spacing: 7) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
                TextField(l.text("Search accounts and providers", "搜索账户和服务商"), text: $search)
                    .textFieldStyle(.plain)
                if !search.isEmpty {
                    Button(l.text("Clear account search", "清除账户搜索"), systemImage: "xmark.circle.fill") { search = "" }
                        .labelStyle(.iconOnly).buttonStyle(.borderless)
                }
            }
            .padding(9)
            .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 8))

            AccountTrackingSwitches(model: model, origin: origin, query: query)

            if origin == .local {
                localAccounts(query)
            } else {
                SettingsHostAvailability(model: model, origin: origin)
                hostedAccounts(origin, query: query)
            }
        }
    }

    @ViewBuilder
    private func localAccounts(_ query: String) -> some View {
        let namedMatches = matchingAccounts(query)
        let catalogMatches = Set(model.settings.orderedProviders.filter { provider in
            query.isEmpty || (query.contains { $0.isLetter || $0.isNumber } && SourceCatalog.matches(provider, query: query))
        })
        let native = model.settings.orderedProviders.filter {
            AccountProfiles.supported.contains($0) && (catalogMatches.contains($0) || namedMatches[$0] != nil)
        }
        let wholePlans = Set(plans.filter {
            catalogMatches.contains($0.provider) || $0.name.localizedStandardContains(query)
                || $0.displayTitle(l).localizedStandardContains(query)
        })
        let matchingPlans = plans.filter { wholePlans.contains($0) || namedMatches[$0.provider] != nil }
        if native.isEmpty && matchingPlans.isEmpty {
            emptyAccounts(query)
        }
        ForEach(native) { provider in
            NativeAccountCard(model: model, provider: provider,
                              matchingAccountIDs: catalogMatches.contains(provider) ? nil : namedMatches[provider])
        }
        if !matchingPlans.isEmpty {
            Text(l.text("Subscription credentials", "订阅凭证")).font(.headline).padding(.top, 7)
            ForEach(matchingPlans) { plan in
                PlanAccountCard(model: model, plan: plan,
                                matchingAccountIDs: wholePlans.contains(plan) ? nil : namedMatches[plan.provider])
            }
        }
    }

    @ViewBuilder
    private func hostedAccounts(_ origin: UsageOrigin, query: String) -> some View {
        let accounts = model.snapshot.hostAccounts(for: origin, settings: model.settings).filter { row in
            query.isEmpty || (query.contains { $0.isLetter || $0.isNumber } && SourceCatalog.matches(row.provider, query: query))
                || row.label?.localizedStandardContains(query) == true
                || row.status.planName?.localizedStandardContains(query) == true
                || row.host.title(l).localizedStandardContains(query)
        }
        let groups = Dictionary(grouping: accounts, by: \.provider)
        if groups.isEmpty {
            emptyAccounts(query)
        }
        ForEach(model.settings.orderedProviders.filter { groups[$0] != nil }) { provider in
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 9) {
                    ProviderMark(provider: provider)
                    Text(provider.name).font(.headline)
                    Spacer(minLength: 5)
                }
                ForEach(groups[provider] ?? []) { row in
                    Divider()
                    HostedSettingsAccountRow(model: model, account: row)
                }
            }
            .dashboardPanel()
        }
    }

    private func emptyAccounts(_ query: String) -> some View {
        ContentUnavailableView(
            query.isEmpty ? l.text("No account details yet", "暂无账户详情") : l.text("No matching accounts", "没有匹配的账户"),
            systemImage: query.isEmpty ? "person.crop.circle" : "magnifyingglass"
        )
        .frame(maxWidth: .infinity)
    }

    private func matchingAccounts(_ query: String) -> [Provider: Set<String>] {
        guard !query.isEmpty else { return [:] }
        return model.snapshot.accountIdentities.reduce(into: [:]) { matches, group in
            guard group.value.count > 1 else { return }
            let ids = group.value.filter {
                $0.name(settings: model.settings, language: l).localizedStandardContains(query)
            }.map(\.id)
            if !ids.isEmpty { matches[group.key] = Set(ids) }
        }
    }
}

private struct AccountTrackingSwitches: View {
    let model: UsageAppModel
    let origin: UsageOrigin
    let query: String

    private struct Item: Hashable {
        let provider: Provider
        let host: UsageOrigin
    }

    var body: some View {
        let l = model.language
        let snapshot = model.snapshot
        let hosts = model.settingsHosts.filter { $0 != .all && (origin == .all || origin == $0) }
        let rows = hosts.flatMap { host in
            let observed = Set(snapshot.hostSources(for: host).map(\.provider))
                .union(snapshot.hostAccounts(for: host, settings: model.settings).map(\.provider))
            return model.settings.orderedProviders.compactMap { provider -> Item? in
                let enabled = model.settings.tracksCLIUsage(provider, on: host)
                    && model.settings.showsCLIQuota(provider, on: host)
                guard observed.contains(provider) || !enabled else { return nil }
                guard query.isEmpty || SourceCatalog.matches(provider, query: query)
                    || host.title(l).localizedStandardContains(query) else { return nil }
                return Item(provider: provider, host: host)
            }
        }
        if !rows.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                Text(l.text("Usage and quota switches", "用量与配额开关")).font(.headline)
                Text(l.text("Turn off token tracking on a host or hide its account quota. Use the quota switch to hide a duplicate reading.",
                            "可关闭指定主机的 Token 统计，或隐藏它的账户配额。配额重复时，可单独隐藏其中一条。"))
                    .font(.caption).foregroundStyle(.secondary)
                ForEach(rows, id: \.self) { row in
                    Divider()
                    HStack(spacing: 10) {
                        ProviderMark(provider: row.provider)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(row.provider.name).font(.body.weight(.medium))
                            if origin == .all { Text(row.host.title(l)).font(.caption).foregroundStyle(.secondary) }
                        }
                        Spacer(minLength: 6)
                        if Provider.usageProviders.contains(row.provider) {
                            Toggle(l.text("Track tokens", "统计 Token"), isOn: Binding(
                                get: { model.settings.tracksCLIUsage(row.provider, on: row.host) },
                                set: { value in model.modifySettings { $0.setCLISwitch(row.provider, on: row.host, usage: value) } }
                            ))
                        }
                        if SourceCatalog.quotaProviders.contains(row.provider) {
                            Toggle(l.text("Show quota", "显示配额"), isOn: Binding(
                                get: { model.settings.showsCLIQuota(row.provider, on: row.host) },
                                set: { value in model.modifySettings { $0.setCLISwitch(row.provider, on: row.host, quota: value) } }
                            ))
                        }
                    }
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .accessibilityElement(children: .contain)
                }
            }
            .dashboardPanel()
        }
    }
}

private struct NativeAccountCard: View {
    let model: UsageAppModel
    let provider: Provider
    let matchingAccountIDs: Set<String>?
    @State private var profiles: [AccountProfile] = []
    @State private var activeID: String?
    @State private var adding = false
    @State private var pendingRemoval: AccountProfile?
    @State private var showRemoval = false
    @State private var pendingSwitch: SwitchTarget?
    @State private var showSwitch = false
    @State private var message: String?

    private struct SwitchTarget {
        let id: String?
        let name: String
    }

    private var l: AppLanguage { model.language }
    private var claudeSwitchPreference: ClaudeSwitchPreference { model.settings.claudeSwitchPreference ?? .ask }
    private var account: AccountStatus? { model.snapshot.accounts.first { $0.provider == provider } }

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack(spacing: 9) {
                ProviderMark(provider: provider)
                Text(provider.name).font(.headline)
                Spacer()
                Button(l.text("Refresh quota", "刷新配额"), systemImage: "arrow.clockwise", action: refresh)
                    .disabled(model.isRefreshing)
                Button(l.text("Add account", "添加账户"), systemImage: "plus") { adding = true }
            }
            Text(l.text("Launch through token-usage to use the selected profile. Quota checks use the selected sign-in or the configured subscription credentials.",
                        "通过 token-usage 启动即可使用所选账户。配额检测使用所选登录或已配置的订阅凭证。"))
                .font(.caption).foregroundStyle(.secondary)

            if matchingAccountIDs?.contains("default") != false { systemRow }
            ForEach(Array(profiles.enumerated()), id: \.element.id) { index, profile in
                if matchingAccountIDs?.contains(profile.id) != false {
                    profileRow(profile, position: index + 1)
                }
            }

            HStack {
                Button(l.text("Copy launch command", "复制启动命令"), systemImage: "doc.on.doc") {
                    copy("~/.local/bin/token-usage account run \(provider.rawValue) --")
                }
                if provider == .cursor, activeID == nil {
                    Link(l.text("Grok Build usage dashboard", "Grok Build 用量面板"), destination: URL(string: "https://grok.com/dashboard")!)
                    Button(l.text("Use Grok Build sign-in…", "使用 Grok Build 登录…"), action: model.requestCursorQuotaAccess)
                        .disabled(model.isRefreshing)
                }
                if provider == .claude {
                    Button(l.text("Open Claude in Terminal", "在终端打开 Claude"), systemImage: "terminal", action: openClaude)
                }
                Spacer()
                if let date = account?.checkedAt {
                    HStack(spacing: 4) {
                        Text(l.text("Quota checked", "配额检查于"))
                        Text(date, format: .dateTime.month(.abbreviated).day().hour().minute())
                    }
                    .font(.caption).foregroundStyle(.secondary)
                }
            }

            if let message { Text(message).font(.caption).foregroundStyle(.secondary) }
            if let note = account?.message, account?.windows.isEmpty == true {
                Text(l.accountNote(note)).font(.caption).foregroundStyle(.secondary)
            }
            if provider == .claude {
                Divider()
                claudeSwitching
            }
            Divider()
            QuotaPollingControl(model: model, provider: provider)
        }
        .dashboardPanel()
        .onAppear(perform: loadProfiles)
        .onChange(of: account?.checkedAt) { loadProfiles() }
        .onChange(of: model.snapshot.accountProfiles[provider]) { loadProfiles() }
        .sheet(isPresented: $adding) {
            AddProfileSheet(provider: provider, language: l) { name, method in
                try AccountProfiles.add(provider, name: name, method: method)
            } created: { profile in
                loadProfiles()
                openLogin(profile)
            }
        }
        .confirmationDialog(l.text("Remove this account profile?", "移除此账户配置？"), isPresented: $showRemoval, presenting: pendingRemoval) { profile in
            Button(l.text("Remove profile", "移除账户"), role: .destructive) {
                remove(profile)
            }
            Button(l.text("Cancel", "取消"), role: .cancel) {}
        }
        .alert(l.text("Switch Claude Code account?", "切换 Claude Code 账户？"), isPresented: $showSwitch, presenting: pendingSwitch) { target in
            Button(l.text("Use for new sessions", "用于新会话")) { select(target.id) }
            Button(l.text("Use and open Terminal", "使用并打开终端")) {
                if select(target.id) { openClaude() }
            }
            Button(l.text("Cancel", "取消"), role: .cancel) {}
        } message: { target in
            Text(l.text("New Claude Code sessions launched through token-usage will use \(target.name). Running sessions keep their current sign-in.",
                        "通过 token-usage 启动的 Claude Code 新会话将使用 \(target.name)。正在运行的会话继续使用原有登录。"))
        }
    }

    private var claudeSwitching: some View {
        VStack(alignment: .leading, spacing: 6) {
            Picker(l.text("When selecting a Claude Code account", "选择 Claude Code 账户时"), selection: Binding(
                get: { claudeSwitchPreference },
                set: { preference in model.modifySettings { $0.claudeSwitchPreference = preference } }
            )) {
                Text(l.text("Ask", "询问")).tag(ClaudeSwitchPreference.ask)
                Text(l.text("Apply to new sessions", "应用于新会话")).tag(ClaudeSwitchPreference.nextLaunch)
            }
            Text(l.text("Running Claude Code sessions keep their current sign-in.", "正在运行的 Claude Code 会话继续使用原有登录。"))
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private var systemRow: some View {
        let signedIn = hasIdentity(nil)
        let name = signedIn ? accountTitle(nil) : provider.name
        let rename = signedIn && showsAccountNames
        return HStack(spacing: 8) {
            Image(systemName: "desktopcomputer").font(.caption).foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 4) {
                accountLabel(name, profileID: nil, canRename: rename)
                Text(provider == .cursor
                    ? l.text("System sign-in uses agent login. Dashboard and CLI API key access are configured separately.",
                             "系统登录使用 agent login。用量面板访问与 CLI API 密钥分别配置。")
                    : l.text("System sign-in for this Mac.", "此 Mac 的系统登录。"))
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if activeID == nil { selectedLabel }
            else { Button(l.text("Use", "使用")) { requestSelection(nil, name: name) } }
        }
        .accountRow(active: activeID == nil)
        .accountRenameMenu(model: model, provider: provider, profileID: nil, name: name, enabled: rename)
    }

    private func profileRow(_ profile: AccountProfile, position: Int) -> some View {
        let signedIn = hasIdentity(profile.id)
        let pending = profiles.count == 1 ? l.text("Sign-in pending", "等待登录")
            : l.text("Profile \(position) · Sign-in pending", "账户配置 \(position) · 等待登录")
        let name = signedIn ? accountTitle(profile.id) : pending
        let rename = signedIn && showsAccountNames
        return HStack(spacing: 8) {
            Image(systemName: "person.crop.circle").font(.caption).foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 4) {
                accountLabel(name, profileID: profile.id, canRename: rename)
                Text(profile.loginMethod.title(l, provider: provider)).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if activeID == profile.id { selectedLabel }
            else { Button(l.text("Use", "使用")) { requestSelection(profile.id, name: name) } }
            Menu {
                if rename {
                    Button(l.text("Rename account", "重命名账户"), systemImage: "pencil") {
                        model.renameAccount(provider: provider, profileID: profile.id, name: name)
                    }
                }
                Button(l.text("Sign in in Terminal", "在终端中登录")) { openLogin(profile) }
                Button(l.text("Copy sign-in command", "复制登录命令")) { copyLogin(profile) }
                Divider()
                Button(l.text("Remove profile", "移除账户"), role: .destructive) {
                    pendingRemoval = profile
                    showRemoval = true
                }
            } label: {
                Label(l.text("Profile actions", "账户操作"), systemImage: "ellipsis.circle").labelStyle(.iconOnly)
            }
            .fixedSize().menuStyle(.borderlessButton)
        }
        .accountRow(active: activeID == profile.id)
        .accountRenameMenu(model: model, provider: provider, profileID: profile.id, name: name, enabled: rename)
    }

    private var showsAccountNames: Bool { model.snapshot.showsAccountNames(for: provider) }

    private func hasIdentity(_ profileID: String?) -> Bool {
        model.snapshot.accountIdentities[provider]?.contains { $0.profileID == profileID } == true
    }

    private func accountTitle(_ profileID: String?) -> String {
        model.snapshot.accountTitle(for: provider, profileID: profileID, settings: model.settings, language: l)
    }

    @ViewBuilder
    private func accountLabel(_ name: String, profileID: String?, canRename: Bool) -> some View {
        if canRename {
            AccountRenameButton(model: model, provider: provider, profileID: profileID, name: name)
                .font(.body.weight(.medium))
        } else {
            Text(name).fontWeight(.medium).lineLimit(1)
        }
    }

    private var selectedLabel: some View {
        Label(l.text("Selected", "已选中"), systemImage: "checkmark.circle.fill")
            .font(.caption.weight(.medium)).foregroundStyle(Color.accentColor)
    }

    private func loadProfiles() {
        do {
            let loaded = try AccountProfiles.list(provider)
            let selected = try AccountProfiles.activeID(provider)
            profiles = loaded
            activeID = selected
        } catch {
            message = l.text("Could not load account profiles.", "无法读取账户配置。")
        }
    }

    private func refresh() {
        message = nil
        loadProfiles()
        model.refreshQuota(provider)
    }

    private func requestSelection(_ id: String?, name: String) {
        if provider == .claude && claudeSwitchPreference == .ask {
            pendingSwitch = SwitchTarget(id: id, name: name)
            showSwitch = true
        } else {
            select(id)
        }
    }

    @discardableResult
    private func select(_ id: String?) -> Bool {
        do {
            try AccountProfiles.select(id, provider: provider)
            refresh()
            return true
        } catch {
            message = l.text("Could not select the account.", "无法选择该账户。")
            return false
        }
    }

    private func openClaude() {
        do {
            let script = try AccountProfiles.makeLaunchScript(.claude)
            guard NSWorkspace.shared.open(script) else {
                message = l.text("Could not open Terminal. You can copy the launch command.", "无法打开终端。可复制启动命令手动运行。")
                return
            }
            message = l.text("Opened Terminal for a new Claude Code session.", "已打开终端以启动新的 Claude Code 会话。")
        } catch {
            message = l.text("Could not prepare the Claude Code launch command.", "无法生成 Claude Code 启动命令。")
        }
    }

    private func remove(_ profile: AccountProfile) {
        do {
            try AccountProfiles.remove(profile.id, provider: provider)
            refresh()
        } catch {
            message = l.text("Could not remove the account profile.", "无法移除账户配置。")
        }
    }

    private func openLogin(_ profile: AccountProfile) {
        do {
            let script = try AccountProfiles.makeLoginScript(profile)
            guard NSWorkspace.shared.open(script) else {
                message = l.text("Could not open Terminal. You can copy the sign-in command.", "无法打开终端。可复制登录命令手动运行。")
                return
            }
            message = l.text("Complete sign-in in Terminal, then refresh this account.", "请在终端完成登录，然后刷新此账户。")
        } catch {
            message = l.text("Could not prepare the sign-in command.", "无法生成登录命令。")
        }
    }

    private func copyLogin(_ profile: AccountProfile) {
        do { copy(try AccountProfiles.loginCommand(profile)) }
        catch { message = l.text("Could not copy the sign-in command.", "无法复制登录命令。") }
    }

    private func copy(_ command: String) {
        message = copyCommand(command, language: l)
    }
}

private struct AddProfileSheet: View {
    @Environment(\.dismiss) private var dismiss
    let provider: Provider
    let language: AppLanguage
    let create: (String, AccountLoginMethod) throws -> AccountProfile
    let created: (AccountProfile) -> Void
    @State private var name = ""
    @State private var method: AccountLoginMethod = .native
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            Label(language.text("Add \(provider.name) account", "添加 \(provider.name) 账户"), systemImage: "person.crop.circle.badge.plus")
                .font(.headline)
            TextField(language.text("Profile name", "账户名称"), text: $name)
            let offered = AccountProfiles.methods(for: provider)
            if offered.count > 1 {
                Picker(language.text("Sign-in method", "登录方式"), selection: $method) {
                    ForEach(offered) { option in
                        Text(option.title(language, provider: provider)).tag(option)
                    }
                }
            } else if let only = offered.first {
                Text(only.title(language, provider: provider)).font(.callout)
            }
            Text(language.text("Continue in Terminal to complete the provider's sign-in.", "请在终端中继续完成服务商登录。"))
                .font(.caption).foregroundStyle(.secondary)
            if let error { Text(error).font(.caption).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button(language.text("Cancel", "取消")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(language.text("Add and sign in", "添加并登录"), action: submit)
                    .keyboardShortcut(.defaultAction)
                    .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(22)
        .frame(width: 430)
        .onAppear { method = AccountProfiles.methods(for: provider).first ?? .native }
    }

    private func submit() {
        do {
            let profile = try create(name, AccountProfiles.methods(for: provider).count == 1
                                     ? AccountProfiles.methods(for: provider).first ?? method : method)
            dismiss()
            created(profile)
        } catch {
            self.error = language.text("Could not create the account profile.", "无法创建账户配置。")
        }
    }
}

private struct PlanAccountCard: View {
    let model: UsageAppModel
    let plan: PlanKind
    let matchingAccountIDs: Set<String>?
    @State private var status: PlanStatus?
    @State private var authentication: PlanAuthentication = .automatic
    @State private var region = "global"
    @State private var workspace = ""
    @State private var group = ""
    @State private var selectedModel = ""
    @State private var apiKey = ""
    @State private var cookie = ""
    @State private var message: String?
    @State private var removal: Secret?
    @State private var showRemoval = false

    private enum Secret { case apiKey, cookie }
    private var l: AppLanguage { model.language }
    private var provider: Provider { plan.provider }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 9) {
                ProviderMark(provider: provider)
                Text(plan.displayTitle(l)).font(.headline)
                Spacer()
                Link(plan == .kimi ? l.text("Kimi Membership", "Kimi 会员") : l.text("Account portal", "账户页面"), destination: portal)
                Button(l.text("Refresh quota", "刷新配额"), systemImage: "arrow.clockwise") { model.refreshQuota(provider) }
                    .disabled(model.isRefreshing)
            }
            AccountNamesView(model: model, provider: provider, matchingAccountIDs: matchingAccountIDs)

            Picker(l.text("Quota authentication", "配额认证方式"), selection: $authentication) {
                Text(l.text("Automatic", "自动")).tag(PlanAuthentication.automatic)
                Text(l.text("Account", "账户登录")).tag(PlanAuthentication.account)
                Text(plan == .kimi ? l.text("Kimi Code API key", "Kimi Code API 密钥") : l.text("API key", "API 密钥"))
                    .tag(PlanAuthentication.apiKey)
            }
            if plan == .kimi { kimiShortcuts }
            if plan == .glm { glmShortcuts }
            if plan == .kimi || plan == .glm || plan == .minimax {
                Picker(l.text("Region", "地区"), selection: $region) {
                    if plan == .kimi { Text(l.text("Automatic", "自动")).tag("auto") }
                    Text(plan == .glm ? "Z.ai" : l.text("Global", "国际站")).tag("global")
                    Text(plan == .glm ? l.text("BigModel China", "智谱中国站") : l.text("Mainland China", "中国大陆")).tag("cn")
                }
            }
            if plan == .opencode {
                TextField(l.text("Workspace ID (optional)", "工作区 ID（可选）"), text: $workspace)
            }
            if plan == .minimax {
                HStack {
                    TextField(l.text("Group ID (optional)", "组 ID（可选）"), text: $group)
                    TextField(l.text("Model ID (optional)", "模型 ID（可选）"), text: $selectedModel)
                }
            }

            if authentication != .account || status?.hasAPIKey == true {
                HStack {
                    if authentication != .account {
                        SecureField(status?.hasAPIKey == true ? l.text("Replace saved API key", "替换已存 API 密钥") : l.text("API key", "API 密钥"), text: $apiKey)
                    } else {
                        Text(l.text("Saved API key · Inactive", "已存 API 密钥 · 未启用")).font(.caption).foregroundStyle(.secondary)
                    }
                    if status?.hasAPIKey == true {
                        Button(l.text("Clear key", "清除密钥")) { prepareRemoval(.apiKey) }
                    }
                }
            }
            if (plan == .minimax || plan == .opencode) && (authentication != .apiKey || status?.hasCookie == true) {
                HStack {
                    if authentication != .apiKey {
                        SecureField(status?.hasCookie == true ? l.text("Replace saved console cookie", "替换已存控制台 Cookie") : l.text("Console cookie (optional)", "控制台 Cookie（可选）"), text: $cookie)
                    } else {
                        Text(l.text("Saved console cookie · Inactive", "已存控制台 Cookie · 未启用")).font(.caption).foregroundStyle(.secondary)
                    }
                    if status?.hasCookie == true {
                        Button(l.text("Clear cookie", "清除 Cookie")) { prepareRemoval(.cookie) }
                    }
                }
            }
            if plan == .minimax && authentication != .apiKey { miniMaxCookieHelp }

            HStack {
                Button(l.text("Save", "保存")) { save() }
                    .disabled(!hasChanges)
                if let message { Text(message).font(.caption).foregroundStyle(.secondary) }
                Spacer()
                if status?.hasAPIKey == true || status?.hasCookie == true {
                    Label(l.text("Credentials saved locally", "凭证已保存在本机"), systemImage: "lock.fill")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            if let account = model.snapshot.accounts.first(where: { $0.provider == provider }), let result = account.message {
                Text(l.accountNote(result)).font(.caption).foregroundStyle(.secondary)
            }

            Divider()
            QuotaPollingControl(model: model, provider: provider)
        }
        .dashboardPanel()
        .onAppear(perform: load)
        .confirmationDialog(l.text("Clear the saved credential?", "清除已存凭证？"), isPresented: $showRemoval, presenting: removal) { secret in
            Button(l.text("Clear credential", "清除凭证"), role: .destructive) {
                save(clearing: secret)
            }
            Button(l.text("Cancel", "取消"), role: .cancel) {}
        }
    }

    private var kimiShortcuts: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 12) {
                Link(l.text("Membership credit details", "会员额度详情"),
                     destination: URL(string: "https://www.kimi.ai/membership/subscription?tab=quota")!)
                Link(l.text("Kimi Code Console", "Kimi Code 控制台"),
                     destination: URL(string: "https://www.kimi.ai/code/console")!)
                if authentication != .apiKey {
                    Button(l.text("Copy kimi login", "复制 kimi login"), systemImage: "doc.on.doc") {
                        message = copyCommand("kimi login", language: l)
                    }
                }
            }
            Text(l.text("Kimi Code reports the rolling five-hour limit, the weekly limit on legacy plans, and shared monthly membership credits when available. Kimi Open Platform keys use separate pay-as-you-go billing.",
                        "Kimi Code 提供滚动 5 小时上限、旧套餐的每周上限，以及可读取时的每月会员共享额度。Kimi 开放平台密钥采用独立的按量计费。"))
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private var glmShortcuts: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 12) {
                Link(l.text("Z.AI API keys", "Z.AI API 密钥"), destination: URL(string: "https://z.ai/manage-apikey/apikey-list")!)
                Link(l.text("BigModel API keys", "智谱 API 密钥"), destination: URL(string: "https://open.bigmodel.cn/usercenter/apikeys")!)
                Menu {
                    Button("zcode login") { copyZCodeCommand("zcode login") }
                    Button("zcode login --no-browser") { copyZCodeCommand("zcode login --no-browser") }
                    Button("/login") { copyZCodeCommand("/login") }
                } label: {
                    Label(l.text("Copy ZCode setup command", "复制 ZCode 设置命令"), systemImage: "doc.on.doc")
                }
                .fixedSize()
            }
            Text(l.text("Use a Coding Plan key for quota checks. In ZCode, /login opens the provider and API key setup options.",
                        "配额检测使用 Coding Plan 密钥。在 ZCode 中输入 /login 可选择服务商和 API 密钥设置。"))
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private var miniMaxCookieHelp: some View {
        DisclosureGroup(l.text("Using a MiniMax console cookie", "使用 MiniMax 控制台 Cookie")) {
            Text(l.text("Sign in to the MiniMax portal for your region. Copy the Cookie header from a request to that portal that includes _token, then paste it above. The minimax_group_id_v2 cookie can supply the group ID.",
                        "登录对应地区的 MiniMax 控制台。复制发送到该控制台且包含 _token 的请求 Cookie 标头，并粘贴到上方输入框。minimax_group_id_v2 可提供组 ID。"))
                .font(.caption).foregroundStyle(.secondary)
                .padding(.top, 5)
        }
    }

    private func copyZCodeCommand(_ command: String) {
        message = copyCommand(command, language: l)
    }

    private var portal: URL {
        let site: String
        switch plan {
        case .opencode: site = "https://opencode.ai/console"
        case .glm: site = region == "cn" ? "https://bigmodel.cn/" : "https://z.ai/manage-apikey/coding-plan/personal/my-plan"
        case .kimi: site = "https://www.kimi.ai/membership/pricing"
        case .minimax: site = region == "cn" ? "https://platform.minimaxi.com/subscribe/coding-plan" : "https://platform.minimax.io/subscribe/coding-plan"
        }
        return URL(string: site)!
    }

    private var configuration: PlanOptions {
        var settings = PlanOptions()
        if authentication != .automatic { settings.authentication = authentication }
        if plan == .kimi, region != "auto" { settings.region = region }
        if plan == .glm || plan == .minimax { settings.region = region }
        if plan == .opencode { settings.workspace = cleaned(workspace) }
        if plan == .minimax {
            settings.group = cleaned(group)
            settings.model = cleaned(selectedModel)
        }
        return settings
    }

    private var hasChanges: Bool {
        let stored = status?.options
        let changedRegion = (plan == .glm || plan == .minimax) && region != (stored?.region ?? "global")
        let changedKimiRegion = plan == .kimi && configuration.region != stored?.region
        return (authentication != .account && cleaned(apiKey) != nil) || (authentication != .apiKey && cleaned(cookie) != nil)
            || authentication != (stored?.authentication ?? .automatic) || changedRegion || changedKimiRegion
            || configuration.workspace != stored?.workspace || configuration.group != stored?.group || configuration.model != stored?.model
    }

    private func cleaned(_ value: String) -> String? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private func load() {
        do {
            let saved = try PlanCredentials.status(plan)
            status = saved
            region = saved.options.region ?? (plan == .kimi ? "auto" : "global")
            authentication = saved.options.authentication ?? .automatic
            workspace = saved.options.workspace ?? ""
            group = saved.options.group ?? ""
            selectedModel = saved.options.model ?? ""
        } catch {
            message = l.text("Could not read subscription settings.", "无法读取订阅设置。")
        }
    }

    private func save(clearing: Secret? = nil) {
        do {
            try PlanCredentials.save(plan, options: clearing == nil ? configuration : status?.options ?? configuration,
                                     apiKey: clearing == nil && authentication != .account ? cleaned(apiKey) : nil,
                                     cookie: clearing == nil && authentication != .apiKey ? cleaned(cookie) : nil,
                                     clearKey: clearing == .apiKey, clearCookie: clearing == .cookie)
            apiKey = ""
            cookie = ""
            message = l.text("Settings saved.", "已保存设置。")
            load()
            model.refreshQuota(provider)
        } catch {
            message = l.text("Could not save the subscription settings.", "无法保存订阅设置。")
        }
    }

    private func prepareRemoval(_ secret: Secret) {
        removal = secret
        showRemoval = true
    }
}

private struct QuotaPollingControl: View {
    let model: UsageAppModel
    let provider: Provider
    @State private var interval = ""

    private var l: AppLanguage { model.language }
    private var stored: Int? { model.settings.polling(for: provider).quotaSeconds }
    private var parsed: Int? { PollingInterval.parse(minutes: interval) }

    var body: some View {
        HStack(spacing: 8) {
            Toggle(l.text("Quota polling", "配额检测"), isOn: Binding(
                get: { stored != nil }, set: { enabled in
                    update(enabled ? parsed ?? PollingSettings.defaultIntervalSeconds : nil)
                }
            ))
            Spacer()
            TextField(l.text("Minutes", "分钟"), text: $interval).frame(width: 58)
                .multilineTextAlignment(.trailing).monospacedDigit()
                .disabled(stored == nil)
                .onSubmit(saveInterval)
                .help(PollingInterval.inputHint(l))
            Text(l.text("min", "分钟")).font(.caption).foregroundStyle(.secondary)
            Button(l.text("Apply", "应用"), action: saveInterval)
                .disabled(stored == nil || parsed == nil || parsed == stored)
        }
        .onAppear(perform: load)
        .onChange(of: stored) { load() }
    }

    private func load() { interval = PollingInterval.format(minutesFrom: stored ?? PollingSettings.defaultIntervalSeconds) }

    private func saveInterval() {
        if let parsed, stored != nil { update(parsed) }
    }

    private func update(_ seconds: Int?) {
        model.modifySettings { settings in
            settings.setPollingInterval(seconds, kind: .quota, for: provider)
        }
    }
}

private extension AccountLoginMethod {
    func title(_ l: AppLanguage, provider: Provider) -> String {
        switch self {
        case .native: provider == .antigravity ? l.text("Sign in with Google", "使用 Google 登录") : l.text("Provider sign-in", "服务商登录")
        case .apiKey: provider == .kimi ? l.text("Kimi Open Platform API key", "Kimi 开放平台 API 密钥") : l.text("API key", "API 密钥")
        case .geminiKey: l.text("Gemini API key", "Gemini API 密钥")
        case .gcloud: l.text("Google Cloud credentials", "Google Cloud 凭证")
        }
    }
}

@MainActor
private func copyCommand(_ command: String, language: AppLanguage) -> String {
    let pasteboard = NSPasteboard.general
    pasteboard.clearContents()
    return pasteboard.setString(command, forType: .string)
        ? language.text("Command copied.", "已复制命令。") : language.text("Could not copy the command.", "无法复制命令。")
}

private extension View {
    func accountRow(active: Bool) -> some View {
        let shape = RoundedRectangle(cornerRadius: 8)
        return padding(10)
            .background(active ? Color.accentColor.opacity(0.07) : Color.primary.opacity(0.025), in: shape)
            .overlay { shape.strokeBorder(active ? Color.accentColor.opacity(0.28) : Color.primary.opacity(0.075), lineWidth: 1) }
    }
}
