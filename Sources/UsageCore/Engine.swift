import Foundation

public actor UsageEngine {
    private let paths: AppPaths
    private let store: DiskStore
    private let settingsStore: AppSettingsStore
    private let context: ScanContext
    private var overrideContexts: [Provider: (String, ScanContext)] = [:]
    private var usageAt: [Provider: Date] = [:]
    private var accountAt: [Provider: Date] = [:]
    private var remoteUsageAt: [String: [Provider: Date]] = [:]
    private var hostSettingsAt: [String: Date] = [:]
    private var profileContexts: [String: ScanContext] = [:]
    private var liveContexts: [String: ScanContext] = [:]
    private let remoteLiveOutput = RemoteLiveOutput()
    private var lastInstallationCheck: Date?
    private var history: (revision: DiskStore.FileRevision, records: [UsageRecord], canonicalKeys: Bool)?
    private var indexedHistory: (revision: DiskStore.FileRevision?, index: UsageRecordIndex)?
    private var loadedRevisions: [DiskStore.FileRevision?] = []
    private static let snapshotFiles = [
        "usage.json", "settings.json", "prices.json", "observations.json", "accounts.json",
        "Credentials/profile-api-keys.json", "Credentials/gemini.json",
    ]
    private var observedRevisions: [DiskStore.FileRevision?] = []
    private var activeHooks: Set<Provider> = []
    public private(set) var nextPoll = Date.distantPast
    private var priceAttemptAt: Date?
    private var pendingCodexResets: [UUID: PendingCodexReset] = [:]
    private var resettingCodexAccounts: Set<String> = []
    private struct Observations: Codable, Equatable {
        var sources: [String: SourceStatus] = [:]
        var accounts: [String: AccountStatus] = [:]
        var codexAccounts: [CodexAccountQuota]?
        var accountSelection: [String: String]?
        var inventory: [ConversationInventoryEntry]?
        var cursorAccountUsage: CursorAccountUsage?
        var cursorImportedUsage: CursorAccountUsage?
        var cursorAccountUsageMessage: String?
        var remoteStatus: [String: String] = [:]
        var hostSettings: [String: RemoteHostSettings]?
        var hostSettingsStatus: [String: String]?
        var scannedAt: Date?
    }

    private var priceRefresh: Task<Void, Error>?

    public init(
        paths: AppPaths = AppPaths(),
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) {
        self.paths = paths
        store = DiskStore(paths: paths)
        settingsStore = AppSettingsStore(paths: paths)
        context = ScanContext(home: paths.home, environment: environment)
    }

    public func loadSettings() throws -> AppSettings {
        try settingsStore.read()
    }

    private func sortedHistory() throws -> [UsageRecord] {
        let revision = store.revision("usage.json")
        if let history, history.revision == revision { return history.records }
        let entries = try store.read("usage.json", default: [String: UsageRecord]())
        let records = entries.values.sorted(by: UsageRecord.isNewer)
        history = revision.map { ($0, records, entries.allSatisfy { $0.key == $0.value.id }) }
        return records
    }

    /// The GUI keeps its published snapshot while the shared files and polling deadlines are unchanged.
    public func pollForChanges(onStart: (@MainActor @Sendable () -> Void)? = nil) async throws -> UsageSnapshot? {
        let revisions = Self.snapshotFiles.map(store.revision)
        let now = Date()
        let notified = activeHooks.contains { hookIsDue($0) }
        guard notified || revisions != observedRevisions || now >= nextPoll else { return nil }
        let snapshot = try await tick(onStart: onStart)
        observedRevisions = loadedRevisions
        // Check for newly installed executables even when all scheduled checks are off.
        let tomorrow = Calendar.current.date(byAdding: .day, value: 1, to: Calendar.current.startOfDay(for: now))
        nextPoll = min(now.addingTimeInterval(900), tomorrow ?? .distantFuture)
        for provider in Provider.allCases where snapshot.settings.sourcePreference(for: provider).mode != .removed {
            let intervals = snapshot.settings.polling(for: provider)
            if Provider.usageProviders.contains(provider), snapshot.settings.tracksCLIUsage(provider, on: .local),
               let interval = intervals.usageSeconds {
                nextPoll = min(nextPoll, (usageAt[provider] ?? now).addingTimeInterval(Double(interval)))
            }
            if SourceCatalog.quotaProviders.contains(provider), let interval = intervals.quotaSeconds {
                nextPoll = min(nextPoll, (accountAt[provider] ?? now).addingTimeInterval(Double(interval)))
            }
        }
        for host in snapshot.settings.remoteHosts.map(\.destination) {
            let observed = snapshot.remoteHostSettings[host]
            nextPoll = min(nextPoll, (hostSettingsAt[host] ?? now).addingTimeInterval(Self.metadataInterval(observed)))
            for provider in Provider.usageProviders where !snapshot.isSourceRemoved(provider, origin: host) {
                if snapshot.settings.tracksCLIUsage(provider, on: .remote(host)),
                   let interval = snapshot.polling(for: provider, on: .remote(host)).usageSeconds {
                    nextPoll = min(nextPoll, (remoteUsageAt[host]?[provider] ?? now).addingTimeInterval(Double(interval)))
                }
            }
        }
        return snapshot
    }

    public func load() throws -> UsageSnapshot {
        let revisions = Self.snapshotFiles.map(store.revision)
        var signature = Hasher()
        signature.combine(revisions)
        signature.combine(Calendar.current.startOfDay(for: Date()))
        var snapshot = UsageSnapshot()
        snapshot.presentationRevision = signature.finalize()
        snapshot.records = try sortedHistory()
        let day = UsageRecordIndex.currentDay()
        if let cached = indexedHistory, cached.revision == revisions[0], cached.index.day == day {
            snapshot.recordIndex = cached.index
        } else {
            let index = UsageRecordIndex(snapshot.records, day: day)
            indexedHistory = (revisions[0], index)
            snapshot.recordIndex = index
        }
        snapshot.pricing = try store.read("prices.json", default: PricingCatalog())
        snapshot.settings = try loadSettings()
        let observed = try store.read("observations.json", default: Observations())
        let savedRegistry = try? AccountProfiles.read(paths)
        let registry = savedRegistry ?? AccountProfiles.Registry()
        snapshot.accountProfiles = Dictionary(grouping: registry.profiles, by: \.provider)
        snapshot.activeAccountProfiles = registry.activeProfiles
        let profiles = snapshot.accountProfiles[.codex] ?? []
        let codexSelected = registry.active[Provider.codex.rawValue]
        let codexReadings = Dictionary((observed.codexAccounts ?? []).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        snapshot.codexAccounts = ([nil] + profiles.map(Optional.some)).map { profile in
            let status = AccountStatus(provider: .codex, executablePath: nil, windows: [], checkedAt: nil,
                                       message: "Account quota has not been checked.")
            let reading = codexReadings[profile?.id ?? "default"]
                ?? CodexAccountQuota(profileID: profile?.id, label: "System default", status: status, isSelected: false)
            return reading.displayed(settings: snapshot.settings, profile: profile, selected: codexSelected)
        }
        snapshot.accountIdentities = AccountProfiles.identities(
            registry: registry, paths: paths, environment: context.environment, codex: snapshot.codexAccounts,
            quotas: observed.accounts, quotaSelections: observed.accountSelection ?? [:]
        )
        snapshot.conversationInventory = observed.inventory ?? []
        var usageSignature = Hasher()
        usageSignature.combine(revisions[0]) // usage.json
        usageSignature.combine(revisions[2]) // prices.json
        usageSignature.combine(snapshot.conversationInventory)
        snapshot.usageRevision = usageSignature.finalize()
        let cursorProfile = snapshot.activeAccountProfiles[.cursor]
        let cursorUsesAPIKey = cursorProfile?.loginMethod == .apiKey
            || context.environment[AccountProfiles.authenticationEnvironment] == AccountLoginMethod.apiKey.rawValue
        snapshot.cursorAccountUsage = cursorUsesAPIKey ? nil : observed.cursorAccountUsage
        snapshot.cursorImportedUsage = observed.cursorImportedUsage
        snapshot.cursorAccountUsageMessage = cursorUsesAPIKey ? CursorAccountUsageProbe.apiKeyMessage : observed.cursorAccountUsageMessage
        snapshot.sources = snapshot.settings.orderedProviders.compactMap { observed.sources[$0.rawValue] }
        snapshot.accounts = snapshot.settings.orderedProviders.filter(SourceCatalog.quotaProviders.contains).map { provider in
            if provider == .codex, let selected = snapshot.codexAccounts.first(where: { $0.isSelected && $0.status.checkedAt != nil }) {
                return selected.status
            }
            if provider == .codex, let codexSelected, !profiles.contains(where: { $0.id == codexSelected }) {
                return AccountStatus(provider: .codex, executablePath: nil, windows: [], checkedAt: nil,
                                     message: "The selected account configuration is unavailable.")
            }
            let prior: AccountStatus? = if savedRegistry != nil,
                                          observed.accountSelection?[provider.rawValue] == registry.active[provider.rawValue] {
                observed.accounts[provider.rawValue]
            } else {
                nil
            }
            let executable = AccountProbe.findExecutable(provider, home: paths.home, environment: context.environment)
            return AccountStatus(
                provider: provider, executablePath: executable?.path, windows: prior?.windows ?? [],
                checkedAt: prior?.checkedAt,
                message: prior == nil ? "Account quota has not been checked." : prior?.message,
                planName: prior?.planName
            )
        }
        snapshot.remoteStatus = observed.remoteStatus.filter { key, _ in
            snapshot.settings.remoteHosts.contains { $0.destination == key }
        }
        let configured = Set(snapshot.settings.remoteHosts.map(\.destination))
        snapshot.remoteHostSettings = (observed.hostSettings ?? [:]).filter { configured.contains($0.key) }
        snapshot.remoteHostSettingsErrors = (observed.hostSettingsStatus ?? [:]).filter { configured.contains($0.key) }
        snapshot.scannedAt = observed.scannedAt
        loadedRevisions = revisions
        return snapshot
    }

    public func saveSettings(_ settings: AppSettings) throws {
        _ = try settingsStore.update { $0 = settings }
    }

    public func updateSettings(_ update: @Sendable (inout AppSettings) throws -> Void) throws -> AppSettings {
        try settingsStore.update(update)
    }

    private func sourceContext(_ provider: Provider, settings: AppSettings) -> ScanContext {
        guard let path = settings.sourcePreference(for: provider).path,
              let key = SourceCatalog.pathVariable[provider] else { return context }
        if let (last, cached) = overrideContexts[provider], last == path { return cached }
        var env = context.environment
        env[key] = path
        let scoped = ScanContext(home: context.home, environment: env)
        overrideContexts[provider] = (path, scoped)
        return scoped
    }

    private func hookIsDue(_ provider: Provider) -> Bool {
        guard SourceCatalog.hookProviders.contains(provider) else { return false }
        let file = paths.dataDirectory.appending(path: "HookNotifications/" + provider.rawValue + ".stamp")
        let date = try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        return date.map { $0 > (usageAt[provider] ?? .distantPast) } ?? false
    }

    public func sourceHook(_ provider: Provider, action: String) throws -> String {
        guard SourceCatalog.hookProviders.contains(provider), ["enable", "disable", "status", "notify"].contains(action) else {
            throw UsageError.invalidData("This tool does not support this notification action.")
        }
        if action == "notify" {
            let directory = paths.dataDirectory.appending(path: "HookNotifications")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try Data().write(to: directory.appending(path: provider.rawValue + ".stamp"), options: .atomic)
            return "{}"
        }
        let settings = try loadSettings()
        var request: [String: Any] = ["hook": action, "id": provider.rawValue, "home": paths.home.path,
            "environment": ExtendedCollector.environment(context),
            "launcher": [paths.terminalExecutable.path, "sources", "notify", provider.rawValue]]
        if let path = settings.sourcePreference(for: provider).path { request["path"] = path }
        let result = try ExtendedCollector.invoke(JSONSerialization.data(withJSONObject: request), paths: paths)
        guard result.status == 0, let info = try JSONSerialization.jsonObject(with: result.output) as? [String: Any],
              let status = info["status"] as? String else { throw UsageError.operation("Could not configure notifications.") }
        return (info["message"] as? String).map { status + " · " + $0 } ?? status
    }

    public func sshHosts() throws -> [String] {
        try RemoteUsage.sshHosts(home: paths.home, sshConfig: context.environment["TOKEN_USAGE_SSH_CONFIG"])
    }

    public func deployRemoteAgent(_ host: RemoteHost) async throws {
        try await RemoteUsage.deploy(host, sshConfig: context.environment["TOKEN_USAGE_SSH_CONFIG"])
    }

    public func liveOutputRecords(provider: Provider? = nil, origin: UsageOrigin = .all) async throws -> [UsageRecord] {
        try await liveOutputInspection(provider: provider, origin: origin, refreshRemote: true).records
    }

    public func liveOutputInspection(
        provider: Provider? = nil, origin: UsageOrigin = .all, refreshRemote: Bool = false
    ) async throws -> LiveOutputInspection {
        let settings = try loadSettings()
        let start = Date.now.addingTimeInterval(-180)
        let remotes = try store.read("observations.json", default: Observations()).hostSettings ?? [:]
        let configuredHosts = Set(settings.remoteHosts.map(\.destination))
        let candidates: [Provider] = [.codex, .claude, .antigravity, .grok, .cursor, .opencode, .zcode, .kimi]
        var scans: [UsageRecord] = []
        var turns: [CodexTurn] = []
        var used: [String: ScanContext] = [:]

        func collect(_ tool: Provider, key: String, home: URL, environment: [String: String]) {
            let old = liveContexts[key]
            let reading = old.flatMap { $0.home == home && $0.environment == environment ? $0 : nil }
                ?? ScanContext(home: home, environment: environment)
            reading.recentFrom = start
            used[key] = reading
            let scan = Self.scan(tool, using: reading)
            scans += scan.records
            turns += scan.turns
            if tool == .cursor {
                let cursorData = reading.directory("Library/Application Support/Cursor", environment: "CURSOR_USER_DATA_DIR")
                scans += CursorHooks.scan(reading, cursorData: cursorData, localIDEIDs: []).records
            }
            reading.finishPass()
        }
        if origin.includes(nil) {
            for tool in candidates where (provider == nil || provider == tool)
                && settings.tracksCLIUsage(tool, on: .local) && settings.sourcePreference(for: tool).mode != .removed {
                try Task.checkCancellation()
                let local = sourceContext(tool, settings: settings)
                collect(tool, key: tool.rawValue, home: local.home, environment: local.environment)
                guard AccountProfiles.supported.contains(tool) else { continue }
                for profile in (try? AccountProfiles.list(tool, paths: paths)) ?? [] {
                    guard let environment = try? AccountProfiles.environment(for: profile, paths: paths, base: context.environment)
                    else { continue }
                    let home = environment["HOME"].map { URL(filePath: $0) } ?? paths.home
                    collect(tool, key: profile.id, home: home, environment: environment)
                }
            }
        }
        if origin.includes(nil), provider == nil {
            liveContexts = used
        } else {
            liveContexts.merge(used) { _, updated in updated }
        }

        if refreshRemote {
            for host in settings.remoteHosts where origin.includes(host.destination) {
                let events = await remoteLiveOutput.latest(for: host, sshConfig: context.environment["TOKEN_USAGE_SSH_CONFIG"])
                scans += events.filter { row in
                    (provider == nil || provider == row.provider)
                        && settings.tracksCLIUsage(row.provider, on: .remote(host.destination))
                        && remotes[host.destination]?.sources[row.provider.rawValue]?.preference.mode != .removed
                        && !row.eventID.hasPrefix("cursor-dashboard:")
                }
            }
        }

        var rows: [String: UsageRecord] = [:]
        for row in try sortedHistory().prefix(while: { ($0.timestamp ?? .distantPast) >= start }) {
            guard origin.includes(row), provider == nil || provider == row.provider,
                  !row.eventID.hasPrefix("cursor-dashboard:"),
                  settings.tracksCLIUsage(row.provider, on: row.origin.map(UsageOrigin.remote) ?? .local) else { continue }
            if let host = row.origin {
                guard configuredHosts.contains(host), remotes[host]?.sources[row.provider.rawValue]?.preference.mode != .removed
                else { continue }
            } else if settings.sourcePreference(for: row.provider).mode == .removed { continue }
            rows[row.id] = row
        }
        for row in scans where row.timestamp.map({ $0 >= start }) == true && row.isValid {
            guard let saved = rows[row.id] else {
                rows[row.id] = row
                continue
            }
            let newest = (row.tokens.output ?? -1) >= (saved.tokens.output ?? -1) ? row : saved
            rows[row.id] = newest.withMetadata(title: row.title ?? saved.title,
                                               parentID: row.parentConversationID ?? saved.parentConversationID,
                                               parentTitle: row.parentTitle ?? saved.parentTitle)
        }
        var preferred: [SourceGroup: Int] = [:]
        for row in rows.values {
            if let (group, rank) = Self.sourcePriority(row) {
                preferred[group] = max(preferred[group, default: rank], rank)
            }
        }
        let records = rows.values.filter { row in
            guard let (group, rank) = Self.sourcePriority(row) else { return true }
            return preferred[group] == rank
        }
        return LiveOutputInspection(records: records, turns: turns)
    }

    public func releaseLiveOutputCache() async {
        liveContexts.removeAll()
        await remoteLiveOutput.reset()
    }

    public func tick(
        force: Bool = false, provider: Provider? = nil, fetch: CheckKind = .all,
        allowCursorKeychainPrompt: Bool = false, checkPricing: Bool = true,
        origin: UsageOrigin = .all,
        onStart: (@MainActor @Sendable () -> Void)? = nil
    ) async throws -> UsageSnapshot {
        let settings = try store.read("settings.json", default: AppSettings())
        let now = Date()
        let requested = provider.map { [$0] } ?? Provider.allCases
        let scansLocal = origin.includes(nil)
        let all = scansLocal ? requested.filter { settings.sourcePreference(for: $0).mode != .removed } : []
        activeHooks = SourceCatalog.hookProviders.filter {
            settings.sourcePreference(for: $0).mode != .removed && settings.tracksCLIUsage($0, on: .local)
                && settings.polling(for: $0).usageSeconds != nil
        }
        let usage = fetch == .quota ? [] : all.filter {
            Provider.usageProviders.contains($0) && settings.tracksCLIUsage($0, on: .local)
                && (force || (settings.polling(for: $0).usageSeconds != nil && hookIsDue($0)) || Self.due(usageAt[$0], interval: settings.polling(for: $0).usageSeconds, now: now))
        }
        let quotas = fetch == .usage ? [] : all.filter {
            SourceCatalog.quotaProviders.contains($0) && (force || Self.due(accountAt[$0], interval: settings.polling(for: $0).quotaSeconds, now: now))
        }
        for provider in usage { usageAt[provider] = now }
        for provider in quotas { accountAt[provider] = now }
        let observedHosts = try store.read("observations.json", default: Observations()).hostSettings ?? [:]
        let remotePlans: [RemotePlan] = settings.remoteHosts.filter { origin.includes($0.destination) }.compactMap { host in
            let key = host.destination
            let observed = observedHosts[key]
            let usage = fetch == .quota ? [] : requested.filter {
                let polling = observed?.polling[$0.rawValue] ?? PollingSettings()
                return Provider.usageProviders.contains($0) && settings.tracksCLIUsage($0, on: .remote(key))
                    && observed?.sources[$0.rawValue]?.preference.mode != .removed
                    && (force || Self.due(remoteUsageAt[key]?[$0], interval: polling.usageSeconds, now: now))
            }
            for provider in usage { remoteUsageAt[key, default: [:]][provider] = now }
            let metadataDue = fetch != .usage
                && (force || now.timeIntervalSince(hostSettingsAt[key] ?? .distantPast) >= Self.metadataInterval(observed))
            if metadataDue { hostSettingsAt[key] = now }
            return usage.isEmpty && !metadataDue ? nil : RemotePlan(
                host: host, providers: usage, readsMetadata: metadataDue,
                forceQuota: metadataDue && force ? provider?.rawValue ?? "all" : nil)
        }
        if !usage.isEmpty || !quotas.isEmpty || !remotePlans.isEmpty { await onStart?() }

        let home = paths.home
        let environment = context.environment
        let accountSelections = Dictionary(uniqueKeysWithValues: quotas.map { provider in
            (provider, Result { try AccountProfiles.selectedProfile(for: provider, paths: paths) })
        })
        let selectedProfiles = accountSelections.compactMapValues { try? $0.get() }
        let accountEnvironments: [Provider: [String: String]] = Dictionary(uniqueKeysWithValues: quotas.compactMap { provider in
            guard let selection = accountSelections[provider], case .success(let profile) = selection,
                  case .success(let activeID) = Result(catching: { try AccountProfiles.activeID(provider, paths: paths) }),
                  activeID == profile?.id else { return nil }
            if let profile {
                guard let plan = try? PlanCredentials.environment(for: provider, paths: paths, base: environment),
                      let scoped = try? AccountProfiles.environment(for: profile, paths: paths, base: plan) else { return nil }
                return (provider, scoped)
            }
            let plan = (try? PlanCredentials.environment(for: provider, paths: paths, base: environment)) ?? environment
            return (provider, plan)
        })
        async let accountResults = Self.checkAccounts(
            quotas.filter { ![.codex, .qoder, .qoderCN].contains($0) }, home: home, environments: accountEnvironments, allowCursorKeychainPrompt: allowCursorKeychainPrompt
        )
        async let codexAccountResults = quotas.contains(.codex) ? checkCodexAccounts(checkedAt: now) : []
        async let remoteResults = Self.readRemote(
            remotePlans, sshConfig: environment["TOKEN_USAGE_SSH_CONFIG"]
        )

        var incoming: [UsageRecord] = []
        var sources: [Provider: SourceStatus] = [:]
        var inventory: [ConversationInventoryEntry]?
        let builtIn: Set<Provider> = [.codex, .claude, .antigravity, .grok, .cursor, .opencode, .zcode, .kimi]
        let extendedUsage = usage.filter { !builtIn.contains($0) }
        var installOnly: [Provider] = []
        if scansLocal, provider == nil, fetch != .quota, lastInstallationCheck.map({ now.timeIntervalSince($0) >= 900 }) ?? true {
            installOnly = all.filter { !builtIn.contains($0) && !extendedUsage.contains($0) && Provider.usageProviders.contains($0) }
            lastInstallationCheck = now
        }
        let extended = ExtendedCollector.read(extendedUsage, quotas: quotas.filter { [.qoder, .qoderCN].contains($0) },
                                             discovering: installOnly, settings: settings, context: context, paths: paths)
        incoming += extended.events
        sources.merge(extended.status) { _, newer in newer }
        for provider in usage where builtIn.contains(provider) {
            let scanContext = sourceContext(provider, settings: settings)
            var scan = Self.scan(provider, using: scanContext)
            if provider == .cursor {
                let desktop = CursorIDEAdapter.scan(scanContext)
                let hasCLIUsage = !scan.records.isEmpty
                scan.merge(desktop.usage)
                if !hasCLIUsage, !desktop.usage.records.isEmpty { scan.note = desktop.usage.note }
                inventory = desktop.inventory
            }
            scan.merge(scanProfiles(for: provider))
            let valid = scan.records.filter(\.isValid)
            sources[provider] = SourceStatus(
                provider: provider, files: scan.files, failures: scan.failures,
                events: Set(valid.map(\.id)).count, note: scan.note
            )
            incoming += valid
        }
        if usage.count == Provider.usageProviders.count { context.finishPass() }

        let fetched = await accountResults + extended.accounts
        let codex = await codexAccountResults
        var cursorReading: CursorAccountUsageResult?
        if quotas.contains(.cursor),
           selectedProfiles[.cursor]?.loginMethod != .apiKey,
           environment[AccountProfiles.authenticationEnvironment] != AccountLoginMethod.apiKey.rawValue,
           let cursorEnvironment = accountEnvironments[.cursor] {
            let found = inventory ?? ((try? store.read("observations.json", default: Observations()))?.inventory ?? [])
            cursorReading = await CursorAccountUsageProbe.scan(
                home: home, environment: cursorEnvironment,
                localIDEIDs: Set(found.filter { $0.provider == .cursor && $0.source == "ide" && $0.origin == nil }.map(\.conversationID))
            )
            if let cursorReading { incoming += cursorReading.records }
        }
        let hostUpdates = await remoteResults
        let remote = hostUpdates.flatMap(\.scans)
        var remoteErrors: [String: [String]] = [:]
        for result in remote {
            incoming += result.records
            if let error = result.error {
                remoteErrors[result.host, default: []].append(result.provider.name + ": " + error)
            }
        }
        if !incoming.isEmpty { _ = try merge(incoming) }
        if !usage.isEmpty || !fetched.isEmpty || !codex.isEmpty || !installOnly.isEmpty || !hostUpdates.isEmpty {
            _ = try store.mutate("observations.json", default: Observations()) { observations in
                if !codex.isEmpty {
                    let activeIDs = Set(((try? AccountProfiles.list(.codex, paths: paths)) ?? []).map(\.id) + ["default"])
                    var known = Dictionary((observations.codexAccounts ?? []).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
                    for account in codex where activeIDs.contains(account.id) {
                        let last = known[account.id]?.status.checkedAt ?? .distantPast
                        if (account.status.checkedAt ?? .distantPast) >= last { known[account.id] = account }
                    }
                    observations.codexAccounts = known.values.filter { activeIDs.contains($0.id) }.sorted { $0.id < $1.id }
                }
                for (provider, source) in sources {
                    if installOnly.contains(provider), var last = observations.sources[provider.rawValue] {
                        if let installed = source.detected { last.detected = installed }
                        observations.sources[provider.rawValue] = last
                    } else { observations.sources[provider.rawValue] = source }
                }
                let refreshed = Set(remote.compactMap { $0.inventory == nil ? nil : $0.host })
                if inventory != nil || !refreshed.isEmpty {
                    observations.inventory = (observations.inventory ?? []).filter { entry in
                        guard entry.provider == .cursor, entry.source == "ide" else { return true }
                        return entry.origin.map { !refreshed.contains($0) } ?? (inventory == nil)
                    } + (inventory ?? []) + remote.flatMap { $0.inventory ?? [] }
                }
                if let cursorReading {
                    if let report = cursorReading.report { observations.cursorAccountUsage = report }
                    observations.cursorAccountUsageMessage = cursorReading.message
                }
                for status in fetched {
                    let key = status.provider.rawValue
                    let selected = selectedProfiles[status.provider]?.id
                    guard let selection = accountSelections[status.provider], case .success = selection,
                          case .success(let activeID) = Result(catching: { try AccountProfiles.activeID(status.provider, paths: paths) }),
                          activeID == selected else { continue }
                    let prior = observations.accountSelection?[key] == selected ? observations.accounts[key] : nil
                    if (status.checkedAt ?? .distantPast) >= (prior?.checkedAt ?? .distantPast) {
                        var accountSelection = observations.accountSelection ?? [:]
                        accountSelection[key] = selected
                        observations.accountSelection = accountSelection
                        let canKeepLastReading = status.message == "Allow Cursor sign-in access to load account quota."
                            || status.message == "The provider did not return account quota. Check your sign-in or API key."
                        if let prior, !prior.windows.isEmpty, status.windows.isEmpty, canKeepLastReading {
                            observations.accounts[status.provider.rawValue] = AccountStatus(
                                provider: status.provider, executablePath: status.executablePath,
                                windows: prior.windows, checkedAt: prior.checkedAt,
                                message: status.message, planName: status.planName ?? prior.planName
                            )
                        } else {
                            observations.accounts[status.provider.rawValue] = status
                        }
                    }
                }
                for host in Set(remote.map(\.host)) {
                    observations.remoteStatus[host] = remoteErrors[host]?.sorted().joined(separator: "\n") ?? "Connected"
                }
                Self.saveRemoteMetadata(hostUpdates, in: &observations)
                if !usage.isEmpty || !remote.isEmpty {
                    observations.scannedAt = max(observations.scannedAt ?? .distantPast, now)
                }
            }
        }

        let existing = try store.read("prices.json", default: PricingCatalog())
        let refreshAfter = max(priceAttemptAt ?? .distantPast, existing.lastAttemptAt ?? .distantPast)
        if scansLocal && checkPricing && settings.refreshPricesAutomatically && provider == nil && fetch == .all
            && now.timeIntervalSince(refreshAfter) >= 86_400 {
            if usage.isEmpty && quotas.isEmpty { await onStart?() }
            return try await refreshPricing()
        }
        return try load()
    }

    public enum CheckKind: Sendable { case all, usage, quota }

    public func setRemotePolling(
        destination: String, provider: Provider?, changes: [(PollingKind, Int?)]
    ) async throws -> UsageSnapshot {
        let settings = try loadSettings()
        guard let host = settings.remoteHosts.first(where: { $0.destination == destination }) else {
            throw UsageError.invalidData("Choose a configured SSH host.")
        }
        guard !changes.isEmpty, changes.allSatisfy({ $0.1.map(PollingSettings.allowedSeconds.contains) ?? true }) else {
            throw UsageError.invalidData("Invalid polling interval.")
        }
        let reading = try await RemoteUsage.setPolling(host, provider: provider, changes: changes,
                                                        sshConfig: context.environment["TOKEN_USAGE_SSH_CONFIG"])
        _ = try store.mutate("observations.json", default: Observations()) {
            Self.saveRemoteMetadata([RemoteHostUpdate(host: destination, scans: [], metadata: .reading(reading))], in: &$0)
        }
        nextPoll = .distantPast
        return try load()
    }

    /// Refresh the selected SSH host settings independently of any local account or usage collector.
    public func refreshHostSettings(origin: UsageOrigin = .all) async throws -> UsageSnapshot {
        let settings = try loadSettings()
        let hosts = settings.remoteHosts.filter { origin.includes($0.destination) }
        guard !hosts.isEmpty else { return try load() }
        let now = Date()
        for host in hosts { hostSettingsAt[host.destination] = now }
        let plans = hosts.map { RemotePlan(host: $0, providers: [], readsMetadata: true) }
        let updated = await Self.readRemote(plans, sshConfig: context.environment["TOKEN_USAGE_SSH_CONFIG"])
        _ = try store.mutate("observations.json", default: Observations()) {
            Self.saveRemoteMetadata(updated, in: &$0)
        }
        return try load()
    }

    public func prepareCodexReset(profileID: String?) async throws -> CodexResetReview {
        let profile = try codexProfile(profileID)
        let environment = try codexEnvironment(profile)
        let executable = AccountProbe.findExecutable(.codex, home: paths.home, environment: context.environment)
        let reading = await AccountProbe.checkCodexAccount(executable: executable, profileID: profileID,
                                                           environment: environment, checkedAt: Date())
        guard reading.canRedeem else {
            throw UsageError.operation("Codex did not report a verified account with an available reset credit.")
        }
        let selected = try AccountProfiles.activeID(.codex, paths: paths)
        let account = reading.displayed(settings: try loadSettings(), profile: profile, selected: selected)
        let now = Date()
        let review = CodexResetReview(id: UUID(), account: account, expiresAt: now.addingTimeInterval(180))
        pendingCodexResets = pendingCodexResets.filter { $0.value.expiresAt > now && $0.value.review.account.profileID != profileID }
        pendingCodexResets[review.id] = PendingCodexReset(review: review)
        return review
    }

    public func confirmCodexReset(reviewID: UUID) throws {
        guard var pending = pendingCodexResets[reviewID], pending.expiresAt > Date(), !pending.confirmed else {
            throw UsageError.operation("Start a new review before resetting Codex quota.")
        }
        pending.confirmed = true
        pendingCodexResets[reviewID] = pending
    }

    public func cancelCodexReset(reviewID: UUID) {
        pendingCodexResets.removeValue(forKey: reviewID)
    }

    public func redeemCodexReset(reviewID: UUID) async throws -> CodexResetOutcome {
        guard let pending = pendingCodexResets[reviewID], pending.expiresAt > Date(), pending.confirmed,
              let fingerprint = pending.review.account.accountFingerprint else {
            throw UsageError.operation("Confirm the two-step Codex reset review before redeeming a credit.")
        }
        guard resettingCodexAccounts.insert(fingerprint).inserted else {
            throw UsageError.operation("A reset is already running for this Codex account.")
        }
        pendingCodexResets.removeValue(forKey: reviewID)
        defer { resettingCodexAccounts.remove(fingerprint) }
        let profile = try codexProfile(pending.review.account.profileID)
        let environment = try codexEnvironment(profile)
        guard let executable = AccountProbe.findExecutable(.codex, home: paths.home, environment: context.environment) else {
            throw UsageError.operation("CLI executable not found.")
        }
        let outcome = try await AccountProbe.redeemCodexReset(executable: executable, environment: environment,
                                                              fingerprint: fingerprint, key: reviewID)
        _ = try? await tick(force: true, provider: .codex, fetch: .quota, checkPricing: false)
        return outcome
    }

    private func codexProfile(_ id: String?) throws -> AccountProfile? {
        guard let id else { return nil }
        guard let profile = try AccountProfiles.list(.codex, paths: paths).first(where: { $0.id == id }),
              profile.loginMethod == .native else {
            throw UsageError.invalidData("Select a signed-in Codex account profile.")
        }
        return profile
    }

    private func codexEnvironment(_ profile: AccountProfile?) throws -> [String: String] {
        guard let profile else { return context.environment }
        return try AccountProfiles.environment(for: profile, paths: paths, base: context.environment)
    }

    private func checkCodexAccounts(checkedAt: Date) async -> [CodexAccountQuota] {
        guard let profiles = try? AccountProfiles.list(.codex, paths: paths) else { return [] }
        let executable = AccountProbe.findExecutable(.codex, home: paths.home, environment: context.environment)
        if let selected = try? AccountProfiles.activeID(.codex, paths: paths) {
            guard let profile = profiles.first(where: { $0.id == selected }) else { return [] }
            if (try? codexEnvironment(profile)) == nil {
                let status = AccountStatus(provider: .codex, executablePath: executable?.path, windows: [], checkedAt: checkedAt,
                                           message: "The selected account configuration is unavailable.")
                return [CodexAccountQuota(profileID: selected, label: profile.name, status: status, isSelected: true)]
            }
        }
        let jobs = ([nil] + profiles.map(Optional.some)).compactMap { profile -> (String?, [String: String])? in
            guard let environment = try? codexEnvironment(profile) else { return nil }
            return (profile?.id, environment)
        }
        var readings: [CodexAccountQuota] = []
        for start in stride(from: 0, to: jobs.count, by: 4) {
            let batch = jobs[start..<min(start + 4, jobs.count)]
            readings += await withTaskGroup(of: CodexAccountQuota.self) { group in
                for (profileID, environment) in batch {
                    group.addTask {
                        await AccountProbe.checkCodexAccount(executable: executable, profileID: profileID,
                                                             environment: environment, checkedAt: checkedAt)
                    }
                }
                var result: [CodexAccountQuota] = []
                for await reading in group { result.append(reading) }
                return result
            }
        }
        return readings
    }

    private static func scan(_ provider: Provider, using context: ScanContext) -> SourceScan {
        switch provider {
        case .codex: CodexAdapter.scan(context)
        case .claude: ClaudeAdapter.scan(context)
        case .antigravity: AntigravityAdapter.scan(context)
        case .grok: GrokAdapter.scan(context)
        case .cursor: CursorAdapter.scan(context)
        case .opencode: OpenCodeAdapter.scan(context)
        case .zcode: ZcodeAdapter.scan(context)
        case .kimi: KimiAdapter.scan(context)
        default: SourceScan()
        }
    }

    private func scanProfiles(for provider: Provider) -> SourceScan {
        var result = SourceScan()
        guard AccountProfiles.supported.contains(provider),
              let profiles = try? AccountProfiles.list(provider, paths: paths) else { return result }
        for profile in profiles {
            guard let environment = try? AccountProfiles.environment(
                for: profile, paths: paths, base: context.environment
            ) else { continue }
            let sourceHome = environment["HOME"].map { URL(filePath: $0) } ?? paths.home
            let profileContext = profileContexts[profile.id] ?? ScanContext(home: sourceHome, environment: environment)
            profileContexts[profile.id] = profileContext
            var extra = Self.scan(provider, using: profileContext)
            extra.note = nil
            result.merge(extra)
            profileContext.finishPass()
        }
        return result
    }

    private static func due(_ previous: Date?, interval: Int?, now: Date) -> Bool {
        guard let interval else { return false }
        return previous.map { now.timeIntervalSince($0) >= Double(interval) } ?? true
    }

    private static func checkAccounts(
        _ providers: [Provider], home: URL, environments: [Provider: [String: String]], allowCursorKeychainPrompt: Bool
    ) async -> [AccountStatus] {
        await withTaskGroup(of: AccountStatus.self, returning: [AccountStatus].self) { group in
            var results: [AccountStatus] = []
            for provider in providers {
                guard let environment = environments[provider] else {
                    results.append(AccountStatus(provider: provider, executablePath: nil, windows: [], checkedAt: Date(),
                                                 message: "The selected account configuration is unavailable."))
                    continue
                }
                group.addTask {
                    await AccountProbe.scan(
                        provider: provider, home: home, environment: environment,
                        allowCursorKeychainPrompt: provider == .cursor && allowCursorKeychainPrompt
                    )
                }
            }
            for await status in group { results.append(status) }
            return results
        }
    }

    private struct RemotePlan: Sendable {
        let host: RemoteHost
        let providers: [Provider]
        let readsMetadata: Bool
        var forceQuota: String?
    }

    private static func metadataInterval(_ settings: RemoteHostSettings?) -> TimeInterval {
        let remote = settings?.polling.compactMap { key, value -> Int? in
            guard let provider = Provider(rawValue: key), SourceCatalog.quotaProviders.contains(provider),
                  settings?.sources[key]?.preference.mode != .removed, let interval = value.quotaSeconds,
                  PollingSettings.allowedSeconds.contains(interval) else { return nil }
            return interval
        }.min()
        return Double(min(remote ?? PollingSettings.defaultIntervalSeconds, PollingSettings.defaultIntervalSeconds))
    }

    private static func saveRemoteMetadata(_ results: [RemoteHostUpdate], in observations: inout Observations) {
        for result in results {
            guard let metadata = result.metadata else { continue }
            switch metadata {
            case .reading(let settings):
                var cache = observations.hostSettings ?? [:]
                if (cache[result.host]?.checkedAt ?? .distantPast) <= (settings.checkedAt ?? .distantPast) {
                    cache[result.host] = settings
                    observations.hostSettings = cache
                }
                observations.hostSettingsStatus?.removeValue(forKey: result.host)
            case .unavailable(let message):
                var errors = observations.hostSettingsStatus ?? [:]
                errors[result.host] = message
                observations.hostSettingsStatus = errors
            }
        }
    }

    private static func readRemote(_ plans: [RemotePlan], sshConfig: String?) async -> [RemoteHostUpdate] {
        return await withTaskGroup(of: RemoteHostUpdate.self, returning: [RemoteHostUpdate].self) { group in
            for plan in plans {
                group.addTask {
                    await RemoteUsage.fetch(plan.host, providers: plan.providers, readMetadata: plan.readsMetadata,
                                            sshConfig: sshConfig, forceQuota: plan.forceQuota)
                }
            }
            var results: [RemoteHostUpdate] = []
            for await result in group { results.append(result) }
            return results
        }
    }

    private func merge(_ incoming: [UsageRecord]) throws -> Int {
        guard !incoming.isEmpty else { return 0 }
        if let encoded = try? Interchange.encode(incoming),
           let response = RustCollector.run(["__merge-usage", "native"], stdin: encoded, dataDirectory: paths.dataDirectory),
           let count = try? JSONDecoder().decode(Int.self, from: response) {
            return count
        }
        var updated = Set<String>()
        try store.withExclusiveLock {
            let revision = store.revision("usage.json")
            var existing: [String: UsageRecord]
            let canonicalKeys: Bool
            if let history, history.revision == revision, history.canonicalKeys {
                existing = Dictionary(uniqueKeysWithValues: history.records.lazy.map { ($0.id, $0) })
                canonicalKeys = true
            } else {
                existing = try store.read("usage.json", default: [:])
                canonicalKeys = existing.allSatisfy { $0.key == $0.value.id }
            }

            var removed = false
            var priorities: [SourceGroup: Int] = [:]
            for record in incoming {
                if let (group, rank) = Self.sourcePriority(record) {
                    priorities[group] = max(priorities[group] ?? 0, rank)
                }
            }
            if !priorities.isEmpty {
                for record in existing.values {
                    if let (group, rank) = Self.sourcePriority(record), let current = priorities[group], rank > current {
                        priorities[group] = rank
                    }
                }
                let obsolete = existing.compactMap { key, record -> String? in
                    guard let (group, rank) = Self.sourcePriority(record), rank < priorities[group, default: 0] else { return nil }
                    return key
                }
                for key in obsolete { existing.removeValue(forKey: key) }
                removed = !obsolete.isEmpty
            }
            for record in incoming {
                if let (group, rank) = Self.sourcePriority(record), rank < priorities[group, default: 0] { continue }
                let key = record.id
                let old = existing[key]
                guard old != record else { continue }
                let enriched = record.withMetadata(title: record.title ?? old?.title,
                                                   parentID: record.parentConversationID ?? old?.parentConversationID,
                                                   parentTitle: record.parentTitle ?? old?.parentTitle,
                                                   agentID: record.agentID ?? old?.agentID,
                                                   automaticReview: record.isAutomaticReview ?? old?.isAutomaticReview)
                if old != enriched {
                    existing[key] = enriched
                    updated.insert(key)
                }
            }
            if !updated.isEmpty || removed {
                try store.writeLocked(existing, to: "usage.json")
            }
            // Keep the same sorted array the GUI will publish. Account for another process
            // having replaced the file since the last scan, even if our scan adds no rows.
            if let revision = store.revision("usage.json"), history?.revision != revision {
                history = (revision, existing.values.sorted(by: UsageRecord.isNewer), canonicalKeys)
            }
        }
        return updated.count
    }

    private struct SourceGroup: Hashable {
        let conversation: ConversationKey
        let utcDay: Double?
    }

    private static func sourcePriority(_ record: UsageRecord) -> (SourceGroup, Int)? {
        switch record.provider {
        case .cursor where record.source == "ide":
            let group = SourceGroup(conversation: record.conversation,
                                    utcDay: record.timestamp.map { floor($0.timeIntervalSince1970 / 86_400) })
            if record.eventID.hasPrefix("cursor-dashboard:") { return (group, 1) }
            if record.eventID.hasPrefix("cursor-hook:") { return (group, 2) }
            return (group, 3)
        case .grok:
            let group = SourceGroup(conversation: record.conversation, utcDay: nil)
            if record.eventID.hasPrefix("native-turn:") { return (group, 3) }
            if record.eventID.hasPrefix("native-update:") { return (group, 2) }
            if record.eventID.hasPrefix("headless:") { return (group, 1) }
            return nil
        default: return nil
        }
    }

    @discardableResult
    public func importFile(_ url: URL, provider: Provider? = nil) throws -> Int {
        if url.pathExtension.lowercased() == "csv", provider == nil || provider == .cursor {
            let report = try CursorBillingCSV.read(url)
            _ = try store.mutate("observations.json", default: Observations()) { $0.cursorImportedUsage = report }
            return report.buckets.reduce(0) { $0 + $1.events }
        }
        let records: [UsageRecord]
        do {
            let canonical = try Interchange.decode(Data(contentsOf: url))
            records = canonical.filter { provider == nil || $0.provider == provider }
        } catch {
            switch provider {
            case .cursor: records = try CursorAdapter.parseCapture(url)
            case .grok: records = try GrokAdapter.parseCapture(url)
            case .codex: records = try CodexAdapter.parse(url)
            case .claude: records = try ClaudeAdapter.parse(url)
            default: throw error
            }
        }
        let valid = records.filter(\.isValid)
        guard !valid.isEmpty else { throw UsageError.invalidData("No attributable usage records were found.") }
        return try merge(valid)
    }

    public func refreshPricing() async throws -> UsageSnapshot {
        if let active = priceRefresh {
            try await active.value
            return try load()
        }
        let store = self.store
        let task = Task {
            let results = await PricingFeed.fetchAll()
            _ = try store.mutate("prices.json", default: PricingCatalog()) {
                $0.apply(results, attempt: Date())
            }
        }
        priceAttemptAt = Date()
        priceRefresh = task
        defer { priceRefresh = nil }
        try await task.value
        return try load()
    }

    public func checkForUpdate() async throws -> AppUpdate? {
        let settings = try store.read("settings.json", default: AppSettings())
        if let feed = settings.updateManifestURL,
           let custom = try await UpdateFeed.check(feed) {
            return custom
        }
        return try await GitHubUpdates.check()
    }
}

public enum Interchange {
    public static func encode(_ records: [UsageRecord]) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .custom { date, writer in
            var container = writer.singleValueContainer()
            try container.encode(date.ISO8601Format(Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
        }
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(records)
    }

    static func timestamp(from reader: Decoder) throws -> Date {
        let container = try reader.singleValueContainer()
        let raw: Any = if let string = try? container.decode(String.self) { string }
            else if let seconds = try? container.decode(Double.self) { seconds }
            else { throw UsageError.invalidData("Unrecognized timestamp.") }
        guard let date = JSONFields.date(raw) else { throw UsageError.invalidData("Unrecognized timestamp.") }
        return date
    }

    public static func decode(_ data: Data) throws -> [UsageRecord] {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom(timestamp)
        let records: [UsageRecord]
        if let array = try? decoder.decode([UsageRecord].self, from: data) {
            records = array
        } else if let one = try? decoder.decode(UsageRecord.self, from: data) {
            records = [one]
        } else {
            records = try data.split(separator: 10).filter { $0.contains { ![9, 13, 32].contains($0) } }
                .map { try decoder.decode(UsageRecord.self, from: Data($0)) }
        }
        guard records.allSatisfy(\.isValid) else {
            throw UsageError.invalidData("The import contains an invalid usage record.")
        }
        return records
    }
}
