import Foundation

public enum PlanKind: String, CaseIterable, Codable, Sendable, Identifiable {
    case opencode, kimi, glm, minimax

    public var id: String { rawValue }

    public var provider: Provider {
        switch self {
        case .opencode: .opencode
        case .kimi: .kimi
        case .glm: .zcode
        case .minimax: .minimax
        }
    }

    public var name: String {
        switch self {
        case .opencode: "OpenCode Go / Black"
        case .kimi: "Kimi Membership"
        case .glm: "GLM Coding Plan"
        case .minimax: "MiniMax"
        }
    }
}

public enum PlanAuthentication: String, CaseIterable, Codable, Identifiable, Sendable {
    case automatic, account, apiKey

    public var id: String { rawValue }
    static let environmentKey = "TOKEN_USAGE_PLAN_AUTHENTICATION"

    static func selected(in environment: [String: String]) -> Self {
        environment[environmentKey].flatMap(Self.init(rawValue:)) ?? .automatic
    }

    var allowsAccount: Bool { self != .apiKey }
    var allowsKey: Bool { self != .account }
}

public struct PlanOptions: Codable, Equatable, Sendable {
    public var region: String?
    public var workspace: String?
    public var group: String?
    public var model: String?
    public var authentication: PlanAuthentication?

    public init(region: String? = nil, workspace: String? = nil, group: String? = nil, model: String? = nil,
                authentication: PlanAuthentication? = nil) {
        self.region = region
        self.workspace = workspace
        self.group = group
        self.model = model
        self.authentication = authentication
    }

    fileprivate func validate(for kind: PlanKind) throws {
        if let region, !["global", "cn"].contains(region) {
            throw UsageError.invalidData("Select the global or mainland China endpoint.")
        }
        for identifier in [workspace, group, model].compactMap({ $0 }) {
            guard identifier.count <= 128,
                  identifier.range(of: #"^[A-Za-z0-9_.-]+$"#, options: .regularExpression) != nil else {
                throw UsageError.invalidData("Enter a valid workspace, group, or model identifier.")
            }
        }
        guard (workspace == nil || kind == .opencode),
              (group == nil && model == nil || kind == .minimax),
              (region == nil || kind == .kimi || kind == .glm || kind == .minimax) else {
            throw UsageError.invalidData("These options do not apply to this plan.")
        }
    }
}

public struct PlanStatus: Codable, Equatable, Sendable {
    public var options: PlanOptions
    public var hasAPIKey: Bool
    public var hasCookie: Bool
}

public enum PlanCredentials {
    private struct Entry: Codable, Equatable {
        var options = PlanOptions()
        var apiKey: String?
        var cookie: String?
    }

    public static func status(_ kind: PlanKind, paths: AppPaths = AppPaths()) throws -> PlanStatus {
        let entry = try read(paths)[kind.rawValue] ?? Entry()
        return PlanStatus(options: entry.options, hasAPIKey: entry.apiKey != nil, hasCookie: entry.cookie != nil)
    }

    public static func save(
        _ kind: PlanKind, options: PlanOptions, apiKey: String? = nil, cookie: String? = nil,
        clearKey: Bool = false, clearCookie: Bool = false, paths: AppPaths = AppPaths()
    ) throws {
        try options.validate(for: kind)
        guard cookie == nil || kind == .opencode || kind == .minimax else {
            throw UsageError.invalidData("This plan uses an API key.")
        }
        let keyValue = try apiKey.map(validateSecret)
        if kind == .kimi, let keyValue, !keyValue.hasPrefix("sk-kimi-") {
            throw UsageError.invalidData("Use a Kimi Code Console key starting with sk-kimi- for membership quota.")
        }
        let cookieValue = try cookie.map(validateSecret)
        _ = try securedStore(paths).mutate("plans.json", default: [String: Entry]()) { values in
            var entry = values[kind.rawValue] ?? Entry()
            entry.options = options
            if clearKey { entry.apiKey = nil }
            if clearCookie { entry.cookie = nil }
            if let keyValue { entry.apiKey = keyValue }
            if let cookieValue { entry.cookie = cookieValue }
            values[kind.rawValue] = entry
        }
    }

    static func environment(
        for provider: Provider, paths: AppPaths, base: [String: String]
    ) throws -> [String: String] {
        guard let kind = PlanKind.allCases.first(where: { $0.provider == provider }),
              let entry = try read(paths)[kind.rawValue] else { return base }
        var environment = base
        environment[PlanAuthentication.environmentKey] = (entry.options.authentication ?? .automatic).rawValue
        switch kind {
        case .opencode:
            environment["OPENCODE_GO_API_KEY"] = entry.apiKey ?? environment["OPENCODE_GO_API_KEY"]
            environment["OPENCODE_GO_COOKIE"] = entry.cookie ?? environment["OPENCODE_GO_COOKIE"]
            environment["OPENCODE_GO_WORKSPACE_ID"] = entry.options.workspace ?? environment["OPENCODE_GO_WORKSPACE_ID"]
        case .kimi:
            environment["KIMI_CODE_API_KEY"] = entry.apiKey ?? environment["KIMI_CODE_API_KEY"]
            if let region = entry.options.region {
                environment["KIMI_CODE_BASE_URL"] = "https://api.kimi.\(region == "cn" ? "com" : "ai")/coding/v1"
            }
        case .glm:
            environment["ZAI_CODING_PLAN_API_KEY"] = entry.apiKey ?? environment["ZAI_CODING_PLAN_API_KEY"]
            environment["ZAI_CODING_PLAN_REGION"] = entry.options.region ?? environment["ZAI_CODING_PLAN_REGION"]
        case .minimax:
            environment["MINIMAX_API_KEY"] = entry.apiKey ?? environment["MINIMAX_API_KEY"]
            environment["MINIMAX_COOKIE"] = entry.cookie ?? environment["MINIMAX_COOKIE"]
            environment["MINIMAX_REGION"] = entry.options.region ?? environment["MINIMAX_REGION"]
            environment["MINIMAX_GROUP_ID"] = entry.options.group ?? environment["MINIMAX_GROUP_ID"]
            environment["MINIMAX_MODEL"] = entry.options.model ?? environment["MINIMAX_MODEL"]
        }
        return environment
    }

    static func validateSecret(_ secret: String) throws -> String {
        let value = secret.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, value.utf8.count <= 24_000,
              !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            throw UsageError.invalidData("Enter a valid API key or session cookie.")
        }
        return value
    }

    static func securedStore(_ paths: AppPaths) throws -> DiskStore {
        let secure = paths.dataDirectory.appending(path: "Credentials", directoryHint: .isDirectory)
        let manager = FileManager.default
        try manager.createDirectory(at: secure, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let attributes = try manager.attributesOfItem(atPath: secure.path)
        guard attributes[.type] as? FileAttributeType == .typeDirectory,
              (attributes[.posixPermissions] as? NSNumber)?.intValue == 0o700 else {
            throw UsageError.operation("The local credentials directory must be private.")
        }
        return DiskStore(paths: AppPaths(home: paths.home, dataDirectory: secure))
    }

    private static func read(_ paths: AppPaths) throws -> [String: Entry] {
        let store = try securedStore(paths)
        return try store.read("plans.json", default: [String: Entry]())
    }
}
