import CryptoKit
import Foundation

public struct HostCLISwitches: Codable, Equatable, Sendable {
    public var usageEnabled: Bool?
    public var quotaVisible: Bool?

    public init(usageEnabled: Bool? = nil, quotaVisible: Bool? = nil) {
        self.usageEnabled = usageEnabled
        self.quotaVisible = quotaVisible
    }
}

/// Read-only observations from a configured SSH host. Credentials stay on that host.
public struct RemoteHostSettings: Codable, Equatable, Sendable {
    public let sources: [String: HostedSourceReading]
    public let polling: [String: PollingSettings]
    public let accounts: [RemoteAccountReading]
    public let checkedAt: Date?
    public let defaultPollingSeconds: Int?
    public let defaultLiveSpeedSeconds: Int?
    public let liveSpeedSeconds: Int?

    public var liveSpeedInterval: Int {
        liveSpeedSeconds ?? defaultLiveSpeedSeconds ?? HostPerformance.standardSpeedSeconds
    }

    public init(
        sources: [String: HostedSourceReading], polling: [String: PollingSettings],
        accounts: [RemoteAccountReading], checkedAt: Date?,
        defaultPollingSeconds: Int? = nil, defaultLiveSpeedSeconds: Int? = nil,
        liveSpeedSeconds: Int? = nil
    ) {
        self.sources = sources
        self.polling = polling
        self.accounts = accounts
        self.checkedAt = checkedAt
        self.defaultPollingSeconds = defaultPollingSeconds
        self.defaultLiveSpeedSeconds = defaultLiveSpeedSeconds
        self.liveSpeedSeconds = liveSpeedSeconds
    }
}

/// A source and the configuration reported on the computer where it runs.
public struct HostedSourceReading: Codable, Equatable, Sendable {
    public let provider: Provider
    public let files: Int
    public let failures: Int
    public let events: Int
    public let note: String?
    public let detected: Bool?
    public let executablePath: String?
    public let preference: SourcePreference

    public init(status: SourceStatus, preference: SourcePreference, executablePath: String? = nil) {
        provider = status.provider
        files = status.files
        failures = status.failures
        events = status.events
        note = status.note
        detected = status.detected
        self.executablePath = executablePath
        self.preference = preference
    }

    public var status: SourceStatus {
        SourceStatus(provider: provider, files: files, failures: failures, events: events, note: note, detected: detected)
    }
}

public struct RemoteAccountReading: Codable, Equatable, Sendable {
    public let provider: Provider
    public let status: AccountStatus
    public let profileID: String?
    public let identityKey: String?
    public let label: String?
    public let isSelected: Bool?

    public init(status: AccountStatus, profileID: String? = nil, identityKey: String? = nil,
                label: String? = nil, isSelected: Bool? = nil) {
        provider = status.provider
        self.status = status
        self.profileID = profileID
        self.identityKey = identityKey
        self.label = label
        self.isSelected = isSelected
    }
}

public struct HostedSource: Identifiable, Sendable {
    public let provider: Provider
    public let host: UsageOrigin
    public let status: SourceStatus?
    public let preference: SourcePreference
    public let executablePath: String?

    public var id: String { host.storageValue + ":" + provider.rawValue }
}

public struct HostedAccount: Identifiable, Sendable {
    public let host: UsageOrigin
    public let status: AccountStatus
    public let profileID: String?
    public var label: String?
    public let identityKey: String?
    public var availableHosts: [UsageOrigin]
    public let isSelected: Bool
    public let codex: CodexAccountQuota?
    public let canRename: Bool

    public var provider: Provider { status.provider }

    public var id: String {
        let localID = provider.rawValue + ":" + (codex?.id ?? profileID ?? "")
        return host == .local ? localID : host.storageValue + ":" + localID
    }
}

enum HostAccountIdentity {
    static func digest(_ value: String?, namespace: String = "login:") -> String? {
        guard let value = UsageAccountIdentity.safeName(value)?.lowercased(),
              (namespace != "login:" || value.contains("@")),
              !value.contains(where: \.isWhitespace) else { return nil }
        return SHA256.hash(data: Data((namespace + value).utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static func key(_ digest: String?, provider: Provider) -> String? {
        guard let digest, digest.utf8.count == 64,
              digest.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return nil }
        return provider.rawValue + ":" + digest
    }

    static func codexQuotaDigest(_ fingerprint: String?) -> String? {
        digest(fingerprint, namespace: "host-settings:")
    }
}

public extension UsageSnapshot {
    func isSourceRemoved(_ provider: Provider, origin: String?) -> Bool {
        if let origin { return remoteHostSettings[origin]?.sources[provider.rawValue]?.preference.mode == .removed }
        return settings.sourcePreference(for: provider).mode == .removed
    }

    func polling(for provider: Provider, on host: UsageOrigin) -> PollingSettings {
        if case .remote(let destination) = host {
            let recommended = defaultPollingSeconds(on: host)
            return remoteHostSettings[destination]?.polling[provider.rawValue]
                ?? PollingSettings(usageSeconds: recommended, quotaSeconds: recommended)
        }
        return settings.polling(for: provider)
    }

    func defaultPollingSeconds(on host: UsageOrigin) -> Int {
        if case .remote(let destination) = host {
            return remoteHostSettings[destination]?.defaultPollingSeconds ?? HostPerformance.standardPollingSeconds
        }
        return PollingSettings.defaultIntervalSeconds
    }

    func hostSources(for origin: UsageOrigin) -> [HostedSource] {
        var rows: [HostedSource] = []
        if origin.includes(nil) {
            let status = Dictionary(sources.map { ($0.provider, $0) }, uniquingKeysWith: { first, _ in first })
            let paths = Dictionary(accounts.compactMap { item in item.executablePath.map { (item.provider, $0) } },
                                   uniquingKeysWith: { first, _ in first })
            let detected = detectedSources { $0 == nil }
            for provider in settings.orderedProviders {
                let preference = settings.sourcePreference(for: provider)
                guard detected.contains(provider) || preference.mode != .automatic else { continue }
                rows.append(HostedSource(provider: provider, host: .local, status: status[provider],
                                         preference: preference, executablePath: paths[provider]))
            }
        }
        guard origin != .local else { return rows }
        let hosts = remoteOrigins.filter { origin.includes($0) }
        guard !hosts.isEmpty else { return rows }
        let known = Set(hosts)
        var recorded = indexedRecords.counts
        for entry in conversationInventory {
            guard let host = entry.origin, known.contains(host), recorded[host]?[entry.provider] == nil else { continue }
            recorded[host, default: [:]][entry.provider] = 0
        }
        for host in hosts {
            let usage = recorded[host] ?? [:]
            let available = remoteHostSettings[host]?.sources ?? [:]
            for provider in settings.orderedProviders {
                let reading = available[provider.rawValue]
                guard reading?.status.detected == true || reading?.executablePath != nil
                    || reading.map({ $0.files > 0 || $0.events > 0 || $0.preference.mode != .automatic }) == true
                    || usage[provider] != nil else { continue }
                let historical = usage[provider].map {
                    SourceStatus(provider: provider, files: 0, failures: 0, events: $0, note: nil, detected: true)
                }
                rows.append(HostedSource(provider: provider, host: .remote(host), status: reading?.status ?? historical,
                                         preference: reading?.preference ?? SourcePreference(),
                                         executablePath: reading?.executablePath))
            }
        }
        return rows
    }

    func hostAccounts(for origin: UsageOrigin, settings: AppSettings) -> [HostedAccount] {
        hostedAccounts(for: origin, settings: settings, filtersQuota: false, requiresPolling: false)
    }

    func hostedAccounts(
        for origin: UsageOrigin, settings preferences: AppSettings, filtersQuota: Bool, requiresPolling: Bool
    ) -> [HostedAccount] {
        var candidates = origin.includes(nil) ? localHostedAccounts(settings: preferences, filtersQuota: filtersQuota) : []
        let destinations = origin == .local ? [] : remoteOrigins.filter { origin.includes($0) }
        let hostedSources = filtersQuota ? [] : hostSources(for: origin).filter { $0.host != .local }
        for destination in destinations {
            let host = UsageOrigin.remote(destination)
            var seen: Set<Provider> = []
            for entry in remoteHostSettings[destination]?.accounts ?? [] where entry.status.provider == entry.provider {
                seen.insert(entry.provider)
                candidates.append(HostedAccount(
                    host: host, status: entry.status, profileID: entry.profileID,
                    label: UsageAccountIdentity.safeName(entry.label),
                    identityKey: HostAccountIdentity.key(entry.identityKey, provider: entry.provider),
                    availableHosts: [host], isSelected: entry.isSelected ?? false, codex: nil, canRename: false
                ))
            }
            for source in hostedSources where source.host == host && !seen.contains(source.provider)
                && source.preference.mode != .removed {
                let status = AccountStatus(provider: source.provider, executablePath: source.executablePath, windows: [],
                                           checkedAt: nil, message: "Account details are unavailable on this host.")
                candidates.append(HostedAccount(host: host, status: status, profileID: nil, label: nil, identityKey: nil,
                                                availableHosts: [host], isSelected: false, codex: nil, canRename: false))
            }
        }
        if filtersQuota {
            candidates.removeAll { $0.status.windows.isEmpty || !preferences.showsCLIQuota($0.provider, on: $0.host) }
        }
        if requiresPolling {
            candidates.removeAll { row in
                if case .remote(let host) = row.host {
                    let source = remoteHostSettings[host]?.sources[row.provider.rawValue]
                    return source?.preference.mode == .removed || polling(for: row.provider, on: row.host).quotaSeconds == nil
                }
                return preferences.sourcePreference(for: row.provider).mode == .removed
                    || preferences.polling(for: row.provider).quotaSeconds == nil
            }
        }

        var positions: [String: Int] = [:]
        var result: [HostedAccount] = []
        for candidate in candidates {
            guard origin == .all, let key = candidate.identityKey else {
                result.append(candidate)
                continue
            }
            guard let position = positions[key] else {
                positions[key] = result.count
                result.append(candidate)
                continue
            }
            if !result[position].availableHosts.contains(candidate.host) {
                result[position].availableHosts.append(candidate.host)
            }
            let chosenHost = preferences.quotaAccountHostPreferences?[key] == candidate.host && result[position].host != candidate.host
            let activeOnHost = result[position].host == candidate.host && candidate.isSelected && !result[position].isSelected
            if chosenHost || activeOnHost {
                let available = result[position].availableHosts
                result[position] = candidate
                result[position].availableHosts = available
            }
        }

        // Name a provider's accounts when the scoped rows represent more than one login.
        // A remote row that lacks an identity keeps its host attribution in the view.
        let namedRows = Dictionary(grouping: result.filter { $0.label != nil || $0.identityKey != nil }, by: \.provider)
        for index in result.indices {
            let provider = result[index].provider
            let hasScopedIdentities = (namedRows[provider]?.count ?? 0) > 1
            let showLocalLabels = origin != .all && result[index].host == .local && showsAccountNames(for: provider)
            if !hasScopedIdentities && !showLocalLabels {
                result[index].label = nil
            }
        }
        return result
    }

    private func localHostedAccounts(settings: AppSettings, filtersQuota: Bool) -> [HostedAccount] {
        func row(_ status: AccountStatus, profileID: String?, codex: CodexAccountQuota? = nil) -> HostedAccount {
            let identity = accountIdentity(for: status.provider, profileID: profileID)
            return HostedAccount(
                host: .local, status: status, profileID: profileID,
                label: identity?.name(settings: settings, language: settings.language) ?? codex?.label,
                identityKey: HostAccountIdentity.key(HostAccountIdentity.codexQuotaDigest(codex?.accountFingerprint)
                    ?? codex?.hostIdentityKey ?? status.hostIdentityKey ?? identity?.hostIdentity,
                                                     provider: status.provider),
                availableHosts: [.local], isSelected: codex?.isSelected ?? identity?.isSelected ?? true,
                codex: codex, canRename: identity != nil
            )
        }
        var result: [HostedAccount] = []
        let codex = codexAccounts.filter { reading in
            !reading.status.windows.isEmpty || (!filtersQuota && (reading.authenticated == true
                || accountIdentity(for: .codex, profileID: reading.profileID) != nil))
        }
        for status in accounts {
            let provider = status.provider
            if provider == .codex, !codex.isEmpty {
                result.append(contentsOf: codex.map { row($0.status, profileID: $0.profileID, codex: $0) })
                continue
            }
            let activeProfileID = activeAccountProfiles[provider]?.id
            let identities = accountIdentities[provider] ?? []
            if filtersQuota || !identities.isEmpty || status.executablePath != nil || !status.windows.isEmpty {
                result.append(row(status, profileID: activeProfileID))
            }
            if !filtersQuota {
                for identity in identities where identity.profileID != activeProfileID {
                    let inactive = AccountStatus(provider: provider, executablePath: status.executablePath, windows: [],
                                                 checkedAt: nil, message: "Account quota has not been checked.")
                    result.append(row(inactive, profileID: identity.profileID))
                }
            }
        }
        // A caller can construct a local snapshot directly from the Codex profile readings.
        if !accounts.contains(where: { $0.provider == .codex }) {
            result.append(contentsOf: codex.map { row($0.status, profileID: $0.profileID, codex: $0) })
        }
        return result
    }
}

public extension AppSettings {
    func tracksCLIUsage(_ provider: Provider, on host: UsageOrigin) -> Bool {
        hostCLISwitches?[host.storageValue + "/" + provider.rawValue]?.usageEnabled != false
    }

    func showsCLIQuota(_ provider: Provider, on host: UsageOrigin) -> Bool {
        hostCLISwitches?[host.storageValue + "/" + provider.rawValue]?.quotaVisible != false
    }

    mutating func setCLISwitch(_ provider: Provider, on host: UsageOrigin, usage: Bool? = nil, quota: Bool? = nil) {
        guard host != .all else { return }
        let key = host.storageValue + "/" + provider.rawValue
        var values = hostCLISwitches ?? [:]
        var row = values[key] ?? HostCLISwitches()
        if let usage { row.usageEnabled = usage ? nil : false }
        if let quota { row.quotaVisible = quota ? nil : false }
        values[key] = row == HostCLISwitches() ? nil : row
        hostCLISwitches = values.isEmpty ? nil : values
    }

    mutating func mergeCLISwitches(from previous: AppSettings, to next: AppSettings) {
        let before = previous.hostCLISwitches ?? [:]
        let after = next.hostCLISwitches ?? [:]
        guard before != after else { return }
        var values = hostCLISwitches ?? [:]
        for key in Set(before.keys).union(after.keys) where before[key] != after[key] {
            let old = before[key] ?? HostCLISwitches()
            let new = after[key] ?? HostCLISwitches()
            var value = values[key] ?? HostCLISwitches()
            if old.usageEnabled != new.usageEnabled { value.usageEnabled = new.usageEnabled }
            if old.quotaVisible != new.quotaVisible { value.quotaVisible = new.quotaVisible }
            values[key] = value == HostCLISwitches() ? nil : value
        }
        hostCLISwitches = values.isEmpty ? nil : values
    }

    func hostViewOrigin(for key: String, default origin: UsageOrigin = .local) -> UsageOrigin {
        hostViewOrigins?[key] ?? origin
    }

    mutating func setPreferredHost(_ host: UsageOrigin, for identityKey: String) {
        guard host != .all else { return }
        var preferred = quotaAccountHostPreferences ?? [:]
        preferred[identityKey] = host
        quotaAccountHostPreferences = preferred
    }
}
