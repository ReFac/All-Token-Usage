import Foundation

public struct QuotaMenuAccount: Identifiable, Sendable {
    public let status: AccountStatus
    public let codex: CodexAccountQuota?
    public let profileID: String?
    public let label: String?
    public let canRename: Bool

    public var id: String { status.provider.rawValue + ":" + (codex?.id ?? profileID ?? "") }
}

public struct QuotaMenuGroup: Identifiable, Sendable {
    public let provider: Provider
    public let rows: [QuotaMenuAccount]

    public var id: Provider { provider }
    public var preferred: QuotaMenuAccount? { rows.first { $0.codex?.isSelected == true } ?? rows.first }
}

public enum QuotaMenuData {
    public static func rows(for provider: Provider, snapshot: UsageSnapshot, settings: AppSettings) -> [QuotaMenuAccount] {
        func row(status: AccountStatus, profileID: String?, codex: CodexAccountQuota? = nil) -> QuotaMenuAccount {
            let identity = snapshot.accountIdentity(for: provider, profileID: profileID)
            let showsName = snapshot.showsAccountNames(for: provider) && identity != nil
            return QuotaMenuAccount(
                status: status, codex: codex, profileID: profileID,
                label: showsName ? identity?.name(settings: settings, language: settings.language) : nil,
                canRename: showsName
            )
        }
        if provider == .codex {
            let checked = snapshot.codexAccounts.filter { !$0.status.windows.isEmpty }
            if !checked.isEmpty {
                return checked.map { row(status: $0.status, profileID: $0.profileID, codex: $0) }
            }
        }
        guard let status = snapshot.accounts.first(where: { $0.provider == provider && !$0.windows.isEmpty }) else { return [] }
        return [row(status: status, profileID: snapshot.activeAccountProfiles[provider]?.id)]
    }

    public static func trackedGroups(snapshot: UsageSnapshot, settings: AppSettings) -> [QuotaMenuGroup] {
        settings.orderedProviders.compactMap { provider in
            guard settings.sourcePreference(for: provider).mode != .removed, settings.polling(for: provider).quotaSeconds != nil
            else { return nil }
            let eligible = rows(for: provider, snapshot: snapshot, settings: settings)
            return eligible.isEmpty ? nil : QuotaMenuGroup(provider: provider, rows: eligible)
        }
    }

    public static func groups(snapshot: UsageSnapshot, settings preferences: AppSettings, now: Date) -> [QuotaMenuGroup] {
        let settings = preferences.menuBar
        guard settings.showsPlanQuota else { return [] }
        let permitted = settings.visibleProviders.map(Set.init)
        let groups = trackedGroups(snapshot: snapshot, settings: preferences).filter {
            permitted?.contains($0.provider) ?? true
        }
        let order = Dictionary(uniqueKeysWithValues: preferences.orderedMenuBarProviders.enumerated().map { ($1, $0) })
        return groups.sorted { left, right in
            guard let lhsStatus = left.preferred?.status, let rhsStatus = right.preferred?.status else { return left.id.rawValue < right.id.rawValue }
            switch settings.order {
            case .mostUsed:
                let lhs = primaryWindow(lhsStatus, now: now)?.usedPercent ?? -1
                let rhs = primaryWindow(rhsStatus, now: now)?.usedPercent ?? -1
                if lhs != rhs { return lhs > rhs }
            case .nearestReset:
                let lhs = nextReset(lhsStatus, now: now)
                let rhs = nextReset(rhsStatus, now: now)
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

    public static func statusAccounts(_ groups: [QuotaMenuGroup], showingMultiple: Bool) -> [QuotaMenuAccount] {
        guard showingMultiple else { return groups.first?.preferred.map { [$0] } ?? [] }
        return groups.flatMap { group -> [QuotaMenuAccount] in
            guard let preferred = group.preferred else { return [] }
            return [preferred] + group.rows.filter { $0.id != preferred.id }
        }
    }

    public static func primaryWindow(_ account: AccountStatus, now: Date) -> QuotaWindow? {
        let active = account.windows.filter { $0.resetsAt.map { $0 > now } ?? true }
        return (active.isEmpty ? account.windows : active).max { $0.usedPercent < $1.usedPercent }
    }

    public static func planWindow(_ account: AccountStatus, now: Date) -> QuotaWindow? {
        account.windows.first { ["plan", "monthly membership credits"].contains($0.name.lowercased()) }
            ?? primaryWindow(account, now: now)
    }

    private static func nextReset(_ account: AccountStatus, now: Date) -> Date {
        account.windows.compactMap(\.resetsAt).filter { $0 > now }.min() ?? .distantFuture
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
