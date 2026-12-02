import Foundation

public struct UsageAccountIdentity: Identifiable, Equatable, Sendable {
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

extension AccountProfiles {
    static func identities(
        registry: Registry, paths: AppPaths, environment: [String: String], codex: [CodexAccountQuota],
        quotas: [String: AccountStatus], quotaSelections: [String: String]
    ) -> [Provider: [UsageAccountIdentity]] {
        let profiles = Dictionary(grouping: registry.profiles, by: \.provider)
        let keys = registry.profiles.isEmpty ? nil : try? PlanCredentials.securedStore(paths)
        let apiKeys = (try? keys?.read("profile-api-keys.json", default: [String: String]())) ?? [:]
        let geminiKeys = (try? keys?.read("gemini.json", default: [String: String]())) ?? [:]
        let codexByID = Dictionary(codex.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var identities: [Provider: [UsageAccountIdentity]] = [:]

        for provider in supported {
            let registered = profiles[provider] ?? []
            let selected = registry.active[provider.rawValue]
            let readings = quotas[provider.rawValue]
            let measured = readings.flatMap { !$0.windows.isEmpty || $0.planName != nil ? $0 : nil }
            if ![.codex, .claude, .cursor, .antigravity].contains(provider) && registered.isEmpty {
                if measured != nil && quotaSelections[provider.rawValue] == nil {
                    identities[provider] = [.init(provider: provider, profileID: nil, isSelected: true, profileName: nil, loginName: nil)]
                }
                continue
            }

            for profile in [nil] + registered.map(Optional.some) {
                let id = profile?.id
                let matchingQuota = if provider == .codex { codexByID[id ?? "default"]?.status }
                    else { quotaSelections[provider.rawValue] == id ? measured : nil }
                let quotaConfirms = matchingQuota.map { !$0.windows.isEmpty || $0.planName != nil } ?? false
                let codexReading = provider == .codex ? codexByID[id ?? "default"] : nil
                let proof: (signedIn: Bool, name: String?, hostIdentity: String?)
                if let profile {
                    guard UUID(uuidString: profile.id) != nil else { continue }
                    let root = paths.dataDirectory.appending(path: "Account Homes/\(provider.rawValue)/\(profile.id)")
                    if profile.loginMethod == .geminiKey {
                        proof = (AccountProbe.credential(geminiKeys[profile.id]) != nil, nil, nil)
                    } else if profile.loginMethod == .apiKey && [.claude, .grok, .cursor].contains(provider) {
                        proof = (AccountProbe.credential(apiKeys[profile.id]) != nil, nil, nil)
                    } else {
                        let found = profileSignIn(profile, root: root)
                        let signedInViaCLI = profile.loginMethod == .native && [.claude, .grok, .antigravity, .devin].contains(provider)
                            && registry.signedIn?.contains(profile.id) == true
                        proof = (found.signedIn || signedInViaCLI, found.name, found.hostIdentity)
                    }
                } else {
                    proof = nativeSignIn(provider, home: paths.home, environment: environment)
                }
                guard quotaConfirms || codexReading?.authenticated == true || proof.signedIn else { continue }
                identities[provider, default: []].append(.init(
                    provider: provider, profileID: id, isSelected: selected == id, profileName: profile?.name,
                    loginName: proof.name ?? codexReading?.loginName ?? codexReading?.maskedLogin,
                    hostIdentity: proof.hostIdentity
                ))
            }
        }
        return identities
    }

    private static func profileSignIn(_ profile: AccountProfile, root: URL) -> (signedIn: Bool, name: String?, hostIdentity: String?) {
        let local: [String: String] = switch profile.provider {
        case .codex: ["CODEX_HOME": root.path]
        case .claude: ["CLAUDE_CONFIG_DIR": root.path]
        case .opencode: ["XDG_DATA_HOME": root.appending(path: "data").path]
        case .kimi: ["KIMI_CODE_HOME": root.path, "KIMI_SHARE_DIR": root.path]
        case .devin: ["DEVIN_HOME": root.path]
        default: [:]
        }
        if profile.loginMethod == .gcloud {
            return (hasSecret(accountJSON(root.appending(path: "gcloud/application_default_credentials.json")), keys: ["refresh_token"]), nil, nil)
        }
        return nativeSignIn(profile.provider, home: root, environment: local)
    }

    private static func nativeSignIn(
        _ provider: Provider, home: URL, environment: [String: String]
    ) -> (signedIn: Bool, name: String?, hostIdentity: String?) {
        let context = ScanContext(home: home, environment: environment)
        let signedIn: Bool
        switch provider {
        case .codex:
            let auth = accountJSON(context.directory(".codex", environment: "CODEX_HOME").appending(path: "auth.json"))
            signedIn = hasSecret(auth, keys: ["OPENAI_API_KEY"])
                || hasSecret(auth["tokens"] as? JSONObject ?? [:], keys: ["access_token", "refresh_token"])
                || AccountProbe.credential(environment["OPENAI_API_KEY"] ?? environment["CODEX_API_KEY"]) != nil
        case .claude:
            let directory = context.directory(".claude", environment: "CLAUDE_CONFIG_DIR")
            let oauth = accountJSON(directory.appending(path: ".credentials.json"))["claudeAiOauth"] as? JSONObject ?? [:]
            let identity = accountJSON(directory.appending(path: ".claude.json"))["oauthAccount"] as? JSONObject
                ?? accountJSON(home.appending(path: ".claude.json"))["oauthAccount"] as? JSONObject ?? [:]
            let loginName = UsageAccountIdentity.safeName(identity["displayName"]) ?? UsageAccountIdentity.safeName(identity["emailAddress"])
            let overridesAccount = ["CLAUDE_CODE_OAUTH_TOKEN", "ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN"]
                .contains { AccountProbe.credential(environment[$0]) != nil }
            signedIn = hasSecret(oauth, keys: ["accessToken", "refreshToken"])
                || (identity["accountUuid"] as? String).flatMap(UUID.init(uuidString:)) != nil
                || overridesAccount
            let identityKey = HostAccountIdentity.digest(UsageAccountIdentity.safeName(identity["emailAddress"]))
                ?? HostAccountIdentity.digest((identity["accountUuid"] as? String).flatMap(UUID.init(uuidString:))?.uuidString, namespace: "id:")
            return (signedIn, overridesAccount ? nil : loginName, overridesAccount ? nil : identityKey)
        case .cursor:
            let proof = CursorAccountLogin.visibleSignIn(home: home, environment: environment)
            return (proof.signedIn, proof.name, HostAccountIdentity.digest(proof.name))
        case .opencode:
            let directory = context.directory(".local/share", environment: "XDG_DATA_HOME")
            let auth = accountJSON(directory.appending(path: "opencode/auth.json"))
            signedIn = auth.values.contains { value in
                guard let entry = value as? JSONObject else { return false }
                return hasSecret(entry, keys: ["key", "access", "refresh"])
            }
        case .kimi:
            signedIn = CodingPlanQuotaProbe.kimiAccountCredential(home: home, environment: environment) != nil
                || ["KIMI_MODEL_API_KEY", "KIMI_CODE_API_KEY", "KIMI_API_KEY"].contains { AccountProbe.credential(environment[$0]) != nil }
        case .antigravity:
            let directory = context.directory(".gemini/antigravity-cli", environment: "ANTIGRAVITY_CLI_DIR")
            let credentials = accountJSON(directory.appending(path: "oauth_creds.json"))
            let signedIn = hasSecret(credentials, keys: ["access_token", "refresh_token"])
            let usingADC = ["1", "true"].contains(environment["AGY_ADC_AUTH"]?.lowercased() ?? "")
            let identity = signedIn && !usingADC ? googleIdentity(credentials["id_token"] as? String) : nil
            return (signedIn, identity?.name, identity?.digest)
        case .grok, .devin:
            let directory = provider == .grok
                ? context.directory(".grok", environment: "GROK_HOME")
                : context.directory(".devin", environment: "DEVIN_HOME")
            signedIn = hasSecret(accountJSON(directory.appending(path: "auth.json")), keys: ["access_token", "accessToken", "apiKey", "refresh_token"])
        default:
            return (false, nil, nil)
        }
        return (signedIn, nil, nil)
    }

    static func googleIdentity(_ token: String?) -> (name: String?, digest: String)? {
        guard let token, token.utf8.count <= 24_000 else { return nil }
        let parts = token.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3, !parts[0].isEmpty, !parts[2].isEmpty else { return nil }
        var payload = parts[1].replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        payload += String(repeating: "=", count: (4 - payload.utf8.count % 4) % 4)
        guard let data = Data(base64Encoded: payload), let claims = try? JSONFields.object(data),
              let issuer = claims["iss"] as? String, ["accounts.google.com", "https://accounts.google.com"].contains(issuer),
              let subject = claims["sub"] as? String, subject.range(of: #"^[A-Za-z0-9_.:-]{1,128}$"#, options: .regularExpression) != nil,
              let digest = HostAccountIdentity.digest(subject, namespace: "id:") else { return nil }
        let name = claims["email_verified"] as? Bool == true ? UsageAccountIdentity.safeName(claims["email"]) : nil
        return (name, HostAccountIdentity.digest(name) ?? digest)
    }

    private static func accountJSON(_ file: URL) -> JSONObject {
        guard let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= 1_000_000,
              let data = try? Data(contentsOf: file), data.count <= 1_000_000
        else { return [:] }
        return (try? JSONFields.object(data)) ?? [:]
    }

    private static func hasSecret(_ value: JSONObject, keys: [String]) -> Bool {
        keys.contains { AccountProbe.credential(value[$0] as? String) != nil }
    }
}
