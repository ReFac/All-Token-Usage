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

private struct ProfileResponse<T: Decodable>: Decodable { let result: T }
private struct ProfileFailure: Decodable { let error: String }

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
        var request = ["action": "add", "provider": provider.rawValue, "name": name]
        if let method { request["loginMethod"] = method.rawValue }
        struct Added: Decodable { let profile: AccountProfile }
        return try call(request, paths: paths, as: Added.self).profile
    }

    private static func call<T: Decodable>(_ request: [String: String], paths: AppPaths, as: T.Type) throws -> T {
        guard let data = RustCollector.run(["__profiles"], stdin: try JSONEncoder().encode(request),
                                           dataDirectory: paths.dataDirectory) else {
            throw UsageError.operation("The account service is unavailable.")
        }
        if let error = try? JSONDecoder().decode(ProfileFailure.self, from: data) { throw UsageError.invalidData(error.error) }
        return try JSONDecoder().decode(ProfileResponse<T>.self, from: data).result
    }

    public static func select(_ id: String?, provider: Provider, paths: AppPaths = AppPaths()) throws {
        _ = try call(["action": "use", "provider": provider.rawValue, "profile": id ?? "default"], paths: paths, as: Registry.self)
    }

    public static func remove(_ id: String, provider: Provider, paths: AppPaths = AppPaths()) throws {
        _ = try call(["action": "remove", "provider": provider.rawValue, "profile": id], paths: paths, as: Registry.self)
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
        try launch(["account", "login", provider.rawValue, id], paths: paths)
    }

    public static func runSelected(provider: Provider, arguments: [String], paths: AppPaths = AppPaths()) throws -> Int32 {
        try launch(["account", "run", provider.rawValue, "--"] + arguments, paths: paths)
    }

    private static func launch(_ arguments: [String], paths: AppPaths) throws -> Int32 {
        guard let executable = RustCollector.executableURL else { throw UsageError.operation("The account service is unavailable.") }
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        var environment = ProcessInfo.processInfo.environment
        environment["TOKEN_USAGE_DATA_DIR"] = paths.dataDirectory.path
        process.environment = environment
        try process.run()
        process.waitUntilExit()
        return process.terminationStatus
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
        struct Scope: Decodable {
            let set: [String: String]
            let unset: [String]
            let defaults: [String: String]
        }
        let scope = try call(["action": "scope", "provider": profile.provider.rawValue, "profile": profile.id], paths: paths, as: Scope.self)
        var result = base.merging(scope.defaults) { current, _ in current }
        for key in scope.unset { result.removeValue(forKey: key) }
        return result.merging(scope.set) { _, scoped in scoped }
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
