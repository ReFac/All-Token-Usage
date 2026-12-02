import Foundation

public actor UsageEngine {
    private let paths: AppPaths
    private let store: DiskStore
    private let settingsStore: AppSettingsStore
    private let context: ScanContext
    private let scheduler: NativeScheduler
    private var hookStamps: [String: TimeInterval] = [:]
    private let remoteLiveOutput = RemoteLiveOutput()
    private var history: (usage: DiskStore.FileRevision?, prices: DiskStore.FileRevision?, data: NativeUsageHistory)?
    private var indexedHistory: (revision: DiskStore.FileRevision?, index: UsageRecordIndex)?
    private var loadedRevisions: [DiskStore.FileRevision?] = []
    private static let snapshotFiles = [
        "usage.json", "settings.json", "prices.json", "observations.json", "accounts.json",
        "Credentials/profile-api-keys.json", "Credentials/gemini.json",
    ]
    private var observedRevisions: [DiskStore.FileRevision?] = []
    public private(set) var nextPoll = Date.distantPast
    private var pendingCodexResets: [UUID: PendingCodexReset] = [:]
    private var resettingCodexAccounts: Set<String> = []
    private struct Observations: Codable, Equatable {
        var sources: [String: SourceStatus] = [:]
        var accounts: [String: AccountStatus] = [:]
        var codexAccounts: [CodexAccountQuota]?
        var accountSelection: [String: String]?
        var inventory: [ConversationInventoryEntry]?
        var cursorAccountCredential: String?
        var cursorAccountCheckedAt: Double?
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
        scheduler = NativeScheduler(paths: paths, environment: environment)
        store = DiskStore(paths: paths)
        settingsStore = AppSettingsStore(paths: paths)
        context = ScanContext(home: paths.home, environment: environment)
    }

    public func loadSettings() throws -> AppSettings {
        try settingsStore.read()
    }

    private func pricedHistory() throws -> NativeUsageHistory {
        let usage = store.revision("usage.json")
        let prices = store.revision("prices.json")
        if let history, history.usage == usage, history.prices == prices { return history.data }
        let data = usage == nil ? NativeUsageHistory() : try NativeUsageHistory.load(directory: paths.dataDirectory)
        history = (usage, prices, data)
        return data
    }

    /// The GUI keeps its published snapshot while the shared files and polling deadlines are unchanged.
    public func pollForChanges(onStart: (@MainActor @Sendable () -> Void)? = nil) async throws -> UsageSnapshot? {
        let revisions = Self.snapshotFiles.map(store.revision)
        let now = Date()
        let notified = hookStamps.contains { id, seen in
            let file = paths.dataDirectory.appending(path: "HookNotifications/" + id + ".stamp")
            let modified = try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
            return modified.map { $0.timeIntervalSince1970 > seen + 0.000001 } ?? false
        }
        guard notified || revisions != observedRevisions || now >= nextPoll else { return nil }
        let snapshot = try await tick(onStart: onStart)
        observedRevisions = loadedRevisions
        return snapshot
    }

    public func load() throws -> UsageSnapshot {
        let revisions = Self.snapshotFiles.map(store.revision)
        var signature = Hasher()
        signature.combine(revisions)
        signature.combine(Calendar.current.startOfDay(for: Date()))
        var snapshot = UsageSnapshot()
        snapshot.presentationRevision = signature.finalize()
        let prepared = try pricedHistory()
        snapshot.records = prepared.records
        let day = UsageRecordIndex.currentDay()
        if let cached = indexedHistory, cached.revision == revisions[0], cached.index.day == day {
            snapshot.recordIndex = cached.index
        } else {
            let index = UsageRecordIndex(snapshot.records, day: day)
            indexedHistory = (revisions[0], index)
            snapshot.recordIndex = index
        }
        snapshot.pricing = try store.read("prices.json", default: PricingCatalog())
        snapshot.pricing.preparedCosts = prepared.costs
        snapshot.settings = try loadSettings()
        let observed = try store.read("observations.json", default: Observations())
        let accounts = try NativeAccountView.read(paths: paths, environment: context.environment)
        snapshot.accountProfiles = Dictionary(grouping: accounts.registry.profiles, by: \.provider)
        snapshot.activeAccountProfiles = accounts.registry.activeProfiles
        snapshot.codexAccounts = accounts.codexAccounts
        snapshot.accountIdentities = Dictionary(grouping: accounts.identities, by: \.provider)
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
        let byProvider = Dictionary(uniqueKeysWithValues: accounts.accounts.map { ($0.provider, $0) })
        snapshot.accounts = snapshot.settings.orderedProviders.compactMap { byProvider[$0] }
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

    public func sourceHook(_ provider: Provider, action: String) throws -> String {
        guard SourceCatalog.hookProviders.contains(provider), ["enable", "disable", "status", "notify"].contains(action) else {
            throw UsageError.invalidData("This tool does not support this notification action.")
        }
        var environment = ExtendedCollector.environment(context)
        environment["TOKEN_USAGE_DATA_DIR"] = paths.dataDirectory.path
        var request: [String: Any] = ["hook": action, "id": provider.rawValue, "home": paths.home.path,
            "environment": environment, "launcher": [paths.terminalExecutable.path, "sources", "notify", provider.rawValue]]
        if action != "notify", let path = try loadSettings().sourcePreference(for: provider).path { request["path"] = path }
        let input = try JSONSerialization.data(withJSONObject: request)
        guard let output = RustCollector.run(["__source-hook"], stdin: input, dataDirectory: paths.dataDirectory),
              let info = try JSONSerialization.jsonObject(with: output) as? [String: Any] else {
            throw UsageError.operation("Could not configure notifications.")
        }
        if action == "notify" { return "{}" }
        guard let status = info["status"] as? String else { throw UsageError.invalidData("Missing hook status.") }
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
        struct Tool: Encodable { let id: String; let path: String? }
        struct Request: Encodable {
            let home: String
            let recentSince: Int
            let sources: [Tool]
            let stored: [UsageRecord]
        }
        let sources = origin.includes(nil) ? candidates.filter { tool in
            (provider == nil || provider == tool) && settings.tracksCLIUsage(tool, on: .local)
                && settings.sourcePreference(for: tool).mode != .removed
        }.map { Tool(id: $0.rawValue, path: settings.sourcePreference(for: $0).path) } : []

        func eligible(_ row: UsageRecord) -> Bool {
            guard origin.includes(row), provider == nil || row.provider == provider else { return false }
            if let host = row.origin {
                return configuredHosts.contains(host) && settings.tracksCLIUsage(row.provider, on: .remote(host))
                    && remotes[host]?.sources[row.provider.rawValue]?.preference.mode != .removed
            }
            return settings.tracksCLIUsage(row.provider, on: .local) && settings.sourcePreference(for: row.provider).mode != .removed
        }
        var stored = try pricedHistory().records.prefix(while: { ($0.timestamp ?? .distantPast) >= start }).filter(eligible)
        if refreshRemote {
            for host in settings.remoteHosts where origin.includes(host.destination) {
                let events = await remoteLiveOutput.latest(for: host, sshConfig: context.environment["TOKEN_USAGE_SSH_CONFIG"])
                stored += events.filter(eligible)
            }
        }
        try Task.checkCancellation()
        let request = Request(home: paths.home.path, recentSince: Int(start.timeIntervalSince1970.rounded(.down)), sources: sources, stored: stored)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .custom { date, writer in
            var box = writer.singleValueContainer()
            try box.encode(date.ISO8601Format(Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
        }
        guard let result = RustCollector.run(["__ui-analysis", "inspect"], stdin: try encoder.encode(request),
                                             dataDirectory: paths.dataDirectory, processEnvironment: context.environment) else {
            throw UsageError.operation("Could not inspect active CLI output.")
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { try Interchange.timestamp(from: $0) }
        return try decoder.decode(LiveOutputInspection.self, from: result)
    }

    public func releaseLiveOutputCache() async {
        await remoteLiveOutput.reset()
    }

    public func tick(
        force: Bool = false, provider: Provider? = nil, fetch: CheckKind = .all,
        allowCursorKeychainPrompt: Bool = false, checkPricing: Bool = true,
        origin: UsageOrigin = .all,
        onStart: (@MainActor @Sendable () -> Void)? = nil
    ) async throws -> UsageSnapshot {
        let kind = switch fetch { case .all: "all"; case .usage: "usage"; case .quota: "quota" }
        let wake = try await scheduler.tick(force: force, provider: provider, kind: kind, origin: origin,
                                            pricing: checkPricing, allowPrompt: allowCursorKeychainPrompt, onStart: onStart)
        let now = Date()
        let tomorrow = Calendar.current.date(byAdding: .day, value: 1, to: Calendar.current.startOfDay(for: now))
        nextPoll = min(now.addingTimeInterval(wake.interval), tomorrow ?? .distantFuture)
        hookStamps = wake.hooks
        return try load()
    }

    public enum CheckKind: Sendable { case all, usage, quota }

    public func setRemotePolling(
        destination: String, provider: Provider?, changes: [(PollingKind, Int?)]
    ) async throws -> UsageSnapshot {
        try await scheduler.hosts(origin: .remote(destination), edits: changes, provider: provider)
        nextPoll = .distantPast
        return try load()
    }

    public func refreshHostSettings(origin: UsageOrigin = .all) async throws -> UsageSnapshot {
        try await scheduler.hosts(origin: origin)
        return try load()
    }

    public func prepareCodexReset(profileID: String?) async throws -> CodexResetReview {
        let profile = try codexProfile(profileID)
        let session = try RustResetSession(paths: paths, environment: context.environment)
        let prepared: RustResetSession.Prepared = try session.request(["action": "prepare", "profile": profileID ?? "default"])
        let selected = try AccountProfiles.activeID(.codex, paths: paths)
        let account = prepared.account.displayed(settings: try loadSettings(), profile: profile, selected: selected)
        let now = Date()
        let review = CodexResetReview(id: prepared.reviewID, account: account, expiresAt: now.addingTimeInterval(prepared.expiresIn))
        pendingCodexResets = pendingCodexResets.filter { $0.value.expiresAt > now && $0.value.review.account.profileID != profileID }
        pendingCodexResets[review.id] = PendingCodexReset(review: review, session: session)
        return review
    }

    public func confirmCodexReset(reviewID: UUID) throws {
        guard var pending = pendingCodexResets[reviewID], pending.expiresAt > Date(), !pending.confirmed else {
            throw UsageError.operation("Start a new review before resetting Codex quota.")
        }
        let _: RustResetSession.Confirmation = try pending.session.request(["action": "confirm", "reviewID": reviewID.uuidString])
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
        let reply: RustResetSession.Redemption = try pending.session.request(["action": "redeem", "reviewID": reviewID.uuidString])
        let outcome = reply.outcome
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

    public func importFile(_ url: URL, provider: Provider? = nil) throws -> Int {
        let arguments = ["__import-file", "native", url.path] + (provider.map { [$0.rawValue] } ?? [])
        guard let data = RustCollector.run(arguments, dataDirectory: paths.dataDirectory),
              let result = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let count = result["count"] as? Int else {
            throw UsageError.invalidData("No attributable usage records were found in a supported file.")
        }
        return count
    }

    public func refreshPricing() async throws -> UsageSnapshot {
        if let active = priceRefresh {
            try await active.value
            return try load()
        }
        let directory = paths.dataDirectory
        let task = Task.detached(priority: .utility) {
            guard RustCollector.run(["__refresh-prices"], dataDirectory: directory) != nil else {
                throw UsageError.operation("Could not refresh the pricing catalog.")
            }
        }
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
