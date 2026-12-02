import Foundation

public enum SourceCatalog {
    static let additionalNames: [Provider: String] = [
        .acode: "AStudio", .kiro: "Kiro", .gemini: "Gemini CLI", .opensquilla: "OpenSquilla", .openclaw: "OpenClaw",
        .everyCode: "Every Code", .hermes: "Hermes Agent", .copilot: "GitHub Copilot App / CLI",
        .copilotChat: "GitHub Copilot Chat / Legacy CLI", .omp: "oh-my-pi", .codebuddy: "CodeBuddy",
        .workbuddy: "WorkBuddy", .workbuddyAI: "WorkBuddy AI", .kiloCLI: "Kilo CLI", .kilocode: "Kilo Code",
        .omo: "OmO", .pi: "pi", .dots: "Dots", .primeAgent: "Prime Agent", .craft: "Craft Agents",
        .reasonix: "Reasonix", .muse: "Muse Code", .roocode: "Roo Code", .zed: "Zed Agent", .goose: "Goose",
        .droid: "Droid", .mimo: "Mimo Code", .dumate: "DuMate", .qoder: "Qoder", .qoderCN: "Qoder CN",
        .lmstudio: "LM Studio", .unsloth: "Unsloth Studio", .anythingllm: "AnythingLLM Desktop",
        .cline: "Cline CLI v3", .minimaxCode: "MiniMax Code", .commandCode: "Command Code", .deepai: "DeepAI Code",
        .claudeScience: "Claude Science", .dsh: "DeepSeek Harness", .trae: "TRAE International", .traeCN: "TRAE Work CN",
    ]

    private static let aliases: [String: Provider] = [
        "claudecode": .claude, "codexcli": .codex, "grokbuild": .grok, "grokbuilddesktop": .cursor,
        "kimicode": .kimi, "kimicli": .kimi,
        "astudio": .acode, "geminicli": .gemini, "githubcopilot": .copilot, "copilotcli": .copilot,
        "githubcopilotchat": .copilotChat, "copilototel": .copilotChat, "ohmypi": .omp, "pidots": .dots,
        "deepseekharness": .dsh, "traeintl": .trae, "traeworkcn": .traeCN,
    ]

    public static func match(_ identity: String) -> Provider? {
        let text = identity.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let provider = Provider(rawValue: text) { return provider }
        if text == Provider.cursor.name.lowercased() { return .cursor }
        let key = normalized(text)
        guard !key.isEmpty else { return nil }
        return aliases[key] ?? Provider.allCases.first { normalized($0.rawValue) == key || normalized($0.name) == key }
    }

    public static func matches(_ provider: Provider, query: String) -> Bool {
        let key = normalized(query)
        return key.isEmpty || normalized(provider.name).contains(key) || normalized(provider.rawValue).contains(key)
            || aliases.contains { $0.value == provider && $0.key.contains(key) }
    }

    public static let hookProviders: Set<Provider> = [.claude, .codex, .acode, .gemini, .opencode, .openclaw, .everyCode, .codebuddy, .workbuddy, .workbuddyAI, .grok, .omp]
    static let pathVariable: [Provider: String] = [.claude: "CLAUDE_CONFIG_DIR", .codex: "CODEX_HOME", .cursor: "CURSOR_USER_DATA_DIR", .grok: "GROK_HOME", .antigravity: "ANTIGRAVITY_CLI_DIR", .opencode: "OPENCODE_DB", .zcode: "ZCODE_SESSION_DB_PATH", .kimi: "TOKEN_USAGE_KIMI_SOURCE_PATH"]

    public static let quotaProviders: Set<Provider> = [
        .codex, .claude, .antigravity, .grok, .cursor, .opencode, .zcode, .kimi, .devin, .minimax, .qoder, .qoderCN,
    ]

    public static func statusQuotaName(for provider: Provider) -> String {
        switch provider {
        case .codex: "Codex"
        case .antigravity: "agy"
        case .cursor: "cursor-agent"
        case .minimax: "mmx"
        case .qoder: "qodercli"
        case .qoderCN: "qodercn"
        default: provider.rawValue
        }
    }

    private static func normalized(_ value: String) -> String {
        String(value.lowercased().filter { $0.isLetter || $0.isNumber })
    }
}

public enum SourceMode: String, CaseIterable, Codable, Sendable {
    case automatic, added, removed
}

public struct SourcePreference: Codable, Equatable, Sendable {
    public var mode: SourceMode
    public var path: String?
    public var restoreMode: SourceMode?

    public init(mode: SourceMode = .automatic, path: String? = nil, restoreMode: SourceMode? = nil) {
        self.mode = mode
        self.path = path
        self.restoreMode = restoreMode
    }
}

public extension AppSettings {
    func sourcePreference(for provider: Provider) -> SourcePreference {
        sourceOptions?[provider.rawValue] ?? SourcePreference()
    }

    mutating func setSource(_ provider: Provider, mode: SourceMode, path: String? = nil) throws {
        var choice = sourcePreference(for: provider)
        if mode == .removed, choice.mode != .removed { choice.restoreMode = choice.mode }
        else if mode != .removed { choice.restoreMode = nil }
        choice.mode = mode
        if let path { choice.path = try Self.validSourcePath(path) }
        saveSourcePreference(choice, key: provider.rawValue)
    }

    mutating func restoreSource(_ provider: Provider) {
        var choice = sourcePreference(for: provider)
        guard choice.mode == .removed else { return }
        choice.mode = choice.restoreMode == .added ? .added : .automatic
        choice.restoreMode = nil
        saveSourcePreference(choice, key: provider.rawValue)
    }

    func activeSources(in snapshot: UsageSnapshot, matchingOrigin: (String?) -> Bool = { _ in true }) -> [Provider] {
        let detected = snapshot.detectedSources(matchingOrigin: matchingOrigin)
        return orderedProviders.filter { provider in
            let entry = sourcePreference(for: provider)
            switch entry.mode {
            case .removed: return false
            case .added: return matchingOrigin(nil) || detected.contains(provider)
            case .automatic: return detected.contains(provider)
            }
        }
    }

    mutating func mergeSourceChanges(from previous: AppSettings, to next: AppSettings) {
        let before = previous.sourceOptions ?? [:]
        let after = next.sourceOptions ?? [:]
        for key in Set(before.keys).union(after.keys) where before[key] != after[key] {
            let old = before[key] ?? SourcePreference()
            let changed = after[key] ?? SourcePreference()
            var current = sourceOptions?[key] ?? SourcePreference()
            if old.mode != changed.mode { current.mode = changed.mode }
            if old.path != changed.path { current.path = changed.path }
            if old.restoreMode != changed.restoreMode { current.restoreMode = changed.restoreMode }
            saveSourcePreference(current, key: key)
        }
    }

    private mutating func saveSourcePreference(_ preference: SourcePreference, key: String) {
        var options = sourceOptions ?? [:]
        if preference == SourcePreference() { options.removeValue(forKey: key) }
        else { options[key] = preference }
        sourceOptions = options.isEmpty ? nil : options
    }

    static func validSourcePath(_ path: String) throws -> String? {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != "-" else { return nil }
        let expanded = (trimmed as NSString).expandingTildeInPath
        guard expanded.hasPrefix("/"), expanded.utf8.count <= 8192,
              !expanded.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            throw UsageError.invalidData("Choose an absolute local source path.")
        }
        return URL(filePath: expanded).standardizedFileURL.path
    }
}

public extension UsageSnapshot {
    func detectedSources(matchingOrigin: (String?) -> Bool = { _ in true }) -> Set<Provider> {
        var found = Set<Provider>()
        for (host, counts) in indexedRecords.counts where matchingOrigin(host) {
            found.formUnion(counts.keys)
        }
        for entry in conversationInventory where matchingOrigin(entry.origin) { found.insert(entry.provider) }
        if matchingOrigin(nil) {
            found.formUnion(sources.lazy.filter { $0.detected == true || $0.files > 0 || $0.events > 0 }.map(\.provider))
            found.formUnion(accounts.lazy.filter { $0.executablePath != nil || !$0.windows.isEmpty }.map(\.provider))
        }
        return found
    }
}

public struct UsageSourceExclusions: Equatable, Sendable {
    private let removed: [String?: Set<Provider>]

    public init(snapshot: UsageSnapshot, settings: AppSettings) {
        var result: [String?: Set<Provider>] = [:]
        for provider in Provider.allCases where settings.sourcePreference(for: provider).mode == .removed
            || !settings.tracksCLIUsage(provider, on: .local) {
            result[nil, default: []].insert(provider)
        }
        for (host, readings) in snapshot.remoteHostSettings {
            for entry in readings.sources.values where entry.preference.mode == .removed {
                result[host, default: []].insert(entry.provider)
            }
        }
        for host in snapshot.remoteOrigins {
            for provider in Provider.usageProviders where !settings.tracksCLIUsage(provider, on: .remote(host)) {
                result[host, default: []].insert(provider)
            }
        }
        removed = result
    }

    public var isEmpty: Bool { removed.isEmpty }

    public func includes(_ provider: Provider, origin: String?) -> Bool {
        removed[origin]?.contains(provider) != true
    }

    public func includes(_ row: UsageRecord) -> Bool {
        includes(row.provider, origin: row.origin)
    }
}
