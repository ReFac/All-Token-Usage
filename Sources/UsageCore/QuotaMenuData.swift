import Foundation

public struct QuotaMenuAccount: Identifiable, Sendable {
    public let status: AccountStatus
    public let codex: CodexAccountQuota?
    public let profileID: String?
    public let label: String?
    public let canRename: Bool
    public let host: UsageOrigin
    public let availableHosts: [UsageOrigin]
    public let identityKey: String?
    public let isSelected: Bool

    public var id: String {
        let localID = status.provider.rawValue + ":" + (codex?.id ?? profileID ?? "")
        return host == .local ? localID : host.storageValue + ":" + localID
    }
}

public struct QuotaMenuGroup: Identifiable, Sendable {
    public let provider: Provider
    public let rows: [QuotaMenuAccount]

    public var id: Provider { provider }
    public var preferred: QuotaMenuAccount? { rows.first(where: \.isSelected) ?? rows.first }
}

public enum QuotaMenuData {
    private static func row(_ entry: HostedAccount) -> QuotaMenuAccount {
        QuotaMenuAccount(status: entry.status, codex: entry.codex, profileID: entry.profileID,
                         label: entry.label, canRename: entry.canRename && entry.label != nil,
                         host: entry.host, availableHosts: entry.availableHosts, identityKey: entry.identityKey,
                         isSelected: entry.isSelected)
    }

    public static func rows(
        for provider: Provider, snapshot: UsageSnapshot, settings: AppSettings, origin: UsageOrigin = .local
    ) -> [QuotaMenuAccount] {
        snapshot.hostedAccounts(for: origin, settings: settings, filtersQuota: true, requiresPolling: false)
            .filter { $0.provider == provider }.map(row)
    }

    public static func trackedGroups(
        snapshot: UsageSnapshot, settings: AppSettings, origin: UsageOrigin = .local
    ) -> [QuotaMenuGroup] {
        let rows = snapshot.hostedAccounts(for: origin, settings: settings, filtersQuota: true, requiresPolling: true)
        let grouped = Dictionary(grouping: rows, by: \.provider)
        return settings.orderedProviders.compactMap { provider in
            grouped[provider].map { QuotaMenuGroup(provider: provider, rows: $0.map(row)) }
        }
    }

    public static func groups(
        snapshot: UsageSnapshot, settings preferences: AppSettings, now: Date, origin: UsageOrigin = .local
    ) -> [QuotaMenuGroup] {
        guard preferences.menuBar.showsPlanQuota else { return [] }
        return orderedGroups(snapshot: snapshot, settings: preferences, now: now, origin: origin,
                             providers: preferences.menuBar.visibleProviders)
    }

    public static func statusGroups(
        snapshot: UsageSnapshot, settings preferences: AppSettings, now: Date, origin: UsageOrigin = .local
    ) -> [QuotaMenuGroup] {
        let menu = preferences.menuBar
        guard menu.showsStatusQuota, menu.statusQuotaProviders?.isEmpty != true else { return [] }
        let groups = orderedGroups(snapshot: snapshot, settings: preferences, now: now, origin: origin,
                                   providers: menu.statusQuotaProviders ?? menu.visibleProviders)
        // Seed the checkboxes from the user's existing status display.
        return menu.statusQuotaProviders != nil || menu.showsMultipleAccountLabels ? groups : Array(groups.prefix(1))
    }

    private static func orderedGroups(
        snapshot: UsageSnapshot, settings preferences: AppSettings, now: Date, origin: UsageOrigin, providers: [Provider]?
    ) -> [QuotaMenuGroup] {
        let settings = preferences.menuBar
        let permitted = providers.map(Set.init)
        let groups = trackedGroups(snapshot: snapshot, settings: preferences, origin: origin).filter {
            permitted?.contains($0.provider) ?? true
        }
        let order = Dictionary(uniqueKeysWithValues: preferences.orderedMenuBarProviders.enumerated().map { ($1, $0) })
        return groups.sorted { left, right in
            guard let lhsStatus = left.preferred?.status, let rhsStatus = right.preferred?.status else { return left.id.rawValue < right.id.rawValue }
            switch settings.order {
            case .mostUsed:
                let lhs = primaryWindow(lhsStatus, now: now, preference: settings.quotaWindowPreference)?.usedPercent ?? -1
                let rhs = primaryWindow(rhsStatus, now: now, preference: settings.quotaWindowPreference)?.usedPercent ?? -1
                if lhs != rhs { return lhs > rhs }
            case .nearestReset:
                let lhs = nextReset(lhsStatus, now: now, preference: settings.quotaWindowPreference)
                let rhs = nextReset(rhsStatus, now: now, preference: settings.quotaWindowPreference)
                if lhs != rhs { return lhs < rhs }
            case .name:
                let comparison = left.provider.name.localizedStandardCompare(right.provider.name)
                if comparison != .orderedSame { return comparison == .orderedAscending }
            case .configured:
                break
            }
            return order[left.provider, default: .max] < order[right.provider, default: .max]
        }
    }

    private static func priority(_ window: QuotaWindow, now: Date, preference: QuotaWindowPreference) -> Int {
        let expired = window.resetsAt.map { $0 <= now } ?? false
        let preferred = window.isFiveHour == (preference == .fiveHour)
        return (expired ? 2 : 0) + (preferred ? 0 : 1)
    }

    public static func orderedWindows(
        _ account: AccountStatus, now: Date, preference: QuotaWindowPreference = .fiveHour
    ) -> [QuotaWindow] {
        guard account.windows.count > 1 else { return account.windows }
        var windows = account.windows.sorted {
            priority($0, now: now, preference: preference) < priority($1, now: now, preference: preference)
        }
        if let primary = primaryWindow(account, now: now, preference: preference),
           let index = windows.firstIndex(of: primary), index > 0 {
            windows.remove(at: index)
            windows.insert(primary, at: 0)
        }
        return windows
    }

    public static func primaryWindow(
        _ account: AccountStatus, now: Date, preference: QuotaWindowPreference = .fiveHour
    ) -> QuotaWindow? {
        account.windows.min {
            let left = priority($0, now: now, preference: preference)
            let right = priority($1, now: now, preference: preference)
            return left == right ? $0.usedPercent > $1.usedPercent : left < right
        }
    }

    public static func planWindow(
        _ account: AccountStatus, now: Date, preference: QuotaWindowPreference = .fiveHour
    ) -> QuotaWindow? {
        guard let primary = primaryWindow(account, now: now, preference: preference) else { return nil }
        if primary.isFiveHour { return primary }
        let rank = priority(primary, now: now, preference: preference)
        return account.windows.first {
            ["plan", "monthly membership credits"].contains($0.name.lowercased())
                && priority($0, now: now, preference: preference) == rank
        } ?? primary
    }

    private static func nextReset(_ account: AccountStatus, now: Date, preference: QuotaWindowPreference) -> Date {
        guard let primary = primaryWindow(account, now: now, preference: preference) else { return .distantFuture }
        let rank = priority(primary, now: now, preference: preference)
        return account.windows.lazy.filter { priority($0, now: now, preference: preference) == rank }
            .compactMap(\.resetsAt).filter { $0 > now }.min() ?? .distantFuture
    }
}

public extension AppSettings {
    func quotaAccountAlias(for provider: Provider, profileID: String?) -> String? {
        if provider == .codex { return codexAccountAlias(profileID: profileID) }
        return quotaAccountAliases?[provider.rawValue]?[profileID ?? "default"]
    }

    mutating func setQuotaAccountAlias(_ alias: String?, for provider: Provider, profileID: String?) throws {
        if provider == .codex {
            try setCodexAccountAlias(alias, profileID: profileID)
            return
        }
        guard SourceCatalog.quotaProviders.contains(provider),
              profileID.map({ UUID(uuidString: $0) != nil && AccountProfiles.supported.contains(provider) }) != false else {
            throw UsageError.invalidData("Select an account that supports quota tracking.")
        }
        let alias = alias?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        if let alias, alias.count > 80 || alias.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) {
            throw UsageError.invalidData("Enter an account alias up to 80 characters.")
        }
        var providers = quotaAccountAliases ?? [:]
        var labels = providers[provider.rawValue] ?? [:]
        labels[profileID ?? "default"] = alias
        providers[provider.rawValue] = labels.isEmpty ? nil : labels
        quotaAccountAliases = providers.isEmpty ? nil : providers
    }

    mutating func mergeQuotaAliasChanges(from previous: AppSettings, to next: AppSettings) {
        let before = previous.quotaAccountAliases ?? [:]
        let after = next.quotaAccountAliases ?? [:]
        var current = quotaAccountAliases ?? [:]
        for provider in Set(before.keys).union(after.keys) where before[provider] != after[provider] {
            let oldLabels = before[provider] ?? [:]
            let newLabels = after[provider] ?? [:]
            var labels = current[provider] ?? [:]
            for profile in Set(oldLabels.keys).union(newLabels.keys) where oldLabels[profile] != newLabels[profile] {
                labels[profile] = newLabels[profile]
            }
            current[provider] = labels.isEmpty ? nil : labels
        }
        quotaAccountAliases = current.isEmpty ? nil : current
    }
}
