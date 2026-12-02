import CryptoKit
import Foundation

public struct QuotaWindow: Codable, Equatable, Identifiable, Sendable {
    public let name: String
    public let usedPercent: Double
    public let resetsAt: Date?
    public let durationMinutes: Int64?
    public let remainingAmount: Double?
    public let limitAmount: Double?
    public let unit: String?

    public var id: String { name }
    public var remainingPercent: Double { 100 - min(100, max(0, usedPercent)) }
    public var isFiveHour: Bool {
        if let durationMinutes { return durationMinutes == 300 }
        // Earlier Claude/remote snapshots only stored a display name.
        let period = name.split(separator: "·").last ?? ""
        let normalized = period.lowercased().filter { !$0.isWhitespace && $0 != "-" && $0 != "_" }
        let unit: Substring
        if normalized.hasSuffix("limit") { unit = normalized.dropLast(5) }
        else if normalized.hasSuffix("上限") { unit = normalized.dropLast(2) }
        else { unit = normalized[...] }
        switch unit {
        case "5h", "5hour", "5hours", "fivehour", "fivehours", "300minute", "300minutes", "5小时": return true
        default: return false
        }
    }

    public init(name: String, usedPercent: Double, resetsAt: Date?, durationMinutes: Int64? = nil,
                remainingAmount: Double? = nil, limitAmount: Double? = nil, unit: String? = nil) {
        self.name = name
        self.usedPercent = usedPercent
        self.resetsAt = resetsAt
        self.durationMinutes = durationMinutes
        self.remainingAmount = remainingAmount
        self.limitAmount = limitAmount
        self.unit = unit
    }
}

public struct AccountStatus: Codable, Equatable, Identifiable, Sendable {
    public let provider: Provider
    public let executablePath: String?
    public private(set) var windows: [QuotaWindow]
    public let checkedAt: Date?
    public let message: String?
    public let planName: String?
    let hostIdentityKey: String?

    public var id: Provider { provider }

    public func prioritizingQuotaWindows(_ preference: QuotaWindowPreference, now: Date = Date()) -> Self {
        var display = self
        display.windows = QuotaMenuData.orderedWindows(self, now: now, preference: preference)
        return display
    }

    public init(
        provider: Provider, executablePath: String?, windows: [QuotaWindow], checkedAt: Date?,
        message: String?, planName: String? = nil, hostIdentityKey: String? = nil
    ) {
        self.provider = provider
        self.executablePath = executablePath
        self.windows = windows
        self.checkedAt = checkedAt
        self.message = message
        self.planName = planName
        self.hostIdentityKey = hostIdentityKey
    }
}

enum AccountProbe {
    static func parseCodex(_ result: JSONObject) -> [QuotaWindow] {
        struct Reading: Decodable { let windows: [QuotaWindow] }
        guard let bytes = try? JSONSerialization.data(withJSONObject: ["limits": result]),
              let reply = RustCollector.run(["__codex-account"], stdin: bytes) else { return [] }
        return (try? JSONDecoder().decode(Reading.self, from: reply).windows) ?? []
    }

    static func antigravityIdentity(in log: String) -> String? {
        guard let input = try? JSONEncoder().encode(log),
              let data = RustCollector.run(["__plan-quota", "antigravity", "identity"], stdin: input) else { return nil }
        return try? JSONDecoder().decode(String.self, from: data)
    }

    static func parseCursor(_ summary: JSONObject) -> [QuotaWindow] {
        CodingPlanQuotaProbe.parse(.cursor, summary).windows
    }

    static let claudeGatewayMessage = "Claude Code uses an API key or gateway. Subscription quota requires an Anthropic account sign-in."

    static func claudeUsesAPIRoute(directory: URL, environment: [String: String]) -> Bool {
        CodingPlanQuotaProbe.claudeUsesAPIRoute(directory: directory, environment: environment)
    }

    static func claudeAccountToken(home: URL, environment: [String: String]) -> String? {
        let context = ScanContext(home: home, environment: environment)
        let directory = context.directory(".claude", environment: "CLAUDE_CONFIG_DIR")
        if let token = credential(environment["CLAUDE_CODE_OAUTH_TOKEN"]), token.hasPrefix("sk-ant-oat") {
            return token
        }
        func token(_ data: Data) -> String? {
            guard let config = try? JSONFields.object(data),
                  let oauth = config["claudeAiOauth"] as? JSONObject else { return nil }
            if let expires = JSONFields.date(oauth["expiresAt"]), expires <= Date() { return nil }
            return credential(oauth["accessToken"] as? String)
        }
        let legacy = "Claude Code-credentials"
        let aliases = [directory.path, directory.resolvingSymlinksInPath().path]
        let scoped = aliases.map { directory in
            let data = Data(directory.precomposedStringWithCanonicalMapping.utf8)
            let suffix = SHA256.hash(data: data).prefix(4).map { String(format: "%02x", $0) }.joined()
            return "\(legacy)-\(suffix)"
        }
        let services = directory.standardizedFileURL == home.appending(path: ".claude", directoryHint: .isDirectory).standardizedFileURL
            ? scoped + [legacy] : scoped
        var tried = Set<String>()
        for service in services where tried.insert(service).inserted {
            if case let .data(data) = AccountKeychain.read(service: service, account: NSUserName()),
               let value = token(data) { return value }
        }
        let file = directory.appending(path: ".credentials.json")
        guard let data = try? Data(contentsOf: file) else { return nil }
        return token(data)
    }

    static func credential(_ candidate: String?) -> String? {
        guard let value = candidate?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty,
              value.rangeOfCharacter(from: .whitespacesAndNewlines) == nil else { return nil }
        return value
    }
}
