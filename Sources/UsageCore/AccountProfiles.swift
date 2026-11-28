import Darwin
import Foundation

public enum AccountLoginMethod: String, CaseIterable, Codable, Sendable, Identifiable {
    case native, apiKey, geminiKey, gcloud
    public var id: String { rawValue }
}

public struct AccountProfile: Codable, Equatable, Sendable, Identifiable {
    public let id: String
    public let name: String
    public let provider: Provider
    public let loginMethod: AccountLoginMethod
}

public enum AccountProfiles {
    public static let supported = Provider.allCases.filter { !methods(for: $0).isEmpty }
    static let authenticationEnvironment = "TOKEN_USAGE_PROFILE_AUTHENTICATION"

    public static func methods(for provider: Provider) -> [AccountLoginMethod] {
        switch provider {
        case .codex, .claude, .grok, .opencode, .kimi: [.native, .apiKey]
        case .cursor: [.apiKey]
        case .antigravity: [.native, .geminiKey, .gcloud]
        case .devin: [.native]
        default: []
        }
    }

    struct Registry: Codable, Equatable {
        var profiles: [AccountProfile] = []
        var active: [String: String] = [:]
        var signedIn: Set<String>?

        var activeProfiles: [Provider: AccountProfile] {
            Dictionary(profiles.compactMap { profile in
                active[profile.provider.rawValue] == profile.id ? (profile.provider, profile) : nil
            }, uniquingKeysWith: { first, _ in first })
        }
    }

    public static func list(_ provider: Provider, paths: AppPaths = AppPaths()) throws -> [AccountProfile] {
        try read(paths).profiles.filter { $0.provider == provider }
    }

    public static func activeID(_ provider: Provider, paths: AppPaths = AppPaths()) throws -> String? {
        try read(paths).active[provider.rawValue]
    }

    public static func add(
        _ provider: Provider, name: String, method: AccountLoginMethod? = nil, paths: AppPaths = AppPaths()
    ) throws -> AccountProfile {
        let offered = methods(for: provider)
        guard let method = method ?? offered.first, offered.contains(method) else {
            throw UsageError.invalidData("This provider does not support the selected sign-in method.")
        }
        let label = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !label.isEmpty, label.count <= 80,
              !label.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            throw UsageError.invalidData("Choose a supported provider and enter an account name of up to 80 characters.")
        }
        let profile = AccountProfile(
            id: UUID().uuidString.lowercased(), name: label, provider: provider, loginMethod: method
        )
        _ = try DiskStore(paths: paths).mutate("accounts.json", default: Registry()) { registry in
            guard !registry.profiles.contains(where: {
                $0.provider == provider && $0.name.localizedCaseInsensitiveCompare(label) == .orderedSame
            }) else {
                throw UsageError.invalidData("An account with this name already exists.")
            }
            let root = try profileDirectory(profile, paths: paths)
            if provider == .codex {
                try Data("cli_auth_credentials_store = \"file\"\n".utf8).write(
                    to: root.appending(path: "config.toml"), options: .withoutOverwriting
                )
            }
            registry.profiles.append(profile)
        }
        return profile
    }

    public static func select(_ id: String?, provider: Provider, paths: AppPaths = AppPaths()) throws {
        guard supported.contains(provider) else { throw UsageError.invalidData("This provider uses its system account.") }
        _ = try DiskStore(paths: paths).mutate("accounts.json", default: Registry()) { registry in
            if let id, !registry.profiles.contains(where: { $0.id == id && $0.provider == provider }) {
                throw UsageError.invalidData("This account profile was not found.")
            }
            registry.active[provider.rawValue] = id
        }
    }

    public static func remove(_ id: String, provider: Provider, paths: AppPaths = AppPaths()) throws {
        _ = try DiskStore(paths: paths).mutate("accounts.json", default: Registry()) { registry in
            guard registry.profiles.contains(where: { $0.id == id && $0.provider == provider }) else {
                throw UsageError.invalidData("This account profile was not found.")
            }
            registry.profiles.removeAll { $0.id == id && $0.provider == provider }
            registry.signedIn?.remove(id)
            if registry.active[provider.rawValue] == id { registry.active[provider.rawValue] = nil }
        }
    }

    public static func loginCommand(_ profile: AccountProfile, paths: AppPaths = AppPaths()) throws -> String {
        let registered = try requiredProfile(profile.id, provider: profile.provider, paths: paths)
        guard UUID(uuidString: registered.id) != nil else { throw UsageError.invalidData("Invalid account profile identifier.") }
        return "\(shellQuote(paths.terminalExecutable.path)) account login \(registered.provider.rawValue) \(shellQuote(registered.id))"
    }

    public static func makeLoginScript(_ profile: AccountProfile, paths: AppPaths = AppPaths()) throws -> URL {
        try makeTerminalScript(command: loginCommand(profile, paths: paths), title: "Sign in", paths: paths)
    }

    public static func makeLaunchScript(_ provider: Provider, paths: AppPaths = AppPaths()) throws -> URL {
        guard supported.contains(provider) else { throw UsageError.invalidData("This provider uses its system account.") }
        let command = "\(shellQuote(paths.terminalExecutable.path)) account run \(provider.rawValue)"
        return try makeTerminalScript(command: command, title: "Open " + provider.name, paths: paths)
    }

    private static func makeTerminalScript(command: String, title: String, paths: AppPaths) throws -> URL {
        guard FileManager.default.isExecutableFile(atPath: paths.terminalExecutable.path) else {
            throw UsageError.operation("Install the Terminal command before opening the account sign-in.")
        }
        let directory = paths.dataDirectory.appending(path: "Login Commands", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
        )
        let script = directory.appending(path: title + " " + UUID().uuidString + ".command")
        let body = "#!/bin/sh\ntrap '/bin/rm -f -- \"$0\"' EXIT\n" + command + "\n"
        try Data(body.utf8).write(to: script, options: .withoutOverwriting)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        return script
    }

    public static func login(
        provider: Provider, id: String, paths: AppPaths = AppPaths(), language: AppLanguage = .english
    ) throws -> Int32 {
        let profile = try requiredProfile(id, provider: provider, paths: paths)
        if profile.loginMethod == .geminiKey {
            let entered = try readSecret(language.text("Gemini API key", "Gemini API 密钥") + ": ")
            let value = try PlanCredentials.validateSecret(entered)
            _ = try PlanCredentials.securedStore(paths).mutate("gemini.json", default: [String: String]()) {
                $0[profile.id] = value
            }
            try select(profile.id, provider: provider, paths: paths)
            return 0
        }
        if keyVariable(for: profile) != nil {
            let entered = try readSecret(language.text("API key", "API 密钥") + ": ")
            let key = try PlanCredentials.validateSecret(entered)
            _ = try PlanCredentials.securedStore(paths).mutate("profile-api-keys.json", default: [String: String]()) {
                $0[profile.id] = key
            }
            try selectAfterLogin(profile, paths: paths)
            return 0
        }

        let base = ProcessInfo.processInfo.environment
        let environment = try environment(for: profile, paths: paths, base: base)
        let executable: URL
        let arguments: [String]
        var input: Data?
        if profile.loginMethod == .gcloud {
            guard let value = findCommand("gcloud", paths: paths, environment: base) else {
                throw UsageError.operation("Install Google Cloud CLI to create Application Default Credentials.")
            }
            executable = value
            arguments = ["auth", "application-default", "login"]
        } else {
            guard let value = AccountProbe.findExecutable(provider, home: paths.home, environment: base) else {
                throw UsageError.operation("Install the provider CLI before signing in.")
            }
            executable = value
            switch (provider, profile.loginMethod) {
            case (.codex, .apiKey):
                let entered = try readSecret(language.text("OpenAI API key", "OpenAI API 密钥") + ": ")
                input = Data((try PlanCredentials.validateSecret(entered) + "\n").utf8)
                arguments = ["login", "--with-api-key"]
            case (.codex, _), (.grok, _), (.kimi, .native): arguments = ["login"]
            case (.kimi, .apiKey):
                print(language.text("In Kimi, enter /login and choose Kimi Platform API key.",
                                    "请在 Kimi 中输入 /login 并选择 Kimi 开放平台 API 密钥。"))
                arguments = []
            case (.opencode, _):
                print(profile.loginMethod == .apiKey
                    ? language.text("Choose your provider and its API key option.", "请选择服务商及其 API 密钥选项。")
                    : language.text("Choose your provider and its account sign-in option.", "请选择服务商及其账户登录选项。"))
                arguments = ["auth", "login"]
            case (.claude, _), (.devin, _): arguments = ["auth", "login"]
            case (.antigravity, _): arguments = ["acp", "--login"]
            default: throw UsageError.invalidData("This provider does not support the selected sign-in method.")
            }
        }
        let exit = try run(executable, arguments: arguments, environment: environment, input: input)
        if exit == 0 {
            if profile.loginMethod == .native && [.claude, .grok, .antigravity, .devin].contains(provider) {
                try recordSignIn(profile, paths: paths)
            }
            try selectAfterLogin(profile, paths: paths)
        }
        return exit
    }

    private static func recordSignIn(_ profile: AccountProfile, paths: AppPaths) throws {
        _ = try DiskStore(paths: paths).mutate("accounts.json", default: Registry()) { registry in
            guard registry.profiles.contains(profile) else { return }
            var signedIn = registry.signedIn ?? []
            signedIn.insert(profile.id)
            registry.signedIn = signedIn
        }
    }

    private static func selectAfterLogin(_ profile: AccountProfile, paths: AppPaths) throws {
        let preferences = try DiskStore(paths: paths).read("settings.json", default: AppSettings())
        if profile.provider != .claude || preferences.claudeSwitchPreference == .nextLaunch {
            try select(profile.id, provider: profile.provider, paths: paths)
        }
    }

    public static func runSelected(
        provider: Provider, arguments: [String], paths: AppPaths = AppPaths()
    ) throws -> Int32 {
        let base = ProcessInfo.processInfo.environment
        guard supported.contains(provider),
              let executable = AccountProbe.findExecutable(provider, home: paths.home, environment: base) else {
            throw UsageError.operation("The provider CLI is unavailable for account-aware launch.")
        }
        guard let profile = try selectedProfile(for: provider, paths: paths) else {
            return try run(executable, arguments: arguments, environment: base)
        }
        let environment = try environment(for: profile, paths: paths, base: base)
        if let variable = keyVariable(for: profile), environment[variable] == nil {
            throw UsageError.operation("Sign in to this profile to save its API key before launching the CLI.")
        }
        return try run(executable, arguments: arguments, environment: environment)
    }

    static func selectedEnvironment(for provider: Provider, paths: AppPaths, base: [String: String]) throws -> [String: String] {
        guard let profile = try selectedProfile(for: provider, paths: paths) else { return base }
        return try environment(for: profile, paths: paths, base: base)
    }

    static func selectedProfile(for provider: Provider, paths: AppPaths) throws -> AccountProfile? {
        let registry = try read(paths)
        guard let id = registry.active[provider.rawValue] else { return nil }
        return registry.profiles.first { $0.id == id && $0.provider == provider }
    }

    static func environment(for profile: AccountProfile, paths: AppPaths, base: [String: String]) throws -> [String: String] {
        let root = try profileDirectory(profile, paths: paths)
        var result = base
        result[authenticationEnvironment] = profile.loginMethod.rawValue
        switch profile.provider {
        case .codex:
            result["CODEX_HOME"] = root.path
            result.removeValue(forKey: "OPENAI_API_KEY")
            result.removeValue(forKey: "CODEX_API_KEY")
        case .claude:
            result["CLAUDE_CONFIG_DIR"] = root.path
            for key in ["ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN", "CLAUDE_CODE_OAUTH_TOKEN",
                        "CLAUDE_CODE_USE_BEDROCK", "CLAUDE_CODE_USE_VERTEX", "CLAUDE_CODE_USE_FOUNDRY"] {
                result.removeValue(forKey: key)
            }
        case .grok:
            result["HOME"] = root.path
            result["CFFIXED_USER_HOME"] = root.path
            result["GROK_HOME"] = root.appending(path: ".grok").path
            result["XDG_CONFIG_HOME"] = root.appending(path: "config").path
            result["XDG_DATA_HOME"] = root.appending(path: "data").path
            result.removeValue(forKey: "XAI_API_KEY")
        case .cursor:
            result["HOME"] = root.path
            result["CFFIXED_USER_HOME"] = root.path
            result["CURSOR_CONFIG_DIR"] = root.appending(path: ".cursor").path
            result.removeValue(forKey: "CURSOR_API_KEY")
        case .kimi:
            result["KIMI_CODE_HOME"] = root.path
            result["KIMI_SHARE_DIR"] = root.path
            for key in ["KIMI_MODEL_API_KEY", "KIMI_MODEL_NAME", "KIMI_MODEL_BASE_URL"] {
                result.removeValue(forKey: key)
            }
        case .opencode:
            for (variable, folder) in [("XDG_DATA_HOME", "data"), ("XDG_CONFIG_HOME", "config"),
                                       ("XDG_STATE_HOME", "state"), ("XDG_CACHE_HOME", "cache")] {
                result[variable] = root.appending(path: folder).path
            }
            result.removeValue(forKey: "OPENCODE_DB")
        case .antigravity:
            result["HOME"] = root.path
            result["CFFIXED_USER_HOME"] = root.path
            result["ANTIGRAVITY_CLI_DIR"] = root.appending(path: ".gemini/antigravity-cli").path
            for key in ["GEMINI_API_KEY", "GOOGLE_API_KEY", "GOOGLE_APPLICATION_CREDENTIALS",
                        "AGY_ADC_AUTH", "AGY_ACCOUNT", "GOOGLE_GENAI_USE_VERTEXAI"] {
                result.removeValue(forKey: key)
            }
            try prepareAntigravity(profile, root: root, paths: paths, environment: &result)
        case .devin:
            result["HOME"] = root.path
            result["CFFIXED_USER_HOME"] = root.path
            result["DEVIN_HOME"] = root.path
            result["XDG_CONFIG_HOME"] = root.appending(path: "config").path
            result["XDG_DATA_HOME"] = root.appending(path: "data").path
            result.removeValue(forKey: "DEVIN_API_KEY")
        default: break
        }
        if let variable = keyVariable(for: profile) {
            let keys = try PlanCredentials.securedStore(paths).read("profile-api-keys.json", default: [String: String]())
            result[variable] = keys[profile.id]
        }
        return result
    }

    private static func keyVariable(for profile: AccountProfile) -> String? {
        guard profile.loginMethod == .apiKey else { return nil }
        switch profile.provider {
        case .claude: return "ANTHROPIC_API_KEY"
        case .grok: return "XAI_API_KEY"
        case .cursor: return "CURSOR_API_KEY"
        default: return nil
        }
    }

    private static func prepareAntigravity(
        _ profile: AccountProfile, root: URL, paths: AppPaths, environment: inout [String: String]
    ) throws {
        switch profile.loginMethod {
        case .native, .apiKey:
            // Use agy's terminal OAuth flow and its private, profile-local credential file.
            environment["SSH_CONNECTION"] = environment["SSH_CONNECTION"] ?? "127.0.0.1 1 127.0.0.1 1"
        case .geminiKey:
            let directory = root.appending(path: ".gemini/antigravity-cli", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
            )
            let settings = directory.appending(path: "settings.json")
            var config = FileManager.default.fileExists(atPath: settings.path)
                ? try JSONFields.object(Data(contentsOf: settings)) : [:]
            if config["modelProvider"] as? String != "gemini" {
                config["modelProvider"] = "gemini"
                try JSONSerialization.data(withJSONObject: config, options: [.sortedKeys]).write(to: settings, options: .atomic)
            }
            let store = try PlanCredentials.securedStore(paths)
            let keys = try store.read("gemini.json", default: [String: String]())
            environment["GEMINI_API_KEY"] = keys[profile.id]
        case .gcloud:
            let directory = root.appending(path: "gcloud", directoryHint: .isDirectory)
            environment["CLOUDSDK_CONFIG"] = directory.path
            environment["AGY_ADC_AUTH"] = "true"
            environment["GOOGLE_APPLICATION_CREDENTIALS"] = directory.appending(path: "application_default_credentials.json").path
        }
    }

    private static func profileDirectory(_ profile: AccountProfile, paths: AppPaths) throws -> URL {
        guard UUID(uuidString: profile.id) != nil else {
            throw UsageError.invalidData("Invalid account profile identifier.")
        }
        let parent = paths.dataDirectory.appending(path: "Account Homes", directoryHint: .isDirectory)
        let root = parent.appending(path: profile.provider.rawValue, directoryHint: .isDirectory)
            .appending(path: profile.id, directoryHint: .isDirectory)
        let manager = FileManager.default
        try manager.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let values = try manager.attributesOfItem(atPath: root.path)
        guard values[.type] as? FileAttributeType == .typeDirectory,
              (values[.posixPermissions] as? NSNumber)?.intValue == 0o700 else {
            throw UsageError.operation("The local account directory must be private.")
        }
        return root
    }

    static func read(_ paths: AppPaths) throws -> Registry {
        try DiskStore(paths: paths).read("accounts.json", default: Registry())
    }

    private static func requiredProfile(_ id: String, provider: Provider, paths: AppPaths) throws -> AccountProfile {
        guard let profile = try list(provider, paths: paths).first(where: { $0.id == id }) else {
            throw UsageError.invalidData("This account profile was not found.")
        }
        return profile
    }

    private static func findCommand(_ name: String, paths: AppPaths, environment: [String: String]) -> URL? {
        let candidates = (environment["PATH"] ?? "").split(separator: ":").filter { $0.hasPrefix("/") }.map(String.init)
            + [paths.home.appending(path: ".local/bin").path, "/opt/homebrew/bin", "/usr/local/bin"]
        return candidates.map { URL(filePath: $0).appending(path: name) }
            .first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    private static func run(_ executable: URL, arguments: [String], environment: [String: String], input: Data? = nil) throws -> Int32 {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.environment = environment
        let pipe = input.map { _ in Pipe() }
        process.standardInput = pipe ?? FileHandle.standardInput
        process.standardOutput = FileHandle.standardOutput
        process.standardError = FileHandle.standardError
        try process.run()
        if let pipe, let input {
            // Keep the API key out of both argv and the inherited environment.
            try pipe.fileHandleForWriting.write(contentsOf: input)
            try pipe.fileHandleForWriting.close()
        }
        process.waitUntilExit()
        return process.terminationStatus
    }

    public static func readSecret(_ prompt: String) throws -> String {
        var buffer = [CChar](repeating: 0, count: 24_001)
        let capacity = buffer.count
        defer { _ = buffer.withUnsafeMutableBytes { $0.initializeMemory(as: UInt8.self, repeating: 0) } }
        guard readpassphrase(prompt, &buffer, capacity, RPP_REQUIRE_TTY | RPP_ECHO_OFF) != nil else {
            throw UsageError.operation("Open an interactive terminal to enter a credential.")
        }
        return String(decoding: buffer.prefix(while: { $0 != 0 }).map(UInt8.init(bitPattern:)), as: UTF8.self)
    }

    private static func shellQuote(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
