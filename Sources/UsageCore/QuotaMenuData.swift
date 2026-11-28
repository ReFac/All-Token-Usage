import Foundation

public struct QuotaMenuAccount: Identifiable, Sendable {
    public let status: AccountStatus
    public var codex: CodexAccountQuota?
    public var label: String?

    public var id: String { status.provider.rawValue + ":" + (codex?.id ?? "") }
}

public struct QuotaMenuGroup: Identifiable, Sendable {
    public let provider: Provider
    public let rows: [QuotaMenuAccount]

    public var id: Provider { provider }
    public var preferred: QuotaMenuAccount? { rows.first { $0.codex?.isSelected == true } ?? rows.first }
}

public enum QuotaMenuData {
    public static func groups(snapshot: UsageSnapshot, settings preferences: AppSettings, now: Date) -> [QuotaMenuGroup] {
        let settings = preferences.menuBar
        guard settings.showsPlanQuota else { return [] }
        let permitted = settings.visibleProviders.map(Set.init)
        let codex = snapshot.codexAccounts
        let candidates = snapshot.accounts.filter { codex.isEmpty || $0.provider != .codex }
        let tracked = preferences.trackedQuotaAccounts(in: candidates).filter {
            permitted?.contains($0.provider) ?? true
        }
        let order = Dictionary(uniqueKeysWithValues: preferences.orderedMenuBarProviders.enumerated().map { ($1, $0) })
        var groups = tracked.filter { $0.provider != .codex }.map { account in
            let profile = snapshot.activeAccountProfiles[account.provider]
            let label = preferences.quotaAccountAlias(for: account.provider, profileID: profile?.id) ?? profile?.name
            return QuotaMenuGroup(provider: account.provider, rows: [QuotaMenuAccount(status: account, label: label)])
        }
        if permitted?.contains(.codex) ?? true {
            let rows: [QuotaMenuAccount]
            if codex.isEmpty {
                rows = tracked.filter { $0.provider == .codex }.map {
                    QuotaMenuAccount(status: $0, label: preferences.codexAccountAlias(profileID: nil))
                }
            } else if preferences.sourcePreference(for: .codex).mode != .removed,
                      preferences.polling(for: .codex).quotaSeconds != nil {
                rows = codex.filter { !$0.status.windows.isEmpty }.map { account in
                    let name = preferences.codexAccountAlias(profileID: account.profileID) ?? account.profileName ?? account.maskedLogin
                    return QuotaMenuAccount(status: account.status, codex: account, label: name)
                }
            } else {
                rows = []
            }
            if !rows.isEmpty { groups.append(QuotaMenuGroup(provider: .codex, rows: rows)) }
        }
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
