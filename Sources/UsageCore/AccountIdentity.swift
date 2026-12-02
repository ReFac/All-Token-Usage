import Foundation

public struct UsageAccountIdentity: Decodable, Identifiable, Equatable, Sendable {
    public let provider: Provider
    public let profileID: String?
    public let isSelected: Bool
    let profileName: String?
    let loginName: String?
    var hostIdentity: String? = nil

    public var id: String { profileID ?? "default" }

    public func name(settings: AppSettings, language: AppLanguage) -> String {
        settings.quotaAccountAlias(for: provider, profileID: profileID)
            ?? profileName ?? loginName ?? language.text("System default", "系统默认")
    }

    static func safeName(_ value: Any?) -> String? {
        guard let value = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty,
              value.count <= 160, !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
        else { return nil }
        return value
    }
}

public extension UsageSnapshot {
    func showsAccountNames(for provider: Provider) -> Bool {
        (accountIdentities[provider]?.count ?? 0) > 1
    }

    func accountIdentity(for provider: Provider, profileID: String?) -> UsageAccountIdentity? {
        accountIdentities[provider]?.first { $0.profileID == profileID }
    }

    func accountTitle(for provider: Provider, profileID: String?, settings: AppSettings, language: AppLanguage) -> String {
        guard showsAccountNames(for: provider), let account = accountIdentity(for: provider, profileID: profileID) else {
            return provider.name
        }
        return account.name(settings: settings, language: language)
    }
}

/// Local-only projection. Host metadata is sanitized independently by the Rust worker.
struct NativeAccountView: Decodable {
    let registry: AccountProfiles.Registry
    let identities: [UsageAccountIdentity]
    let accounts: [AccountStatus]
    let codexAccounts: [CodexAccountQuota]

    static func read(paths: AppPaths, environment: [String: String]) throws -> Self {
        var env = environment
        env["HOME"] = paths.home.path
        env["CFFIXED_USER_HOME"] = paths.home.path
        guard let data = RustCollector.run(["__native-accounts"], dataDirectory: paths.dataDirectory, processEnvironment: env) else {
            throw UsageError.operation("Could not load the local account information.")
        }
        return try JSONDecoder().decode(Self.self, from: data)
    }
}
