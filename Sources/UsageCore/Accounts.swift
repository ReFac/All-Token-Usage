import CoreFoundation
import CryptoKit
import Darwin
import Foundation
import LocalAuthentication
import Security

public struct QuotaWindow: Codable, Equatable, Identifiable, Sendable {
    public let name: String
    public let usedPercent: Double
    public let resetsAt: Date?

    public var id: String { name }
}

public struct AccountStatus: Codable, Equatable, Identifiable, Sendable {
    public let provider: Provider
    public let executablePath: String?
    public let windows: [QuotaWindow]
    public let checkedAt: Date?
    public let message: String?

    public var id: Provider { provider }
}

enum AccountProbe {
    static func scan(provider: Provider, home: URL, environment: [String: String]) async -> AccountStatus {
        let executable = findExecutable(provider, home: home, environment: environment)
        let windows: [QuotaWindow]
        let message: String?
        do {
            windows = try await quota(provider, executable: executable, home: home, environment: environment)
            message = windows.isEmpty ? missingMessage(provider, installed: executable != nil, environment: environment) : nil
        } catch {
            windows = []
            message = "The provider did not return account quota. Check your sign-in or API key."
        }
        return AccountStatus(
            provider: provider, executablePath: executable?.path,
            windows: windows, checkedAt: Date(), message: message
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
        case .kimi: ["kimi"]
        }
        let path = (environment["PATH"] ?? "").split(separator: ":").map(String.init)
        let local = [".local/bin", "bin", ".grok/bin", ".cursor/bin", ".opencode/bin", ".bun/bin", ".npm-global/bin"]
            .map { home.appending(path: $0).path }
        let directories = path.filter { $0.hasPrefix("/") } + local + ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin"]
        let appResources: [String] = switch provider {
        case .codex: ["/Applications/Codex.app/Contents/Resources/codex"]
        case .cursor: ["/Applications/Cursor.app/Contents/Resources/app/bin/cursor-agent"]
        case .antigravity: ["/Applications/Antigravity.app/Contents/Resources/app/bin/agy"]
        default: []
        }
        let candidates = names.flatMap { name in directories.map { "\($0)/\(name)" } } + appResources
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
        case .codex:
            guard let executable else { return [] }
            let handshake = """
            {"id":1,"method":"initialize","params":{"clientInfo":{"name":"cli-token-usage","version":"1.0.0"}}}

            """
            let request = """
            {"method":"initialized"}
            {"id":2,"method":"account/rateLimits/read"}

            """
            let data = try await run(
                executable, arguments: ["app-server", "--listen", "stdio://"], environment: environment,
                input: handshake, requestAfterInitialize: request
            )
            let response = try JSONFields.object(data)
            guard let result = response["result"] as? JSONObject else { throw ProbeFailure.response }
            return parseCodex(result)
        case .antigravity:
            guard let executable else { return [] }
            let english = environment.merging(["LC_ALL": "C", "LANG": "C"]) { _, override in override }
            let data = try await run(executable, arguments: ["-p", "/usage"], environment: english)
            return parseAntigravity(String(decoding: data, as: UTF8.self))
        case .claude:
            let fallback = claudeStatusLine(home: home)
            guard let token = claudeAccountToken(home: home, environment: environment) else { return fallback }
            do {
                let result = try await getJSON(
                    "https://api.anthropic.com/api/oauth/usage", authorization: "Bearer \(token)",
                    headers: ["anthropic-beta": "oauth-2025-04-20"]
                )
                let windows = parseClaude(result)
                return windows.isEmpty ? fallback : windows
            } catch {
                if !fallback.isEmpty { return fallback }
                throw error
            }
        case .opencode:
            guard let key = openCodeGoKey(home: home, environment: environment) else { return [] }
            let result = try await getJSON("https://opencode.ai/inference/go/v1/usage", authorization: "Bearer \(key)")
            let usage = result["usage"] as? JSONObject ?? [:]
            let names = [("rolling", "Five-hour limit"), ("weekly", "Weekly limit"), ("monthly", "Monthly limit")]
            return names.compactMap { key, name in
                guard let row = usage[key] as? JSONObject else { return nil }
                return window(name, row["percent"], row["resetsAt"])
            }
        case .zcode:
            guard let key = credential(environment["ZAI_CODING_PLAN_API_KEY"] ?? environment["ZAI_API_KEY"]) else { return [] }
            let host = environment["ZAI_CODING_PLAN_REGION"]?.lowercased() == "cn" ? "open.bigmodel.cn" : "api.z.ai"
            let result = try await getJSON("https://\(host)/api/monitor/usage/quota/limit", authorization: key)
            guard let data = result["data"] as? JSONObject, let limits = data["limits"] as? [JSONObject] else {
                throw ProbeFailure.response
            }
            return limits.compactMap(zcodeWindow)
        case .kimi:
            guard let key = credential(environment["KIMI_API_KEY"]), key.hasPrefix("sk-kimi-") else { return [] }
            let result = try await getJSON("https://api.kimi.com/coding/v1/usages", authorization: "Bearer \(key)")
            return parseKimi(result)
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
        case .cursor:
            guard let cookie = environment["CURSOR_USAGE_COOKIE"]?.trimmingCharacters(in: .whitespaces).nilIfEmpty,
                  cookie.contains("="), cookie.rangeOfCharacter(from: .newlines) == nil else { return [] }
            let headers = ["Cookie": cookie, "Origin": "https://cursor.com", "Referer": "https://cursor.com/dashboard"]
            let summary = try await getJSON("https://cursor.com/api/usage-summary", headers: headers)
            if summary["isUnlimited"] as? Bool == true { return [] }
            let windows = parseCursor(summary)
            let plan = windows.filter { $0.name != "On-demand limit" }
            let unified = (summary["membershipType"] as? String)?.hasPrefix("unified_") == true
            if unified || (!plan.isEmpty && plan.allSatisfy { $0.usedPercent == 0 }) {
                let url = "https://cursor.com/api/dashboard/get-current-period-usage"
                if let period = try? await getJSON(url, headers: headers, method: "POST"),
                   let (periodWindows, minutes) = parseCursorPeriod(period), unified || minutes < 27 * 1440 {
                    return periodWindows + windows.filter { $0.name == "On-demand limit" }
                }
                if unified { return windows.filter { $0.name == "On-demand limit" } }
            }
            return windows
        }
    }

    static func parseCodex(_ result: JSONObject) -> [QuotaWindow] {
        let keyed = result["rateLimitsByLimitId"] as? [String: JSONObject] ?? [:]
        let snapshots: [(key: String, value: JSONObject)] = keyed.isEmpty
            ? (result["rateLimits"] as? JSONObject).map { [("codex", $0)] } ?? []
            : keyed.sorted { $0.key < $1.key }

        return snapshots.flatMap { key, limit in
            ["primary", "secondary"].compactMap { role -> QuotaWindow? in
                guard let row = limit[role] as? JSONObject else { return nil }
                let minutes = JSONFields.integer(row["windowDurationMins"])
                let period = periodName(minutes) ?? (role == "primary" ? "Primary limit" : "Secondary limit")
                let group = (limit["limitName"] as? String)?.nilIfEmpty ?? key
                let name = key == "codex" ? period : "\(group) · \(period)"
                return window(name, row["usedPercent"], row["resetsAt"])
            }
        }
    }

    static func parseAntigravity(_ text: String) -> [QuotaWindow] {
        text.split(whereSeparator: \.isNewline).compactMap { line in
            let fields = line.split(separator: "\t", omittingEmptySubsequences: false)
                .map { $0.trimmingCharacters(in: .whitespaces) }
            guard fields.count >= 3, !fields[0].isEmpty, fields[2].hasSuffix("%"),
                  let remaining = Double(fields[2].dropLast()), (0...100).contains(remaining) else { return nil }
            let name: String
            switch fields[1] {
            case "Five Hour Limit Remaining": name = "Five-hour limit"
            case "Weekly Limit Remaining": name = "Weekly limit"
            default: return nil
            }
            return window("\(fields[0]) · \(name)", 100 - remaining, fields.count > 3 ? fields[3] : nil)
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
        let period = duration.map { $0 >= 27 * 1440 ? "Monthly limit" : periodName($0) ?? "Plan limit" } ?? "Plan limit"
        let plan = usage["plan"] as? JSONObject
        let overall = usage["overall"] as? JSONObject
        let bucket = plan?["enabled"] as? Bool == false && overall?["enabled"] as? Bool == true ? overall : plan ?? overall
        func fromLimit(_ pool: JSONObject) -> Double? {
            guard let used = number(pool["used"]), let total = number(pool["limit"]), total > 0 else { return nil }
            return used / total * 100
        }
        var windows: [QuotaWindow] = []
        if let bucket, bucket["enabled"] as? Bool != false {
            windows = [
                window(period, number(bucket["totalPercentUsed"]) ?? fromLimit(bucket), reset),
                window("Cursor models · \(period)", bucket["autoPercentUsed"], reset),
                window("Other models · \(period)", bucket["apiPercentUsed"], reset),
            ].compactMap { $0 }
        }
        if let onDemand = usage["onDemand"] as? JSONObject, onDemand["enabled"] as? Bool == true,
           let window = window("On-demand limit", fromLimit(onDemand) ?? number(onDemand["totalPercentUsed"]), reset) {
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

    private static func claudeStatusLine(home: URL) -> [QuotaWindow] {
        let url = home.appending(path: "Library/Application Support/CLI Token Usage/Captures/Claude/statusline.json")
        guard let data = try? Data(contentsOf: url), let object = try? JSONFields.object(data),
              let limits = object["rate_limits"] as? JSONObject else { return [] }
        return parseClaude(limits).filter { ($0.resetsAt ?? .distantPast) > Date() }
    }

    static func parseClaude(_ result: JSONObject) -> [QuotaWindow] {
        var windows = [
            ("five_hour", "Five-hour limit"), ("seven_day", "Weekly limit"),
            ("seven_day_opus", "Opus · Weekly limit"), ("seven_day_sonnet", "Sonnet · Weekly limit"),
            ("fable_weekly", "Fable · Weekly limit"), ("fable_seven_day", "Fable · Weekly limit"),
            ("seven_day_fable", "Fable · Weekly limit"),
        ].compactMap { key, name -> QuotaWindow? in
            guard let row = result[key] as? JSONObject else { return nil }
            return window(name, row["utilization"] ?? row["used_percentage"], row["resets_at"])
        }
        for limit in result["limits"] as? [JSONObject] ?? [] {
            guard limit["kind"] as? String == "weekly_scoped", limit["is_active"] as? Bool != false,
                  let scope = limit["scope"] as? JSONObject, let model = scope["model"] as? JSONObject,
                  let modelName = (model["display_name"] as? String)?.nilIfEmpty,
                  let scoped = window("\(modelName) · Weekly limit", limit["percent"], limit["resets_at"]) else { continue }
            windows.append(scoped)
        }
        var labels = Set<String>()
        return windows.reversed().filter { labels.insert($0.name.lowercased()).inserted }.reversed()
    }

    private static func claudeAccountToken(home: URL, environment: [String: String]) -> String? {
        let context = ScanContext(home: home, environment: environment)
        let directory = context.directory(".claude", environment: "CLAUDE_CONFIG_DIR")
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
        if let keychainToken = claudeKeychainLock.withLock({ () -> String? in
            // Claude CLI's macOS account lives in the legacy keychain. Its app ACL is authoritative.
            var previous = DarwinBoolean(true)
            guard SecKeychainGetUserInteractionAllowed(&previous) == errSecSuccess,
                  SecKeychainSetUserInteractionAllowed(false) == errSecSuccess else { return nil }
            defer { _ = SecKeychainSetUserInteractionAllowed(previous.boolValue) }
            var tried = Set<String>()
            let authentication = LAContext()
            authentication.interactionNotAllowed = true
            for service in services where tried.insert(service).inserted {
                let query: [String: Any] = [
                    kSecClass as String: kSecClassGenericPassword,
                    kSecAttrService as String: service,
                    kSecAttrAccount as String: NSUserName(),
                    kSecReturnData as String: true,
                    kSecMatchLimit as String: kSecMatchLimitOne,
                    kSecUseAuthenticationContext as String: authentication,
                ]
                var result: CFTypeRef?
                if SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
                   let data = result as? Data, let token = token(data) { return token }
            }
            return nil
        }) {
            return keychainToken
        }
        let file = directory.appending(path: ".credentials.json")
        guard let data = try? Data(contentsOf: file) else { return nil }
        return token(data)
    }

    private static let claudeKeychainLock = NSLock()

    private static func parseKimi(_ result: JSONObject) -> [QuotaWindow] {
        let data = result["data"] as? JSONObject ?? result
        let quota = data["quota"] as? JSONObject ?? data
        let usages = quota["usages"] as? JSONObject ?? [:]
        func fromTotals(_ name: String, _ row: JSONObject?) -> QuotaWindow? {
            guard let row, let limit = number(row["limit"]), limit > 0 else { return nil }
            let used = number(row["used"]) ?? number(row["remaining"]).map { limit - $0 }
            return window(name, used.map { $0 / limit * 100 }, row["resetTime"] ?? row["resetAt"])
        }
        func fromRatio(_ name: String, _ row: JSONObject?) -> QuotaWindow? {
            guard let row else { return nil }
            let percent = number(row["usedRatio"] ?? row["used_ratio"]).map { $0 * 100 }
            return window(name, percent, row["resetAt"] ?? row["reset_time"] ?? row["resetTime"])
        }
        let limits = quota["limits"] as? [JSONObject] ?? []
        let rolling = limits.first { row in
            guard let window = row["window"] as? JSONObject else { return false }
            let duration = JSONFields.integer(window["duration"])
            let unit = (window["timeUnit"] as? String)?.lowercased()
            return (duration == 5 && unit == "hour") || (duration == 300 && unit == "minute")
        }
        return [
            fromTotals("Five-hour limit", rolling?["detail"] as? JSONObject)
                ?? fromRatio("Five-hour limit", (usages["limit5h"] ?? usages["limit_5h"]) as? JSONObject),
            fromTotals("Weekly limit", quota["usage"] as? JSONObject)
                ?? fromRatio("Weekly limit", (usages["limit7d"] ?? usages["limit_7d"]) as? JSONObject),
            fromRatio("Monthly limit", (usages["limitMonthTotal"] ?? usages["limit_month_total"]) as? JSONObject)
        ].compactMap { $0 }
    }

    private static func zcodeWindow(_ row: JSONObject) -> QuotaWindow? {
        guard let type = row["type"] as? String else { return nil }
        let total = number(row["usage"])
        let current = number(row["currentValue"])
        let percentage: Double?
        if let total, total > 0, let current { percentage = current / total * 100 }
        else { percentage = number(row["percentage"]) }
        let unit = JSONFields.integer(row["unit"])
        let count = JSONFields.integer(row["number"])
        let multiplier = unit.flatMap { [Int64(1): Int64(1440), 3: 60, 5: 1, 6: 10080][$0] }
        let period: String?
        if type == "TIME_LIMIT", unit == 5, count == 1 { period = "Monthly limit" }
        else if let count, let multiplier, count > 0, count <= Int64.max / multiplier {
            period = periodName(count * multiplier)
        } else { period = nil }
        let name = type == "TIME_LIMIT" ? "MCP · \(period ?? "Usage limit")" : period ?? "Token limit"
        return window(name, percentage, row["nextResetTime"])
    }

    private static func periodName(_ minutes: Int64?) -> String? {
        switch minutes {
        case 300: "Five-hour limit"
        case 1_440: "Daily limit"
        case 10_080: "Weekly limit"
        case 43_200: "Monthly limit"
        case let minutes? where minutes > 0: "\(minutes)-minute limit"
        default: nil
        }
    }

    private static func window(_ label: String, _ percent: Any?, _ resetsAt: Any?) -> QuotaWindow? {
        guard let used = number(percent), used >= 0 else { return nil }
        return QuotaWindow(name: label, usedPercent: min(100, used), resetsAt: JSONFields.date(resetsAt))
    }

    private static func number(_ value: Any?) -> Double? {
        if let string = value as? String { return Double(string).flatMap { $0.isFinite ? $0 : nil } }
        guard let data = value as? NSNumber, CFGetTypeID(data) != CFBooleanGetTypeID() else { return nil }
        return data.doubleValue.isFinite ? data.doubleValue : nil
    }

    private static func openCodeGoKey(home: URL, environment: [String: String]) -> String? {
        if let explicit = credential(environment["OPENCODE_GO_API_KEY"]) { return explicit }
        let root = (environment["XDG_DATA_HOME"].flatMap { $0.hasPrefix("/") ? URL(filePath: $0) : nil })
            ?? home.appending(path: ".local/share")
        let authFile = root.appending(path: "opencode/auth.json")
        let data = environment["OPENCODE_AUTH_CONTENT"].map { Data($0.utf8) } ?? (try? Data(contentsOf: authFile))
        if let data, let auth = try? JSONFields.object(data), let go = auth["opencode-go"] as? JSONObject,
           go["type"] as? String == "api", let key = credential(go["key"] as? String) { return key }
        return credential(environment["OPENCODE_API_KEY"])
    }

    private static func credential(_ candidate: String?) -> String? {
        guard let value = candidate?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty,
              value.rangeOfCharacter(from: .whitespacesAndNewlines) == nil else { return nil }
        return value
    }

    private static func getJSON(
        _ address: String, authorization: String? = nil, headers: [String: String] = [:], method: String = "GET"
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
            request.httpBody = Data("{}".utf8)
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

    private static func missingMessage(_ provider: Provider, installed: Bool, environment: [String: String]) -> String {
        switch provider {
        case .cursor:
            environment["CURSOR_USAGE_COOKIE"]?.contains("=") == true
                ? "The provider returned no quota windows." : "Set CURSOR_USAGE_COOKIE to read Cursor quota from the dashboard."
        case .grok: "Grok account quota is available through /usage in Grok Build."
        case .claude: "Claude Code quota requires a readable sign-in or a status-line snapshot."
        case .opencode: "OpenCode Go quota requires a Go API key."
        case .kimi: "Kimi Code quota requires a Kimi Code API key."
        case .zcode: "ZCode quota requires a Z.ai Coding Plan API key."
        case .codex, .antigravity: installed ? "The provider returned no quota windows." : "CLI executable not found."
        }
    }

    private enum ProbeFailure: Error { case response }

    private static func run(
        _ executable: URL, arguments: [String], environment: [String: String],
        input: String? = nil, requestAfterInitialize: String? = nil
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
                    while true {
                        let now = DispatchTime.now().uptimeNanoseconds
                        guard deadline.uptimeNanoseconds > now else { throw ProbeFailure.response }
                        let timeout = Int32((deadline.uptimeNanoseconds - now) / 1_000_000 + 1)
                        let ready = poll(&readiness, 1, timeout)
                        if ready < 0, errno == EINTR { continue }
                        guard ready > 0 else { throw ProbeFailure.response }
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
                                switch JSONFields.integer(object["id"]) {
                                case 1:
                                    guard object["error"] == nil else { throw ProbeFailure.response }
                                    try stdin?.fileHandleForWriting.write(contentsOf: Data(requestAfterInitialize.utf8))
                                case 2:
                                    continuation.resume(returning: line)
                                    return
                                default:
                                    break
                                }
                            }
                        }
                    }
                    guard requestAfterInitialize == nil else { throw ProbeFailure.response }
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
