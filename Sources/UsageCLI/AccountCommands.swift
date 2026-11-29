import Darwin
import Foundation
import UsageCore

struct AccountCommands {
    let engine: UsageEngine
    let language: AppLanguage

    func accounts(_ arguments: [String]) async throws -> Int32? {
        guard arguments.count >= 2 else { throw invalidUsage("account") }
        let action = arguments[0]
        let provider = try parseProvider(arguments[1], allowSystemQuota: action == "alias")
        let arguments = Array(arguments.dropFirst(2))
        switch action {
        case "quotas":
            guard provider == .codex, Set(arguments).isSubset(of: ["--cached", "--json"]) else { throw invalidUsage("account") }
            let snapshot = if arguments.contains("--cached") { try await engine.load() }
            else { try await engine.tick(force: true, provider: .codex, fetch: .quota, checkPricing: false) }
            if arguments.contains("--json") {
                struct AccountReading: Encodable {
                    let id: String
                    let label: String
                    let status: AccountStatus
                    let availableCredits: Int64?
                    let ordinaryUsageAllowed: Bool?
                    let isSelected: Bool
                }
                let preference = snapshot.settings.menuBar.quotaWindowPreference
                try json(snapshot.codexAccounts.map { row in
                    AccountReading(id: row.id, label: row.label, status: row.status.prioritizingQuotaWindows(preference),
                                   availableCredits: row.availableCredits,
                                   ordinaryUsageAllowed: row.ordinaryUsageAllowed, isSelected: row.isSelected)
                })
            } else {
                for account in snapshot.codexAccounts {
                    let credits = account.availableCredits.map { $0.formatted(.number.locale(language.locale)) } ?? "—"
                    print([account.label, account.status.planName, language.text("Reset credits", "重置额度") + " " + credits]
                        .compactMap { $0 }.joined(separator: " · "))
                    for window in QuotaMenuData.orderedWindows(account.status, now: Date(), preference: snapshot.settings.menuBar.quotaWindowPreference) {
                        let remaining = (window.remainingPercent / 100).formatted(.percent.precision(.fractionLength(0...1)).locale(language.locale))
                        let reset = window.resetsAt.map { " · " + $0.ISO8601Format() } ?? ""
                        print("  \(language.quotaTitle(window.name)) · \(remaining) \(language.text("remaining", "剩余"))" + reset)
                    }
                    if let note = account.status.message { print("  " + language.accountNote(note)) }
                }
            }
        case "alias":
            guard arguments.count == 2 else { throw invalidUsage("account") }
            let id = arguments[0] == "default" ? nil : try profileID(arguments[0], provider)
            let alias: String? = arguments[1] == "-" ? nil : arguments[1]
            _ = try await engine.updateSettings { try $0.setQuotaAccountAlias(alias, for: provider, profileID: id) }
            print(language.text("Account label saved.", "账户标签已保存。"))
        case "reset":
            guard provider == .codex, arguments.count == 1 else { throw invalidUsage("account") }
            guard isatty(STDIN_FILENO) == 1, isatty(STDERR_FILENO) == 1 else {
                throw UsageError.operation(language.text("Reset requires two confirmations in an interactive terminal.",
                                                         "重置需要在交互式终端中确认两次。"))
            }
            let id = arguments[0] == "default" ? nil : try profileID(arguments[0], provider)
            let review = try await engine.prepareCodexReset(profileID: id)
            let account = review.account.label
            let available = review.account.availableCredits?.formatted(.number.locale(language.locale)) ?? "—"
            guard confirm(language.text("Review \(account) with \(available) reset credits. Type yes to continue.",
                                        "请确认账户 \(account)，可用重置额度 \(available)。输入 yes 继续。")) else {
                await engine.cancelCodexReset(reviewID: review.id)
                return nil
            }
            try await engine.confirmCodexReset(reviewID: review.id)
            guard confirm(language.text("Use one reset credit for \(account) now? Type yes to redeem.",
                                        "现在为 \(account) 使用一份重置额度？输入 yes 确认使用。")) else {
                await engine.cancelCodexReset(reviewID: review.id)
                return nil
            }
            print(try await engine.redeemCodexReset(reviewID: review.id).text(language))
        case "list":
            guard arguments.isEmpty || arguments == ["--json"] else { throw invalidUsage("account") }
            let entries = try AccountProfiles.list(provider)
            let active = try AccountProfiles.activeID(provider)
            if arguments == ["--json"] {
                struct Report: Encodable {
                    let active: String?
                    let profiles: [AccountProfile]
                }
                try json(Report(active: active, profiles: entries))
            } else {
                print(language.text("System default", "系统默认") + (active == nil ? language.text(" · Active", " · 当前") : ""))
                for profile in entries {
                    print(profile.name + " · " + profile.id + " · " + profile.loginMethod.rawValue
                        + (active == profile.id ? language.text(" · Active", " · 当前") : ""))
                }
            }
        case "add":
            guard let name = arguments.first else { throw invalidUsage("account") }
            var method: AccountLoginMethod?
            var login = false
            var flags = arguments.dropFirst().makeIterator()
            while let flag = flags.next() {
                if flag == "--login" { login = true }
                else if flag == "--method", let value = flags.next(),
                        let parsed = AccountLoginMethod(rawValue: value == "api-key" ? "apiKey" : value) {
                    method = parsed
                } else {
                    throw invalidUsage("account")
                }
            }
            let profile = try AccountProfiles.add(provider, name: name, method: method)
            print(profile.id)
            if login { return try AccountProfiles.login(provider: provider, id: profile.id, language: language) }
        case "login":
            guard arguments.count == 1 else { throw invalidUsage("account") }
            return try AccountProfiles.login(provider: provider, id: profileID(arguments[0], provider), language: language)
        case "use", "remove":
            guard arguments.count == 1 else { throw invalidUsage("account") }
            if action == "remove" {
                try AccountProfiles.remove(profileID(arguments[0], provider), provider: provider)
            } else {
                let id = arguments[0] == "default" ? nil : try profileID(arguments[0], provider)
                try AccountProfiles.select(id, provider: provider)
            }
            print(language.text("Account settings saved.", "账户设置已保存。"))
        case "run":
            let forwarded = arguments.first == "--" ? Array(arguments.dropFirst()) : arguments
            return try AccountProfiles.runSelected(provider: provider, arguments: forwarded)
        default:
            throw invalidUsage("account")
        }
        return nil
    }

    func plans(_ arguments: [String]) async throws {
        guard arguments.count >= 2, let kind = PlanKind(rawValue: arguments[1]) else { throw invalidUsage("plan") }
        let action = arguments[0]
        let flags = Array(arguments.dropFirst(2))
        switch action {
        case "status", "check":
            guard flags.isEmpty || flags == ["--json"] else { throw invalidUsage("plan") }
            if action == "check" {
                let snapshot = try await engine.tick(force: true, provider: kind.provider, fetch: .quota)
                if let status = snapshot.accounts.first(where: { $0.provider == kind.provider }) {
                    let account = status.prioritizingQuotaWindows(snapshot.settings.menuBar.quotaWindowPreference)
                    if flags == ["--json"] { try json(account) }
                    else {
                        print(kind.name)
                        for window in account.windows {
                            let reset = window.resetsAt.map { " · " + $0.ISO8601Format() } ?? ""
                            print("  \(language.quotaTitle(window.name)) · \(window.usedPercent.formatted())% \(language.text("used", "已用"))" + reset)
                        }
                        if let message = account.message { print(language.accountNote(message)) }
                    }
                }
                return
            }
            let saved = try PlanCredentials.status(kind)
            if flags == ["--json"] { try json(saved) }
            else {
                print(kind.name)
                print(language.text("Quota authentication", "配额认证方式") + " · " + (saved.options.authentication ?? .automatic).rawValue)
                print(language.text("Saved API key", "API 密钥已保存") + " · " + status(saved.hasAPIKey))
                print(language.text("Saved cookie", "会话 Cookie 已保存") + " · " + status(saved.hasCookie))
                for (label, value) in [("Region", saved.options.region), ("Workspace", saved.options.workspace),
                                       ("Group", saved.options.group), ("Model", saved.options.model)] {
                    if let value { print(label + " · " + value) }
                }
            }
        case "configure":
            var options = try PlanCredentials.status(kind).options
            var enterKey = false
            var enterCookie = false
            var clearKey = false
            var clearCookie = false
            var flags = flags.makeIterator()
            while let flag = flags.next() {
                switch flag {
                case "--key": enterKey = true
                case "--cookie": enterCookie = true
                case "--clear-key": clearKey = true
                case "--clear-cookie": clearCookie = true
                case "--auth":
                    guard let value = flags.next(),
                          let mode = PlanAuthentication(rawValue: value == "api-key" ? "apiKey" : value) else {
                        throw invalidUsage("plan")
                    }
                    options.authentication = mode == .automatic ? nil : mode
                case "--region", "--workspace", "--group", "--model":
                    guard let value = flags.next() else { throw invalidUsage("plan") }
                    let selected = value == "-" ? nil : value
                    switch flag {
                    case "--region": options.region = selected
                    case "--workspace": options.workspace = selected
                    case "--group": options.group = selected
                    default: options.model = selected
                    }
                default:
                    throw invalidUsage("plan")
                }
            }
            let apiKey = enterKey ? try AccountProfiles.readSecret(language.text("API key: ", "API 密钥：")) : nil
            let cookie = enterCookie ? try AccountProfiles.readSecret(language.text("Session cookie: ", "会话 Cookie：")) : nil
            try PlanCredentials.save(kind, options: options, apiKey: apiKey, cookie: cookie,
                                     clearKey: clearKey, clearCookie: clearCookie)
            print(language.text("Plan settings saved.", "套餐设置已保存。"))
        default:
            throw invalidUsage("plan")
        }
    }

    private func parseProvider(_ value: String, allowSystemQuota: Bool = false) throws -> Provider {
        let text = value.lowercased()
        if text == "claude-code" || text == "claudecode" { return .claude }
        guard let provider = Provider(rawValue: text),
              AccountProfiles.supported.contains(provider) || (allowSystemQuota && SourceCatalog.quotaProviders.contains(provider)) else {
            throw UsageError.invalidData(language.text("This provider has no managed account profiles.", "该提供商没有可管理的账户。"))
        }
        return provider
    }

    private func profileID(_ value: String, _ provider: Provider) throws -> String {
        let profiles = try AccountProfiles.list(provider)
        guard let profile = profiles.first(where: { $0.id == value || $0.name.caseInsensitiveCompare(value) == .orderedSame }) else {
            throw UsageError.invalidData(language.text("This account profile was not found.", "未找到该账户。"))
        }
        return profile.id
    }

    private func status(_ value: Bool) -> String { value ? language.text("Yes", "是") : language.text("No", "否") }

    private func confirm(_ prompt: String) -> Bool {
        FileHandle.standardError.write(Data((prompt + " ").utf8))
        return readLine()?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "yes"
    }

    private func json(_ value: some Encodable) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        FileHandle.standardOutput.write(try encoder.encode(value))
        FileHandle.standardOutput.write(Data([10]))
    }

    private func invalidUsage(_ command: String) -> UsageError {
        .invalidData(language.text("Run token-usage help \(command).", "请运行 token-usage help \(command)。"))
    }
}
