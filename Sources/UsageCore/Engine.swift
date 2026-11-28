import Foundation

public actor UsageEngine {
    private let paths: AppPaths
    private let store: DiskStore
    private let context: ScanContext
    private var usageAt: [Provider: Date] = [:]
    private var accountAt: [Provider: Date] = [:]
    private var profileContexts: [String: ScanContext] = [:]
    private var history: (revision: DiskStore.FileRevision, records: [UsageRecord])?
    private var observedRevisions: [DiskStore.FileRevision?] = []
    private var nextPoll = Date.distantPast
    private var priceAttemptAt: Date?
    private struct Observations: Codable, Equatable {
        var sources: [String: SourceStatus] = [:]
        var accounts: [String: AccountStatus] = [:]
        var accountSelection: [String: String]?
        var inventory: [ConversationInventoryEntry]?
        var cursorAccountUsage: CursorAccountUsage?
        var cursorImportedUsage: CursorAccountUsage?
        var cursorAccountUsageMessage: String?
        var remoteStatus: [String: String] = [:]
        var scannedAt: Date?
    }

    private var priceRefresh: Task<Void, Error>?

    public init(
        paths: AppPaths = AppPaths(),
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) {
        self.paths = paths
        store = DiskStore(paths: paths)
        context = ScanContext(home: paths.home, environment: environment)
    }

    public func loadSettings() throws -> AppSettings {
        try store.read("settings.json", default: AppSettings())
    }

    private func sortedHistory() throws -> [UsageRecord] {
        let revision = store.revision("usage.json")
        if let history, history.revision == revision { return history.records }
        let records = try store.read("usage.json", default: [String: UsageRecord]()).values.sorted(by: UsageRecord.isNewer)
        history = revision.map { ($0, records) }
        return records
    }

    /// The GUI keeps its published snapshot while the shared files and polling deadlines are unchanged.
    public func pollForChanges() async throws -> UsageSnapshot? {
        let revisions = ["usage.json", "settings.json", "prices.json", "observations.json", "accounts.json"]
            .map(store.revision)
        let now = Date()
        guard revisions != observedRevisions || now >= nextPoll else { return nil }
        let snapshot = try await tick()
        observedRevisions = revisions
        // Check for newly installed executables even when all scheduled checks are off.
        nextPoll = now.addingTimeInterval(60)
        for provider in Provider.allCases {
            let intervals = snapshot.settings.polling(for: provider)
            if Provider.usageProviders.contains(provider), let interval = intervals.usageSeconds {
                nextPoll = min(nextPoll, (usageAt[provider] ?? now).addingTimeInterval(Double(interval)))
            }
            if let interval = intervals.quotaSeconds {
                nextPoll = min(nextPoll, (accountAt[provider] ?? now).addingTimeInterval(Double(interval)))
            }
        }
        return snapshot
    }

    public func load() throws -> UsageSnapshot {
        var snapshot = UsageSnapshot()
        snapshot.records = try sortedHistory()
        snapshot.pricing = try store.read("prices.json", default: PricingCatalog())
        snapshot.settings = try loadSettings()
        let observed = try store.read("observations.json", default: Observations())
        snapshot.conversationInventory = observed.inventory ?? []
        let cursorProfile = try? AccountProfiles.selectedProfile(for: .cursor, paths: paths)
        let cursorUsesAPIKey = cursorProfile?.loginMethod == .apiKey
            || context.environment[AccountProfiles.authenticationEnvironment] == AccountLoginMethod.apiKey.rawValue
        snapshot.cursorAccountUsage = cursorUsesAPIKey ? nil : observed.cursorAccountUsage
        snapshot.cursorImportedUsage = observed.cursorImportedUsage
        snapshot.cursorAccountUsageMessage = cursorUsesAPIKey ? CursorAccountUsageProbe.apiKeyMessage : observed.cursorAccountUsageMessage
        snapshot.sources = snapshot.settings.orderedProviders.compactMap { observed.sources[$0.rawValue] }
        snapshot.accounts = snapshot.settings.orderedProviders.map { provider in
            let selected = try? AccountProfiles.activeID(provider, paths: paths)
            let prior = observed.accountSelection?[provider.rawValue] == selected
                ? observed.accounts[provider.rawValue] : nil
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
        snapshot.scannedAt = observed.scannedAt
        return snapshot
    }

    public func saveSettings(_ settings: AppSettings) throws {
        try settings.validate()
        _ = try store.mutate("settings.json", default: AppSettings()) { $0 = settings }
    }

    public func updateSettings(_ update: @Sendable (inout AppSettings) throws -> Void) throws -> AppSettings {
        try store.mutate("settings.json", default: AppSettings()) { settings in
            try update(&settings)
            try settings.validate()
        }
    }

    public func sshHosts() throws -> [String] {
        try RemoteUsage.sshHosts(home: paths.home, sshConfig: context.environment["TOKEN_USAGE_SSH_CONFIG"])
    }

    public func deployRemoteAgent(_ host: RemoteHost) async throws {
        try await RemoteUsage.deploy(host, sshConfig: context.environment["TOKEN_USAGE_SSH_CONFIG"])
    }

    public func tick(
        force: Bool = false, provider: Provider? = nil, fetch: CheckKind = .all,
        allowCursorKeychainPrompt: Bool = false, checkPricing: Bool = true
    ) async throws -> UsageSnapshot {
        let settings = try store.read("settings.json", default: AppSettings())
        let now = Date()
        let all = provider.map { [$0] } ?? Provider.allCases
        let usage = fetch == .quota ? [] : all.filter {
            Provider.usageProviders.contains($0)
                && (force || Self.due(usageAt[$0], interval: settings.polling(for: $0).usageSeconds, now: now))
        }
        let quotas = fetch == .usage ? [] : all.filter {
            force || Self.due(accountAt[$0], interval: settings.polling(for: $0).quotaSeconds, now: now)
        }
        for provider in usage { usageAt[provider] = now }
        for provider in quotas { accountAt[provider] = now }

        let hosts = settings.remoteHosts
        let home = paths.home
        let environment = context.environment
        let selectedProfiles = Dictionary(uniqueKeysWithValues: quotas.compactMap { provider in
            (try? AccountProfiles.selectedProfile(for: provider, paths: paths)).map { (provider, $0) }
        })
        let accountEnvironments = Dictionary(uniqueKeysWithValues: quotas.map { provider in
            let plan = (try? PlanCredentials.environment(for: provider, paths: paths, base: environment)) ?? environment
            let scoped = selectedProfiles[provider].flatMap {
                try? AccountProfiles.environment(for: $0, paths: paths, base: plan)
            } ?? plan
            return (provider, scoped)
        })
        async let accountResults = Self.checkAccounts(
            quotas, home: home, environments: accountEnvironments, allowCursorKeychainPrompt: allowCursorKeychainPrompt
        )
        async let remoteResults = Self.readRemote(
            hosts, providers: usage, sshConfig: environment["TOKEN_USAGE_SSH_CONFIG"]
        )

        var incoming: [UsageRecord] = []
        var sources: [Provider: SourceStatus] = [:]
        var inventory: [ConversationInventoryEntry]?
        for provider in usage {
            var scan = Self.scan(provider, using: context)
            if provider == .cursor {
                let desktop = CursorIDEAdapter.scan(context)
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

        let fetched = await accountResults
        var cursorReading: CursorAccountUsageResult?
        if quotas.contains(.cursor),
           selectedProfiles[.cursor]?.loginMethod != .apiKey,
           environment[AccountProfiles.authenticationEnvironment] != AccountLoginMethod.apiKey.rawValue {
            let found = inventory ?? ((try? store.read("observations.json", default: Observations()))?.inventory ?? [])
            cursorReading = await CursorAccountUsageProbe.scan(
                home: home, environment: accountEnvironments[.cursor] ?? environment,
                localIDEIDs: Set(found.filter { $0.provider == .cursor && $0.source == "ide" && $0.origin == nil }.map(\.conversationID))
            )
            if let cursorReading { incoming += cursorReading.records }
        }
        let remote = await remoteResults
        var remoteErrors: [String: [String]] = [:]
        for result in remote {
            incoming += result.records
            if let error = result.error {
                remoteErrors[result.host, default: []].append(result.provider.name + ": " + error)
            }
        }
        if !incoming.isEmpty { _ = try merge(incoming) }
        if !usage.isEmpty || !fetched.isEmpty {
            _ = try store.mutate("observations.json", default: Observations()) { observations in
                for (provider, source) in sources {
                    observations.sources[provider.rawValue] = source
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
                    guard (try? AccountProfiles.activeID(status.provider, paths: paths)) == selected else { continue }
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
                if !usage.isEmpty {
                    observations.scannedAt = max(observations.scannedAt ?? .distantPast, now)
                }
            }
        }

        let existing = try store.read("prices.json", default: PricingCatalog())
        let refreshAfter = max(priceAttemptAt ?? .distantPast, existing.lastAttemptAt ?? .distantPast)
        if checkPricing && settings.refreshPricesAutomatically && provider == nil && fetch == .all
            && now.timeIntervalSince(refreshAfter) >= 86_400 {
            return try await refreshPricing()
        }
        return try load()
    }

    public enum CheckKind: Sendable { case all, usage, quota }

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
        case .devin, .minimax: SourceScan()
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
            for provider in providers {
                let environment = environments[provider] ?? [:]
                group.addTask {
                    await AccountProbe.scan(
                        provider: provider, home: home, environment: environment,
                        allowCursorKeychainPrompt: provider == .cursor && allowCursorKeychainPrompt
                    )
                }
            }
            var results: [AccountStatus] = []
            for await status in group { results.append(status) }
            return results
        }
    }

    private static func readRemote(
        _ hosts: [RemoteHost], providers: [Provider], sshConfig: String?
    ) async -> [RemoteScanResult] {
        guard !hosts.isEmpty, !providers.isEmpty else { return [] }
        return await withTaskGroup(of: [RemoteScanResult].self, returning: [RemoteScanResult].self) { group in
            for host in hosts {
                group.addTask { await RemoteUsage.fetch(host, providers: providers, sshConfig: sshConfig) }
            }
            var results: [RemoteScanResult] = []
            for await result in group { results += result }
            return results
        }
    }

    private func merge(_ incoming: [UsageRecord]) throws -> Int {
        guard !incoming.isEmpty else { return 0 }
        var updated = Set<String>()
        _ = try store.mutate("usage.json", default: [String: UsageRecord]()) { existing in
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

    public static func decode(_ data: Data) throws -> [UsageRecord] {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { reader in
            let container = try reader.singleValueContainer()
            let raw: Any = if let string = try? container.decode(String.self) { string }
                else if let seconds = try? container.decode(Double.self) { seconds }
                else { throw UsageError.invalidData("Unrecognized timestamp.") }
            guard let date = JSONFields.date(raw) else { throw UsageError.invalidData("Unrecognized timestamp.") }
            return date
        }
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
