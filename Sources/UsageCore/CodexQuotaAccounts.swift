import Foundation

public struct CodexAccountQuota: Codable, Equatable, Identifiable, Sendable {
    public let profileID: String?
    public let label: String
    public let status: AccountStatus
    public let availableCredits: Int64?
    public let resetCredits: [CodexResetCreditDetail]?
    public let ordinaryUsageAllowed: Bool?
    public let isSelected: Bool
    let maskedLogin: String?
    let accountFingerprint: String?
    let profileName: String?
    let authenticated: Bool?
    let loginName: String?
    let hostIdentityKey: String?

    public var id: String { profileID ?? "default" }
    public var canRedeem: Bool { accountFingerprint != nil && (availableCredits ?? 0) > 0 }
    public var nextCreditExpiry: Date? { resetCredits?.compactMap(\.expiresAt).min() }

    init(profileID: String?, label: String, status: AccountStatus, availableCredits: Int64? = nil, resetCredits: [CodexResetCreditDetail]? = nil,
         ordinaryUsageAllowed: Bool? = nil, isSelected: Bool, maskedLogin: String? = nil, accountFingerprint: String? = nil,
         profileName: String? = nil, authenticated: Bool? = nil, loginName: String? = nil, hostIdentityKey: String? = nil) {
        self.profileID = profileID
        self.label = label
        self.status = status
        self.availableCredits = availableCredits
        self.resetCredits = resetCredits
        self.ordinaryUsageAllowed = ordinaryUsageAllowed
        self.isSelected = isSelected
        self.maskedLogin = maskedLogin
        self.accountFingerprint = accountFingerprint
        self.profileName = profileName
        self.authenticated = authenticated
        self.loginName = loginName
        self.hostIdentityKey = hostIdentityKey
    }

    func displayed(settings: AppSettings, profile: AccountProfile?, selected: String?) -> Self {
        Self(profileID: profileID, label: settings.codexAccountAlias(profileID: profileID) ?? profile?.name ?? maskedLogin ?? "System default",
             status: status, availableCredits: availableCredits, resetCredits: resetCredits, ordinaryUsageAllowed: ordinaryUsageAllowed,
             isSelected: selected == profileID, maskedLogin: maskedLogin, accountFingerprint: accountFingerprint,
             profileName: profile?.name, authenticated: authenticated, loginName: loginName, hostIdentityKey: hostIdentityKey)
    }
}

public struct CodexResetCreditDetail: Codable, Equatable, Sendable {
    public let title: String?
    public let grantedAt: Date?
    public let expiresAt: Date?
    public let expiryReported: Bool
}

public struct CodexResetReview: Sendable {
    public let id: UUID
    public let account: CodexAccountQuota
    public let expiresAt: Date
}

public enum CodexResetOutcome: String, Codable, Sendable {
    case reset, nothingToReset, noCredit, alreadyRedeemed

    public func text(_ language: AppLanguage) -> String {
        switch self {
        case .reset: language.text("A reset credit was used and eligible limits were reset.", "已使用一份重置额度，符合条件的配额已重置。")
        case .nothingToReset: language.text("Codex reported no eligible quota window to reset.", "Codex 未报告可重置的配额周期。")
        case .noCredit: language.text("Codex reported no available reset credit.", "Codex 未报告可用的重置额度。")
        case .alreadyRedeemed: language.text("Codex already completed this reset attempt.", "Codex 已完成此重置操作。")
        }
    }
}

struct PendingCodexReset: Sendable {
    let review: CodexResetReview
    let session: RustResetSession
    var confirmed = false

    var expiresAt: Date { review.expiresAt }
}

public extension AppSettings {
    func codexAccountAlias(profileID: String?) -> String? {
        codexAccountAliases?[profileID ?? "default"]
    }

    mutating func setCodexAccountAlias(_ alias: String?, profileID: String?) throws {
        guard profileID.map({ UUID(uuidString: $0) != nil }) != false else {
            throw UsageError.invalidData("Select a Codex account profile.")
        }
        let value = alias?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        if let value, value.count > 80 || value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) {
            throw UsageError.invalidData("Enter a Codex account alias up to 80 characters.")
        }
        var aliases = codexAccountAliases ?? [:]
        aliases[profileID ?? "default"] = value
        codexAccountAliases = aliases.isEmpty ? nil : aliases
    }

    mutating func mergeCodexAliasChanges(from previous: AppSettings, to next: AppSettings) {
        let before = previous.codexAccountAliases ?? [:]
        let after = next.codexAccountAliases ?? [:]
        var aliases = codexAccountAliases ?? [:]
        for key in Set(before.keys).union(after.keys) where before[key] != after[key] { aliases[key] = after[key] }
        codexAccountAliases = aliases.isEmpty ? nil : aliases
    }
}
