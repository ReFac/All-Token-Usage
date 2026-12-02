import CoreFoundation
import CryptoKit
import Darwin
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
    private struct Reading {
        let windows: [QuotaWindow]
        var planName: String? = nil
        var message: String? = nil
        var hostIdentityKey: String? = nil
    }

    static func scan(
        provider: Provider, home: URL, environment: [String: String], allowCursorKeychainPrompt: Bool = false
    ) async -> AccountStatus {
        let executable = findExecutable(provider, home: home, environment: environment)
        let reading: Reading
        let method = environment[AccountProfiles.authenticationEnvironment].flatMap(AccountLoginMethod.init(rawValue:))
        do {
            switch (provider, method) {
            case (.codex, .apiKey), (.claude, .apiKey), (.grok, .apiKey), (.cursor, .apiKey),
                 (.antigravity, .geminiKey), (.antigravity, .gcloud):
                reading = Reading(windows: [], message: "Account subscription quota is unavailable for this API or cloud credential.")
            case (.codex, _):
                reading = try await codexQuota(executable: executable, environment: environment)
            case (.claude, _):
                reading = try await claudeQuota(home: home, environment: environment)
            case (.cursor, _):
                reading = try await cursorQuota(home: home, environment: environment, allowPrompt: allowCursorKeychainPrompt)
            case (.antigravity, _):
                reading = try await antigravityQuota(executable: executable, environment: environment)
            case (.opencode, _), (.kimi, _), (.zcode, _), (.minimax, _):
                let plan = try await CodingPlanQuotaProbe.scan(provider, home: home, environment: environment)
                reading = Reading(windows: plan.windows, planName: plan.planName, message: plan.message)
            default:
                reading = Reading(windows: try await quota(provider, executable: executable, home: home, environment: environment))
            }
        } catch {
            reading = Reading(windows: [], message: "The provider did not return account quota. Check your sign-in or API key.")
        }
        let message = reading.message ?? (reading.windows.isEmpty ? missingMessage(provider, installed: executable != nil) : nil)
        return AccountStatus(
            provider: provider, executablePath: executable?.path,
            windows: reading.windows, checkedAt: Date(), message: message, planName: reading.planName,
            hostIdentityKey: reading.hostIdentityKey
        )
    }

    static func findExecutable(_ provider: Provider, home: URL, environment: [String: String]) -> URL? {
        let names: [String] = switch provider {
        case .codex: ["codex"]
        case .claude: ["claude"]
        case .grok: ["grok"]
        case .cursor: ["cursor-agent", "agent"]
        case .antigravity: ["agy", "antigravity"]
        case .opencode: ["opencode"]
        case .zcode: ["zcode"]
        case .kimi: ["kimi", "kimi-code"]
        case .devin: ["devin"]
        case .minimax: ["mmx", "minimax-code", "minimax"]
        default: []
        }
        let path = (environment["PATH"] ?? "").split(separator: ":").map(String.init)
        let local = [".local/bin", "bin", ".grok/bin", ".cursor/bin", ".opencode/bin", ".bun/bin", ".npm-global/bin"]
            .map { home.appending(path: $0).path }
        let directories = path.filter { $0.hasPrefix("/") } + local + ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin"]
        let appResources: [String] = switch provider {
        case .codex: ["/Applications/Codex.app/Contents/Resources/codex"]
        case .cursor: ["Grok Build.app", "Cursor.app"].map { "/Applications/\($0)/Contents/Resources/app/bin/cursor-agent" }
        case .antigravity: ["/Applications/Antigravity.app/Contents/Resources/app/bin/agy"]
        default: []
        }
        let managedCursor: [String]
        if provider == .cursor {
            let layouts = [
                (".local/share/cursor-agent/versions", "cursor-agent"),
                ("Library/Application Support/Zed/external_agents/registry/cursor", "dist-package/cursor-agent"),
            ]
            managedCursor = layouts.flatMap { directory, executable in
                ((try? FileManager.default.contentsOfDirectory(
                    at: home.appending(path: directory), includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
                )) ?? []).sorted { $0.lastPathComponent > $1.lastPathComponent }
                    .map { $0.appending(path: executable).path }
            }
        } else {
            managedCursor = []
        }
        let candidates = names.flatMap { name in directories.map { "\($0)/\(name)" } } + managedCursor + appResources
        for path in candidates {
            var directory: ObjCBool = false
            if FileManager.default.fileExists(atPath: path, isDirectory: &directory), !directory.boolValue,
               FileManager.default.isExecutableFile(atPath: path) {
                return URL(filePath: path, directoryHint: .notDirectory)
            }
        }
        return nil
    }

    private static func quota(
        _ provider: Provider, executable: URL?, home: URL, environment: [String: String]
    ) async throws -> [QuotaWindow] {
        switch provider {
        case .codex, .claude, .cursor, .opencode, .kimi, .zcode, .minimax, .devin, .antigravity:
            return []
        case .grok:
            guard let executable else { return [] }
            let grokEnvironment = environment.merging(["GROK_DISABLE_AUTOUPDATER": "1"]) { _, override in override }
            let help = try? await run(executable, arguments: ["usage", "--help"], environment: grokEnvironment)
            if let help, String(decoding: help, as: UTF8.self).contains("--json"),
               let data = try? await run(executable, arguments: ["usage", "--json"], environment: grokEnvironment),
               let result = try? JSONFields.object(data) {
                let windows = parseGrok(result)
                if !windows.isEmpty { return windows }
            }
            let handshake = """
            {"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":1,"clientCapabilities":{"fs":{"readTextFile":false,"writeTextFile":false},"terminal":false}}}

            """
            let request = """
            {"jsonrpc":"2.0","id":2,"method":"_x.ai/billing","params":{}}

            """
            let data = try await run(
                executable, arguments: ["agent", "stdio"], environment: grokEnvironment,
                input: handshake, requestAfterInitialize: request
            )
            guard let result = try JSONFields.object(data)["result"] as? JSONObject else { throw ProbeFailure.response }
            return parseGrok(result)
        default:
            return []
        }
    }

    private static let codexHandshake = """
        {"id":1,"method":"initialize","params":{"clientInfo":{"name":"cli-token-usage","version":"1.0.0"}}}

        """
    private static let codexAccountRequest = """
        {"method":"initialized"}
        {"id":2,"method":"account/rateLimits/read"}
        {"id":3,"method":"account/read","params":{"refreshToken":false}}

        """

    private static func codexQuota(executable: URL?, environment: [String: String]) async throws -> Reading {
        guard let executable else { return Reading(windows: []) }
        let account = try await readCodexAccount(executable: executable, environment: environment)
        return Reading(windows: account.windows, planName: account.plan)
    }

    private static func readCodexAccount(executable: URL, environment: [String: String]) async throws -> CodexAccountReading {
        let data = try await run(
            executable, arguments: ["app-server", "--listen", "stdio://"], environment: environment,
            input: codexHandshake, requestAfterInitialize: codexAccountRequest, responseIDs: [2, 3]
        )
        return codexAccountReading(data)
    }

    static func codexAccountReading(_ data: Data) -> CodexAccountReading {
        var limits: JSONObject?
        var account: JSONObject?
        for line in data.split(separator: 10) {
            guard let response = try? JSONFields.object(Data(line)), let result = response["result"] as? JSONObject else { continue }
            switch JSONFields.integer(response["id"]) {
            case 2: limits = result
            case 3: account = result
            default: break
            }
        }
        return parseCodexAccount(limits: limits, identity: account)
    }

    struct CodexAccountReading {
        let windows: [QuotaWindow]
        let plan: String?
        let credits: Int64?
        let resetCredits: [CodexResetCreditDetail]?
        let ordinaryUsageAllowed: Bool?
        let maskedLogin: String?
        let loginName: String?
        let fingerprint: String?
        let authenticated: Bool?
        let hostIdentityKey: String?
    }

    static func parseCodexAccount(limits: JSONObject?, identity: JSONObject?) -> CodexAccountReading {
        let account = identity?["account"] as? JSONObject
        let keyed = limits?["rateLimitsByLimitId"] as? [String: JSONObject]
        let plan = planLabel(account?["planType"])
            ?? planLabel((limits?["rateLimits"] as? JSONObject)?["planType"])
            ?? planLabel(keyed?["codex"]?["planType"])
        let summary = limits?["rateLimitResetCredits"] as? JSONObject
        let credits = JSONFields.integer(summary?["availableCount"]).flatMap { $0 >= 0 ? $0 : nil }
        let details = (summary?["credits"] as? [JSONObject])?.compactMap { row -> CodexResetCreditDetail? in
            guard row["status"] as? String == "available" else { return nil }
            let expiry = JSONFields.date(row["expiresAt"])
            return CodexResetCreditDetail(title: (row["title"] as? String)?.nilIfEmpty,
                                          grantedAt: JSONFields.date(row["grantedAt"]), expiresAt: expiry,
                                          expiryReported: expiry != nil || row["expiresAt"] is NSNull)
        }
        let accountID = credential(account?["chatgptAccountId"] as? String)
        let meteredID = credential(limits?["accountId"] as? String)
        let email = credential(account?["email"] as? String)
        let login = email?.first.flatMap { $0.isLetter || $0.isNumber ? String($0) + "•••@•••" : nil }
        let name = UsageAccountIdentity.safeName(account?["displayName"])
            ?? email?.split(separator: "@", maxSplits: 1).first.flatMap { UsageAccountIdentity.safeName(String($0)) }
        let fingerprint: String?
        if account?["type"] as? String == "chatgpt", let workspace = meteredID ?? accountID,
           accountID == nil || meteredID == nil || accountID == meteredID,
           let user = credential(identity?["userId"] as? String) ?? email?.lowercased() {
            let scope = [workspace, user].map { "\($0.utf8.count):\($0)" }.joined()
            fingerprint = SHA256.hash(data: Data(scope.utf8)).map { String(format: "%02x", $0) }.joined()
        } else { fingerprint = nil }
        return CodexAccountReading(windows: limits.map(parseCodex) ?? [], plan: plan, credits: credits, resetCredits: details,
                                   ordinaryUsageAllowed: limits?["ordinaryUsageAllowed"] as? Bool,
                                   maskedLogin: login, loginName: name, fingerprint: fingerprint,
                                   authenticated: identity.map { _ in account != nil },
                                   hostIdentityKey: HostAccountIdentity.codexQuotaDigest(fingerprint)
                                       ?? (account?["type"] as? String == "chatgpt" ? HostAccountIdentity.digest(email) : nil))
    }

    static func checkCodexAccount(executable: URL?, profileID: String?, environment: [String: String], checkedAt: Date) async -> CodexAccountQuota {
        let message: String
        if let executable, environment[AccountProfiles.authenticationEnvironment] != AccountLoginMethod.apiKey.rawValue {
            do {
                let account = try await readCodexAccount(executable: executable, environment: environment)
                let status = AccountStatus(provider: .codex, executablePath: executable.path, windows: account.windows,
                                           checkedAt: checkedAt, message: account.windows.isEmpty ? missingMessage(.codex, installed: true) : nil,
                                           planName: account.plan)
                return CodexAccountQuota(profileID: profileID, label: account.maskedLogin ?? "System default", status: status,
                                         availableCredits: account.credits, resetCredits: account.resetCredits,
                                         ordinaryUsageAllowed: account.ordinaryUsageAllowed,
                                         isSelected: false, maskedLogin: account.maskedLogin, accountFingerprint: account.fingerprint,
                                         authenticated: account.authenticated, loginName: account.loginName,
                                         hostIdentityKey: account.hostIdentityKey)
            } catch {
                message = "The provider did not return account quota. Check your sign-in or API key."
            }
        } else {
            message = executable == nil ? "CLI executable not found." : "Account subscription quota is unavailable for this API or cloud credential."
        }
        let status = AccountStatus(provider: .codex, executablePath: executable?.path, windows: [], checkedAt: checkedAt, message: message)
        return CodexAccountQuota(profileID: profileID, label: "System default", status: status, isSelected: false)
    }

    static func redeemCodexReset(executable: URL, environment: [String: String], fingerprint: String, key: UUID) async throws -> CodexResetOutcome {
        let data = try await run(executable, arguments: ["app-server", "--listen", "stdio://"], environment: environment,
                                 input: codexHandshake, requestAfterInitialize: codexAccountRequest, responseIDs: [2, 3]) { replies in
            let account = codexAccountReading(replies)
            guard account.fingerprint == fingerprint else {
                throw UsageError.operation("The active Codex account changed. Review the reset again.")
            }
            guard (account.credits ?? 0) > 0 else {
                throw UsageError.operation("Codex no longer reports an available reset credit.")
            }
            let request: JSONObject = ["id": 4, "method": "account/rateLimitResetCredit/consume",
                                       "params": ["idempotencyKey": key.uuidString.lowercased()]]
            return (4, String(decoding: try JSONSerialization.data(withJSONObject: request), as: UTF8.self) + "\n")
        }
        for line in data.split(separator: 10) {
            let reply = try JSONFields.object(Data(line))
            if let body = reply["result"] as? JSONObject, let value = body["outcome"] as? String,
               let outcome = CodexResetOutcome(rawValue: value) { return outcome }
        }
        throw UsageError.operation("Codex did not confirm the reset outcome. Refresh the account before trying again.")
    }

    private static func cursorQuota(
        home: URL, environment: [String: String], allowPrompt: Bool
    ) async throws -> Reading {
        let authentication = await CursorAccountLogin.lookup(home: home, environment: environment, allowPrompt: allowPrompt)
        let session: CursorAccountLogin.Session
        switch authentication {
        case .active(let current): session = current
        case .accessDenied: return Reading(windows: [], message: "Allow Cursor sign-in access to load account quota.")
        case .expired: return Reading(windows: [], message: "The Cursor sign-in expired. Sign in again in Cursor.")
        case .missing: return Reading(windows: [], message: "Sign in to Cursor to load account quota.")
        }
        let headers = ["Cookie": session.cookie, "Origin": "https://cursor.com", "Referer": "https://cursor.com/dashboard"]
        let summary = try await getJSON("https://cursor.com/api/usage-summary", headers: headers)
        let planName = planLabel(summary["membershipType"]) ?? planLabel(session.plan)
        if summary["isUnlimited"] as? Bool == true {
            return Reading(windows: [], planName: planName, message: "Cursor reports unlimited account quota.")
        }
        var windows = parseCursor(summary)
        let plan = windows.filter { $0.name != "On-demand limit" }
        let unified = (summary["membershipType"] as? String)?.hasPrefix("unified_") == true
        if unified || (!plan.isEmpty && plan.allSatisfy { $0.usedPercent == 0 }) {
            let url = "https://cursor.com/api/dashboard/get-current-period-usage"
            if let period = try? await getJSON(url, headers: headers, method: "POST"),
               let (periodWindows, minutes) = parseCursorPeriod(period), unified || minutes < 27 * 1440 {
                return Reading(windows: periodWindows + windows.filter { $0.name == "On-demand limit" }, planName: planName)
            }
            if unified { windows.removeAll { $0.name != "On-demand limit" } }
        }
        if windows.isEmpty, !unified, let subject = session.subject,
           var legacyURL = URLComponents(string: "https://cursor.com/api/usage") {
            legacyURL.queryItems = [URLQueryItem(name: "user", value: subject)]
            if let address = legacyURL.url?.absoluteString,
               let result = try? await getJSON(address, headers: headers) {
                windows = parseCursorLegacy(result)
            }
        }
        return Reading(windows: windows, planName: planName)
    }

    static func parseCodex(_ result: JSONObject) -> [QuotaWindow] {
        let keyed = result["rateLimitsByLimitId"] as? [String: JSONObject] ?? [:]
        var snapshots = keyed.sorted { $0.key < $1.key }
        if let legacy = result["rateLimits"] as? JSONObject {
            snapshots.append(((legacy["limitId"] as? String) ?? "codex", legacy))
        }
        var names = Set<String>()
        let windows = snapshots.flatMap { key, limit in
            ["primary", "secondary"].compactMap { role -> QuotaWindow? in
                guard let row = limit[role] as? JSONObject else { return nil }
                let minutes = JSONFields.integer(row["windowDurationMins"])
                let period = periodName(minutes) ?? (role == "primary" ? "Primary limit" : "Secondary limit")
                let group = (limit["limitName"] as? String)?.nilIfEmpty ?? key
                let name = key == "codex" ? period : "\(group) · \(period)"
                return window(name, row["usedPercent"], row["resetsAt"], durationMinutes: minutes)
            }
        }
        return windows.filter { names.insert($0.name).inserted }
    }

    private static func antigravityQuota(executable: URL?, environment: [String: String]) async throws -> Reading {
        guard let executable else { return Reading(windows: []) }
        let english = environment.merging(["LC_ALL": "C", "LANG": "C"]) { _, override in override }
        let root = FileManager.default.temporaryDirectory.appending(path: "antigravity-quota-" + UUID().uuidString)
        if (try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                     attributes: [.posixPermissions: 0o700])) != nil {
            defer { try? FileManager.default.removeItem(at: root) }
            let log = root.appending(path: "quota.log")
            if let data = try? await run(executable, arguments: ["-p", "/usage", "--log-file", log.path], environment: english) {
                let windows = parseAntigravity(String(decoding: data, as: UTF8.self))
                let text = if let size = try? log.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= 250_000 {
                    (try? String(contentsOf: log, encoding: .utf8)) ?? ""
                } else { "" }
                return Reading(windows: windows, hostIdentityKey: windows.isEmpty ? nil : antigravityIdentity(in: text))
            }
        }
        let data = try await run(executable, arguments: ["-p", "/usage"], environment: english)
        return Reading(windows: parseAntigravity(String(decoding: data, as: UTF8.self)))
    }

    static func antigravityIdentity(in log: String) -> String? {
        guard let line = log.split(whereSeparator: \.isNewline).last(where: { $0.contains("] applyAuthResult:") }),
              let matched = line.range(of: #"(?<=\] applyAuthResult: email=)[A-Za-z0-9._+%-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}(?=, authMethod=consumer, quotaProject=\s*$)"#,
                                       options: .regularExpression) else { return nil }
        return HostAccountIdentity.digest(String(line[matched]))
    }

    static func parseAntigravity(_ text: String) -> [QuotaWindow] {
        text.split(whereSeparator: \.isNewline).compactMap { line in
            let fields = line.split(separator: "\t", omittingEmptySubsequences: false)
                .map { $0.trimmingCharacters(in: .whitespaces) }
            guard fields.count >= 3, !fields[0].isEmpty, fields[2].hasSuffix("%"),
                  let remaining = Double(fields[2].dropLast()), (0...100).contains(remaining) else { return nil }
            let name: String
            let minutes: Int64
            switch fields[1] {
            case "Five Hour Limit Remaining": (name, minutes) = ("Five-hour limit", 300)
            case "Weekly Limit Remaining": (name, minutes) = ("Weekly limit", 10_080)
            default: return nil
            }
            return window("\(fields[0]) · \(name)", 100 - remaining, fields.count > 3 ? fields[3] : nil, durationMinutes: minutes)
        }
    }

    static func parseGrok(_ result: JSONObject) -> [QuotaWindow] {
        func cents(_ value: Any?) -> Double? {
            guard let money = value as? JSONObject else { return nil }
            return number(money["val"]) ?? (money.isEmpty ? 0 : nil)
        }
        let config = result["config"] as? JSONObject ?? result
        let period = config["currentPeriod"] as? JSONObject
        let oldPeriod = config["billingCycle"] as? JSONObject
        let reset = period?["end"] ?? config["billingPeriodEnd"] ?? oldPeriod?["billingPeriodEnd"]
        let limit = cents(config["monthlyLimit"])
        let used = cents(config["used"] ?? (config["usage"] as? JSONObject)?["totalUsed"])
        let periodType = period?["type"] as? String
        if let percent = number(config["creditUsagePercent"]),
           let window = window(
               periodType == "USAGE_PERIOD_TYPE_WEEKLY" ? "Weekly limit" :
                   periodType == "USAGE_PERIOD_TYPE_MONTHLY" ? "Monthly limit" : "Credit limit",
               percent, reset
           ) { return [window] }
        if let limit, let used, limit > 0,
           let window = window("Monthly limit", used / limit * 100, reset) { return [window] }
        return []
    }

    static func parseCursor(_ summary: JSONObject) -> [QuotaWindow] {
        guard summary["isUnlimited"] as? Bool != true, let usage = summary["individualUsage"] as? JSONObject else { return [] }
        let reset = summary["billingCycleEnd"]
        let duration = cursorPeriodMinutes(summary)
        let plan = usage["plan"] as? JSONObject
        let overall = usage["overall"] as? JSONObject
        let bucket = plan?["enabled"] as? Bool == false && overall?["enabled"] as? Bool == true ? overall : plan ?? overall
        func fromLimit(_ pool: JSONObject) -> Double? {
            guard let total = number(pool["limit"]), total > 0 else { return nil }
            let used = number(pool["used"] ?? pool["includedSpend"]) ?? number(pool["remaining"]).map { total - $0 }
            return used.map { $0 / total * 100 }
        }
        func meteredWindow(_ name: String, _ pool: JSONObject, preferReported: Bool) -> QuotaWindow? {
            let measured = fromLimit(pool)
            let reported = number(pool["totalPercentUsed"])
            let percent = preferReported ? reported ?? measured : measured ?? reported
            let limit = number(pool["limit"])
            let remaining = number(pool["remaining"]) ?? limit.flatMap { total in
                number(pool["used"] ?? pool["includedSpend"]).map { max(0, total - $0) }
            }
            let matching = (percent ?? 0) - (measured ?? percent ?? 0)
            // A currency code alone doesn't declare whether the counters are in major or minor units.
            let unit = quotaUnit(pool["unit"])
            return window(name, percent, reset, durationMinutes: duration,
                          remainingAmount: unit != nil && abs(matching) <= 1 ? remaining : nil, limitAmount: limit, unit: unit)
        }
        var windows: [QuotaWindow] = []
        if let bucket, bucket["enabled"] as? Bool != false {
            windows = [
                window("Cursor Models", bucket["autoPercentUsed"], reset, durationMinutes: duration),
                window("Other Models", bucket["apiPercentUsed"], reset, durationMinutes: duration),
                meteredWindow("Plan", bucket, preferReported: true),
            ].compactMap { $0 }
        }
        if let onDemand = usage["onDemand"] as? JSONObject, onDemand["enabled"] as? Bool == true,
           let window = meteredWindow("On-demand limit", onDemand, preferReported: false) {
            windows.append(window)
        }
        return windows
    }

    private static func cursorPeriodMinutes(_ result: JSONObject) -> Int64? {
        guard let start = JSONFields.date(result["billingCycleStart"]), let end = JSONFields.date(result["billingCycleEnd"]) else {
            return nil
        }
        let minutes = end.timeIntervalSince(start) / 60
        return minutes > 0 && minutes < 366 * 1440 ? Int64(minutes.rounded()) : nil
    }

    private static func parseCursorPeriod(_ result: JSONObject) -> ([QuotaWindow], Int64)? {
        guard let plan = result["planUsage"] as? JSONObject, let minutes = cursorPeriodMinutes(result) else { return nil }
        var mapped = result
        mapped["individualUsage"] = ["plan": plan]
        let windows = parseCursor(mapped)
        return windows.isEmpty ? nil : (windows, minutes)
    }

    private static func parseCursorLegacy(_ result: JSONObject) -> [QuotaWindow] {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? .gmt
        let reset = JSONFields.date(result["startOfMonth"]).flatMap { calendar.date(byAdding: .month, value: 1, to: $0) }
        let quotas = result.compactMap { key, value -> (name: String, used: Double, limit: Double)? in
            guard let row = value as? JSONObject, let used = number(row["numRequests"]), used >= 0,
                  let limit = number(row["maxRequestUsage"]), limit > 0 else { return nil }
            return (key, used, limit)
        }
        guard let main = quotas.first(where: { $0.name == "gpt-4" }) ?? quotas.max(by: { $0.limit < $1.limit }) else { return [] }
        return [QuotaWindow(name: "Plan", usedPercent: min(100, main.used / main.limit * 100), resetsAt: reset,
                            remainingAmount: max(0, main.limit - main.used), limitAmount: main.limit, unit: "requests")]
    }

    private static func claudeStatusLine(home: URL) -> [QuotaWindow] {
        let url = home.appending(path: "Library/Application Support/CLI Token Usage/Captures/Claude/statusline.json")
        guard let data = try? Data(contentsOf: url), let object = try? JSONFields.object(data),
              let limits = object["rate_limits"] as? JSONObject else { return [] }
        return parseClaude(limits).filter { ($0.resetsAt ?? .distantPast) > Date() }
    }

    static let claudeGatewayMessage = "Claude Code uses an API key or gateway. Subscription quota requires an Anthropic account sign-in."

    private static func claudeQuota(home: URL, environment: [String: String]) async throws -> Reading {
        let defaultDirectory = home.appending(path: ".claude", directoryHint: .isDirectory)
        let directory = ScanContext(home: home, environment: environment).directory(".claude", environment: "CLAUDE_CONFIG_DIR")
        let fallback = directory.resolvingSymlinksInPath() == defaultDirectory.resolvingSymlinksInPath()
            ? claudeStatusLine(home: home) : []
        let hasGateway = claudeUsesAPIRoute(directory: directory, environment: environment)
        guard let token = claudeAccountToken(home: home, environment: environment) else {
            return Reading(windows: fallback, message: fallback.isEmpty && hasGateway ? claudeGatewayMessage : nil)
        }
        do {
            let result = try await getJSON(
                "https://api.anthropic.com/api/oauth/usage", authorization: "Bearer \(token)",
                headers: ["anthropic-beta": "oauth-2025-04-20"]
            )
            let windows = parseClaude(result)
            if !windows.isEmpty { return Reading(windows: windows) }
            return Reading(windows: fallback, message: fallback.isEmpty && hasGateway ? claudeGatewayMessage : nil)
        } catch {
            if !fallback.isEmpty { return Reading(windows: fallback) }
            throw error
        }
    }

    static func claudeUsesAPIRoute(directory: URL, environment: [String: String]) -> Bool {
        let data = try? Data(contentsOf: directory.appending(path: "settings.json"))
        let settings = data.flatMap { try? JSONFields.object($0) }
        let configured = settings?["env"] as? JSONObject ?? [:]
        func value(_ key: String) -> String? { environment[key] ?? configured[key] as? String }
        if credential(value("ANTHROPIC_API_KEY")) != nil || credential(value("ANTHROPIC_AUTH_TOKEN")) != nil { return true }
        guard let base = credential(value("ANTHROPIC_BASE_URL")), let url = URLComponents(string: base) else { return false }
        return url.scheme != "https" || url.host?.lowercased() != "api.anthropic.com" || !(url.port == nil || url.port == 443)
    }

    static func parseClaude(_ result: JSONObject) -> [QuotaWindow] {
        var windows = [
            ("five_hour", "Five-hour limit"), ("seven_day", "Weekly limit"),
            ("seven_day_opus", "Opus · Weekly limit"), ("seven_day_sonnet", "Sonnet · Weekly limit"),
            ("fable_weekly", "Fable · Weekly limit"), ("fable_seven_day", "Fable · Weekly limit"),
            ("seven_day_fable", "Fable · Weekly limit"),
        ].compactMap { key, name -> QuotaWindow? in
            guard let row = result[key] as? JSONObject else { return nil }
            return window(name, row["utilization"] ?? row["used_percentage"], row["resets_at"],
                          durationMinutes: key == "five_hour" ? 300 : 10_080)
        }
        for limit in result["limits"] as? [JSONObject] ?? [] {
            guard limit["kind"] as? String == "weekly_scoped", limit["is_active"] as? Bool != false,
                  let scope = limit["scope"] as? JSONObject, let model = scope["model"] as? JSONObject,
                  let modelName = (model["display_name"] as? String)?.nilIfEmpty,
                  let scoped = window("\(modelName) · Weekly limit", limit["percent"], limit["resets_at"],
                                      durationMinutes: 10_080) else { continue }
            windows.append(scoped)
        }
        var labels = Set<String>()
        return windows.reversed().filter { labels.insert($0.name.lowercased()).inserted }.reversed()
    }

    private static func claudeAccountToken(home: URL, environment: [String: String]) -> String? {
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

    static func periodName(_ minutes: Int64?) -> String? {
        switch minutes {
        case 300: "Five-hour limit"
        case 1_440: "Daily limit"
        case 10_080: "Weekly limit"
        case 43_200: "Monthly limit"
        case let minutes? where minutes > 0: "\(minutes)-minute limit"
        default: nil
        }
    }

    static func window(
        _ label: String, _ percent: Any?, _ resetsAt: Any?, durationMinutes: Int64? = nil,
        remainingAmount: Any? = nil, limitAmount: Any? = nil, unit: String? = nil
    ) -> QuotaWindow? {
        guard let used = number(percent), used >= 0 else { return nil }
        let reset = JSONFields.date(resetsAt) ?? (resetsAt as? String).flatMap { number($0) }.flatMap { JSONFields.date($0) }
        if let remaining = number(remainingAmount), let limit = number(limitAmount), limit > 0, (0...limit).contains(remaining) {
            return QuotaWindow(name: label, usedPercent: min(100, used), resetsAt: reset, durationMinutes: durationMinutes,
                               remainingAmount: remaining, limitAmount: limit, unit: unit)
        }
        return QuotaWindow(name: label, usedPercent: min(100, used), resetsAt: reset, durationMinutes: durationMinutes)
    }

    static func quotaUnit(_ value: Any?) -> String? {
        switch (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "token", "tokens", "unit_token", "unit_tokens": "tokens"
        case "request", "requests", "unit_request", "unit_requests": "requests"
        case "credit", "credits", "unit_credit", "unit_credits": "credits"
        case "prompt", "prompts", "unit_prompt", "unit_prompts": "prompts"
        case "usd": "USD"
        case "cny": "CNY"
        default: nil
        }
    }

    static func number(_ value: Any?) -> Double? {
        if let string = value as? String { return Double(string).flatMap { $0.isFinite ? $0 : nil } }
        guard let data = value as? NSNumber, CFGetTypeID(data) != CFBooleanGetTypeID() else { return nil }
        return data.doubleValue.isFinite ? data.doubleValue : nil
    }

    static func planLabel(_ value: Any?) -> String? {
        guard let raw = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty else { return nil }
        let lower = raw.lowercased()
        let name = lower.hasPrefix("unified_") ? String(lower.dropFirst("unified_".count)) : lower
        switch name {
        case "free", "free_tier": return "Free"
        case "plus": return "Plus"
        case "pro": return "Pro"
        case "prolite", "pro_lite": return "Pro Lite"
        case "pro+", "pro_plus": return "Pro+"
        case "team", "teams": return "Teams"
        case "edu": return "Edu"
        default: return name.replacingOccurrences(of: "_", with: " ").capitalized
        }
    }

    static func credential(_ candidate: String?) -> String? {
        guard let value = candidate?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty,
              value.rangeOfCharacter(from: .whitespacesAndNewlines) == nil else { return nil }
        return value
    }

    static func getJSON(
        _ address: String, authorization: String? = nil, headers: [String: String] = [:], method: String = "GET",
        body: Data? = nil
    ) async throws -> JSONObject {
        guard let url = URL(string: address) else { throw ProbeFailure.response }
        var request = URLRequest(url: url, timeoutInterval: 12)
        request.setValue(authorization, forHTTPHeaderField: "Authorization")
        request.setValue("CLI-Token-Usage/1.0", forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        request.httpMethod = method
        if method == "POST" {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = body ?? Data("{}".utf8)
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForResource = 12
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        let session = URLSession(configuration: configuration, delegate: NoQuotaRedirect(), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw ProbeFailure.response
        }
        return try JSONFields.object(data)
    }

    private static func missingMessage(_ provider: Provider, installed: Bool) -> String {
        switch provider {
        case .cursor: "The provider returned no quota windows."
        case .grok: "Grok account quota is available through /usage in Grok Build."
        case .claude: "Claude Code quota requires a readable sign-in or a status-line snapshot."
        case .opencode: "OpenCode Go quota requires a Go API key or a console session cookie and workspace."
        case .kimi: "Kimi Code quota requires a current CLI sign-in or a Coding Plan API key."
        case .zcode: "ZCode quota requires a Z.ai or BigModel Coding Plan API key."
        case .minimax: "MiniMax quota requires a Token Plan key or a console session cookie."
        case .devin: "Devin account quota is unavailable."
        case .codex, .antigravity: installed ? "The provider returned no quota windows." : "CLI executable not found."
        default: "The provider returned no quota windows."
        }
    }

    private enum ProbeFailure: Error { case response }

    private static func run(
        _ executable: URL, arguments: [String], environment: [String: String],
        input: String? = nil, requestAfterInitialize: String? = nil, responseIDs: Set<Int64> = [2],
        requestAfterReplies: (@Sendable (Data) throws -> (Int64, String))? = nil
    ) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                do {
                    let process = Process()
                    let output = Pipe()
                    let stdin = input.map { _ in Pipe() }
                    process.executableURL = executable
                    process.arguments = arguments
                    process.environment = environment
                    process.currentDirectoryURL = URL(filePath: NSTemporaryDirectory(), directoryHint: .isDirectory)
                    process.standardOutput = output
                    process.standardError = FileHandle.nullDevice
                    process.standardInput = stdin.map { $0 as Any } ?? FileHandle.nullDevice
                    let exited = DispatchSemaphore(value: 0)
                    process.terminationHandler = { _ in exited.signal() }
                    try process.run()

                    let deadline = DispatchTime.now() + .seconds(12)
                    defer {
                        try? stdin?.fileHandleForWriting.close()
                        try? output.fileHandleForReading.close()
                        if process.isRunning, exited.wait(timeout: .now() + .milliseconds(250)) == .timedOut {
                            process.terminate()
                            if exited.wait(timeout: .now() + .milliseconds(250)) == .timedOut, process.isRunning {
                                _ = kill(process.processIdentifier, SIGKILL)
                            }
                        }
                    }

                    if let input { try stdin?.fileHandleForWriting.write(contentsOf: Data(input.utf8)) }
                    let descriptor = output.fileHandleForReading.fileDescriptor
                    var readiness = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
                    var buffer = [UInt8](repeating: 0, count: 4096)
                    var collected = Data()
                    var replies = Data()
                    var remainingIDs = responseIDs
                    var followUp = requestAfterReplies
                    while true {
                        let now = DispatchTime.now().uptimeNanoseconds
                        guard deadline.uptimeNanoseconds > now else { break }
                        let timeout = Int32((deadline.uptimeNanoseconds - now) / 1_000_000 + 1)
                        let ready = poll(&readiness, 1, timeout)
                        if ready < 0, errno == EINTR { continue }
                        guard ready > 0 else { break }
                        let count = buffer.withUnsafeMutableBytes { read(descriptor, $0.baseAddress, $0.count) }
                        if count < 0, errno == EINTR { continue }
                        guard count >= 0 else { throw ProbeFailure.response }
                        if count == 0 { break }
                        collected.append(contentsOf: buffer.prefix(count))
                        guard collected.count <= 1_048_576 else { throw ProbeFailure.response }
                        if let requestAfterInitialize {
                            while let end = collected.firstIndex(of: 10) {
                                let line = Data(collected[..<end])
                                collected.removeSubrange(...end)
                                guard let object = try? JSONFields.object(line) else { continue }
                                guard let id = JSONFields.integer(object["id"]) else { continue }
                                if id == 1 {
                                    guard object["error"] == nil else { throw ProbeFailure.response }
                                    try stdin?.fileHandleForWriting.write(contentsOf: Data(requestAfterInitialize.utf8))
                                } else if remainingIDs.remove(id) != nil {
                                    replies.append(line)
                                    replies.append(10)
                                    if remainingIDs.isEmpty {
                                        if let next = followUp {
                                            followUp = nil
                                            let (id, request) = try next(replies)
                                            replies.removeAll(keepingCapacity: true)
                                            remainingIDs = [id]
                                            try stdin?.fileHandleForWriting.write(contentsOf: Data(request.utf8))
                                            continue
                                        }
                                        continuation.resume(returning: replies)
                                        return
                                    }
                                }
                            }
                        }
                    }
                    if requestAfterInitialize != nil {
                        guard !replies.isEmpty else { throw ProbeFailure.response }
                        continuation.resume(returning: replies)
                        return
                    }
                    if process.isRunning, exited.wait(timeout: deadline) == .timedOut { throw ProbeFailure.response }
                    guard process.terminationStatus == 0 else { throw ProbeFailure.response }
                    continuation.resume(returning: collected)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }
}

private final class NoQuotaRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}
