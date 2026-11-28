import CryptoKit
import Foundation

enum CodingPlanQuotaProbe {
    struct Reading {
        var windows: [QuotaWindow] = []
        var planName: String? = nil
        var message: String? = nil
    }

    static func scan(_ provider: Provider, home: URL, environment: [String: String]) async throws -> Reading {
        switch provider {
        case .opencode: try await openCode(home: home, environment: environment)
        case .kimi: try await kimi(home: home, environment: environment)
        case .zcode: try await glm(home: home, environment: environment)
        case .minimax: try await miniMax(environment: environment)
        default: Reading()
        }
    }

    private static func openCode(home: URL, environment: [String: String]) async throws -> Reading {
        let origin = "https://opencode.ai"
        let authentication = PlanAuthentication.selected(in: environment)
        let cookie = authentication.allowsAccount ? cookieHeader(environment["OPENCODE_GO_COOKIE"], requiring: "__Host-console_session") : nil
        let workspace = identifier(environment["OPENCODE_GO_WORKSPACE_ID"])
        let key = authentication.allowsKey ? openCodeKey(home: home, environment: environment) : nil
        if let cookie, let workspace {
            do {
                let result = try await AccountProbe.getJSON("\(origin)/console/api/go/status", headers: [
                    "Cookie": cookie, "x-org-id": workspace, "Origin": origin, "Referer": "\(origin)/console/",
                ])
                let reading = parseOpenCode(result)
                if !reading.windows.isEmpty || key == nil { return reading }
            } catch {
                if key == nil { throw error }
            }
        }
        if let key {
            let result: JSONObject
            do {
                result = try await AccountProbe.getJSON("\(origin)/inference/go/v1/usage", authorization: "Bearer \(key)")
            } catch {
                result = try await AccountProbe.getJSON("\(origin)/zen/go/v1/usage", authorization: "Bearer \(key)")
            }
            return parseOpenCode(result)
        }
        let needsConsole = authentication == .account || (authentication.allowsAccount && environment["OPENCODE_GO_COOKIE"] != nil)
        return Reading(message: needsConsole ? "OpenCode console access requires the session cookie and its workspace ID." : nil)
    }

    static func parseOpenCode(_ result: JSONObject) -> Reading {
        let access = result["access"] as? JSONObject
        let meters = result["usage"] as? JSONObject ?? access?["meters"] as? JSONObject ?? result["meters"] as? JSONObject ?? [:]
        let periods: [(String, String, Int64)] = [("rolling", "fiveHour", 300), ("weekly", "week", 10_080), ("monthly", "month", 43_200)]
        let windows = periods.compactMap { modern, legacy, minutes -> QuotaWindow? in
            guard let row = (meters[modern] ?? meters[legacy]) as? JSONObject,
                  let name = AccountProbe.periodName(minutes) else { return nil }
            let percent: Double?
            if let reported = AccountProbe.number(row["percent"]) { percent = reported }
            else if let used = AccountProbe.number(row["usedMicroCents"]),
                    let limit = AccountProbe.number(row["limitMicroCents"]), limit > 0 { percent = used / limit * 100 }
            else { percent = nil }
            return AccountProbe.window(name, percent, row["resetsAt"], durationMinutes: minutes)
        }
        return Reading(windows: windows, planName: AccountProbe.planLabel(access?["plan"] ?? result["plan"]))
    }

    private static func openCodeKey(home: URL, environment: [String: String]) -> String? {
        if let explicit = AccountProbe.credential(environment["OPENCODE_GO_API_KEY"]) { return explicit }
        let root = ScanContext(home: home, environment: environment).directory(".local/share", environment: "XDG_DATA_HOME")
        let authFile = root.appending(path: "opencode/auth.json")
        let data = environment["OPENCODE_AUTH_CONTENT"].map { Data($0.utf8) } ?? (try? Data(contentsOf: authFile))
        if let data, let auth = try? JSONFields.object(data), let go = auth["opencode-go"] as? JSONObject,
           go["type"] as? String == "api", let key = AccountProbe.credential(go["key"] as? String) { return key }
        return AccountProbe.credential(environment["OPENCODE_API_KEY"])
    }

    private static func kimi(home: URL, environment: [String: String]) async throws -> Reading {
        let authentication = PlanAuthentication.selected(in: environment)
        if authentication == .automatic && environment[AccountProfiles.authenticationEnvironment] == AccountLoginMethod.apiKey.rawValue {
            return Reading(message: "Kimi Open Platform is billed separately. Select Kimi Code API key in subscription settings to check membership quota.")
        }
        let configuredBase = environment["KIMI_CODE_BASE_URL"]
        let apiBase = kimiBase(configuredBase ?? kimiDefaultBase)
        let key = authentication.allowsKey && apiBase != nil ? [environment["KIMI_CODE_API_KEY"], environment["KIMI_API_KEY"]]
            .compactMap { AccountProbe.credential($0) }.first { $0.hasPrefix("sk-kimi-") } : nil
        if authentication.allowsAccount, let account = kimiAccountCredential(home: home, environment: environment) {
            do {
                let result = try await AccountProbe.getJSON("\(account.base)/usages", authorization: "Bearer \(account.token)")
                let reading = parseKimi(result)
                if !reading.windows.isEmpty || key == nil { return reading }
            } catch {
                if key == nil { throw error }
            }
        }
        if let key, let apiBase {
            let result = try await AccountProbe.getJSON("\(apiBase)/usages", authorization: "Bearer \(key)")
            return parseKimi(result)
        }
        if authentication == .apiKey {
            return Reading(message: "Kimi Code quota requires a Kimi Code Console API key. Open Platform keys are billed separately.")
        }
        return Reading(message: authentication == .account
            ? "Kimi Code account quota requires a current run of kimi login. View shared credits in Kimi Membership."
            : nil)
    }

    private static let kimiDefaultBase = "https://api.kimi.com/coding/v1"

    private static func kimiAccountCredential(home: URL, environment: [String: String]) -> (base: String, token: String)? {
        let configuredBase = environment["KIMI_CODE_BASE_URL"]
        let context = ScanContext(home: home, environment: environment)
        let legacy = environment["KIMI_SHARE_DIR"] == nil ? "KIMI_HOME" : "KIMI_SHARE_DIR"
        for directory in [context.directory(".kimi-code", environment: "KIMI_CODE_HOME"), context.directory(".kimi", environment: legacy)] {
            let config = (try? String(contentsOf: directory.appending(path: "config.toml"), encoding: .utf8)) ?? ""
            let managed = #"providers."managed:kimi-code""#
            let baseSetting = configuredBase ?? tomlValue(config, section: managed, key: "base_url") ?? kimiDefaultBase
            let oauthOverride = environment["KIMI_CODE_OAUTH_HOST"] ?? environment["KIMI_OAUTH_HOST"]
            let oauthSetting = oauthOverride ?? (configuredBase == nil
                ? tomlValue(config, section: managed + ".oauth", key: "oauth_host") : nil) ?? "https://auth.kimi.com"
            let oauthHost = oauthSetting.trimmingCharacters(in: .whitespacesAndNewlines).trimmingSuffixSlash()
            guard let base = kimiBase(baseSetting), ["https://auth.kimi.com", "https://auth.kimi.ai"].contains(oauthHost) else { continue }
            let slot: String
            if base == kimiDefaultBase && oauthHost == "https://auth.kimi.com" { slot = "kimi-code" }
            else {
                let scope = Data("{\"oauthHost\":\"\(oauthHost)\",\"baseUrl\":\"\(base)\"}".utf8)
                let hash = SHA256.hash(data: scope).prefix(8).map { String(format: "%02x", $0) }.joined()
                slot = "kimi-code-env-\(hash)"
            }
            let file = directory.appending(path: "credentials/\(slot).json")
            guard let data = try? Data(contentsOf: file), let credentials = try? JSONFields.object(data),
                  let expiresAt = JSONFields.date(credentials["expires_at"]), expiresAt > Date().addingTimeInterval(5),
                  let token = AccountProbe.credential(credentials["access_token"] as? String) else { continue }
            return (base, token)
        }
        return nil
    }

    private static func kimiBase(_ value: String) -> String? {
        let candidate = value.trimmingCharacters(in: .whitespacesAndNewlines).trimmingSuffixSlash()
        return [kimiDefaultBase, "https://api.kimi.ai/coding/v1"].contains(candidate) ? candidate : nil
    }

    private static func tomlValue(_ toml: String, section: String, key: String) -> String? {
        var matchesSection = false
        for line in toml.split(whereSeparator: \.isNewline) {
            let text = line.trimmingCharacters(in: .whitespaces)
            if text.hasPrefix("[") {
                matchesSection = text.hasPrefix("[\(section)]")
                    || text.hasPrefix("[\(section.replacingOccurrences(of: "\"", with: "'"))]")
            } else if matchesSection {
                let parts = text.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
                guard parts.count == 2, parts[0] == key, let quote = parts[1].first, quote == "\"" || quote == "'" else { continue }
                return parts[1].dropFirst().split(separator: quote, maxSplits: 1).first.map(String.init)
            }
        }
        return nil
    }

    static func parseKimi(_ result: JSONObject) -> Reading {
        let data = result["data"] as? JSONObject ?? result
        let quota = data["quota"] as? JSONObject ?? data
        let ratios = quota["usages"] as? JSONObject ?? data["usages"] as? JSONObject ?? [:]
        func fromTotals(_ name: String, _ row: JSONObject?, minutes: Int64) -> QuotaWindow? {
            guard let row, let limit = AccountProbe.number(row["limit"]), limit > 0 else { return nil }
            let reportedRemaining = AccountProbe.number(row["remaining"])
            let used = AccountProbe.number(row["used"]) ?? reportedRemaining.map { limit - $0 }
            let unit = AccountProbe.quotaUnit(row["limitUnit"] ?? row["usageUnit"] ?? row["unit"])
            // The API also returns normalized 0–100 readings under the older detail shape.
            let counts = unit != nil || limit > 100
            return AccountProbe.window(name, used.map { $0 / limit * 100 }, row["resetTime"] ?? row["resetAt"], durationMinutes: minutes,
                                       remainingAmount: counts ? reportedRemaining ?? used.map { max(0, limit - $0) } : nil,
                                       limitAmount: counts ? limit : nil, unit: unit)
        }
        func fromRatio(_ name: String, _ key: String, _ alternate: String, minutes: Int64) -> QuotaWindow? {
            guard let row = (ratios[key] ?? ratios[alternate]) as? JSONObject else { return nil }
            let percent = AccountProbe.number(row["usedRatio"] ?? row["used_ratio"]).map { $0 * 100 }
            return AccountProbe.window(name, percent, row["resetAt"] ?? row["reset_time"] ?? row["resetTime"], durationMinutes: minutes)
        }
        var windows: [QuotaWindow] = []
        let limits = quota["limits"] as? [JSONObject] ?? data["limits"] as? [JSONObject] ?? []
        for row in limits {
            guard let window = row["window"] as? JSONObject,
                  let duration = JSONFields.integer(window["duration"]), duration > 0, duration <= 43_200,
                  let unit = (window["timeUnit"] as? String)?.uppercased() else { continue }
            let units: [String: Int64] = ["MINUTE": 1, "HOUR": 60, "DAY": 1440, "WEEK": 10080]
            guard let factor = units[unit.replacingOccurrences(of: "TIME_UNIT_", with: "")],
                  let name = AccountProbe.periodName(duration * factor),
                  let limit = fromTotals(name, row["detail"] as? JSONObject, minutes: duration * factor) else { continue }
            windows.append(limit)
        }
        if !windows.contains(where: { $0.durationMinutes == 300 }),
           let rolling = fromRatio("Five-hour limit", "limit5h", "limit_5h", minutes: 300) { windows.append(rolling) }
        if !windows.contains(where: { $0.durationMinutes == 10_080 }),
           let weekly = fromTotals("Weekly limit", (quota["usage"] ?? data["usage"]) as? JSONObject, minutes: 10_080)
                ?? fromRatio("Weekly limit", "limit7d", "limit_7d", minutes: 10_080) { windows.append(weekly) }
        if let monthly = fromRatio("Monthly membership credits", "monthTotal", "limit_month_total", minutes: 43_200) {
            windows.append(monthly)
        }
        var seen = Set<String>()
        let planName = AccountProbe.planLabel(quota["planName"] ?? data["planName"])
        let message: String? = if windows.isEmpty {
            "Kimi Code returned no membership quota. Open Kimi Membership to view available credits."
        } else if !windows.contains(where: { $0.name == "Monthly membership credits" }) {
            "Kimi Code did not return shared monthly credits. View them in Kimi Membership."
        } else {
            nil
        }
        return Reading(windows: windows.filter { seen.insert($0.name).inserted },
                       planName: planName ?? (windows.isEmpty ? nil : "Kimi Membership"), message: message)
    }

    private static func glm(home: URL, environment: [String: String]) async throws -> Reading {
        let authentication = PlanAuthentication.selected(in: environment)
        let region = environment["ZAI_CODING_PLAN_REGION"]?.lowercased()
        let cn = region == "cn"
        let configuredHost = cn ? "open.bigmodel.cn" : "api.z.ai"
        let auth: (key: String, host: String)?
        if authentication.allowsKey, let key = AccountProbe.credential(environment["ZAI_CODING_PLAN_API_KEY"] ?? environment["ZAI_API_KEY"]) {
            auth = (key, configuredHost)
        } else if authentication.allowsKey, let key = AccountProbe.credential(environment["BIGMODEL_API_KEY"]) {
            auth = (key, "open.bigmodel.cn")
        } else if authentication.allowsAccount {
            auth = zcodeCredentials(home: home, environment: environment).flatMap { token in
                guard region == nil || (token.host != "api.z.ai") == cn else { return nil }
                return token
            }
        } else { auth = nil }
        guard let auth else { return Reading() }
        let result = try await AccountProbe.getJSON("https://\(auth.host)/api/monitor/usage/quota/limit", authorization: auth.key)
        return parseGLM(result)
    }

    private static func zcodeCredentials(home: URL, environment: [String: String]) -> (key: String, host: String)? {
        let directory = ScanContext(home: home, environment: environment).directory(".zcode", environment: "ZCODE_HOME")
        guard let bytes = try? Data(contentsOf: directory.appending(path: "cli/config.json")),
              let config = try? JSONFields.object(bytes),
              let model = (config["model"] as? [String])?.first ?? config["model"] as? String,
              let providerID = model.split(separator: "/").first.map(String.init),
              let providers = config["provider"] as? [String: JSONObject],
              let options = providers[providerID]?["options"] as? JSONObject,
              let base = options["baseURL"] as? String, let endpoint = URLComponents(string: base),
              endpoint.scheme == "https", endpoint.port == nil || endpoint.port == 443,
              endpoint.user == nil, endpoint.password == nil, let host = endpoint.host,
              ["api.z.ai", "open.bigmodel.cn", "dev.bigmodel.cn"].contains(host),
              let key = AccountProbe.credential(options["apiKey"] as? String) else { return nil }
        return (key, host)
    }

    static func parseGLM(_ result: JSONObject) -> Reading {
        let data = result["data"] as? JSONObject ?? result
        let limits = data["limits"] as? [JSONObject] ?? []
        let windows = limits.compactMap { row -> QuotaWindow? in
            guard let type = row["type"] as? String, ["TOKENS_LIMIT", "TIME_LIMIT"].contains(type) else { return nil }
            let total = AccountProbe.number(row["usage"])
            let current = AccountProbe.number(row["currentValue"])
            let remaining = AccountProbe.number(row["remaining"])
            let percent: Double?
            if let total, total > 0, let used = current ?? remaining.map({ total - $0 }) { percent = used / total * 100 }
            else { percent = AccountProbe.number(row["percentage"]) }
            let unit = JSONFields.integer(row["unit"])
            let count = JSONFields.integer(row["number"])
            let factors: [Int64: Int64] = [1: 1440, 3: 60, 5: 1, 6: 10080]
            let duration: Int64?
            if type == "TIME_LIMIT", unit == 5, count == 1 { duration = 43_200 }
            else if let unit, let factor = factors[unit], let count, count > 0, count <= Int64.max / factor { duration = count * factor }
            else { duration = nil }
            let period = AccountProbe.periodName(duration)
            let name = type == "TIME_LIMIT" ? "MCP · \(period ?? "Usage limit")" : period ?? "Token limit"
            let amount = remaining ?? current.flatMap { used in total.map { max(0, $0 - used) } }
            let amountUnit = AccountProbe.quotaUnit(row["usageUnit"] ?? row["metricUnit"] ?? row["unitName"])
            return AccountProbe.window(name, percent, row["nextResetTime"], durationMinutes: duration,
                                       remainingAmount: amount, limitAmount: total, unit: amountUnit)
        }
        return Reading(windows: windows, planName: AccountProbe.planLabel(data["planName"]))
    }

    private static func miniMax(environment: [String: String]) async throws -> Reading {
        let authentication = PlanAuthentication.selected(in: environment)
        let cn = environment["MINIMAX_REGION"]?.lowercased() == "cn"
        let keyHost = cn ? "www.minimaxi.com" : "www.minimax.io"
        let consoleHost = cn ? "platform.minimaxi.com" : "platform.minimax.io"
        let cookieHost = cn ? keyHost : consoleHost
        let model = identifier(environment["MINIMAX_MODEL"])
        let key = authentication.allowsKey ? AccountProbe.credential(environment["MINIMAX_API_KEY"]) : nil
        let cookie = authentication.allowsAccount ? cookieHeader(environment["MINIMAX_COOKIE"], requiring: "_token") : nil
        if let key {
            do {
                let result = try await AccountProbe.getJSON("https://\(keyHost)/v1/token_plan/remains", authorization: "Bearer \(key)", headers: ["Content-Type": "application/json"])
                let reading = parseMiniMax(result, model: model)
                if !reading.windows.isEmpty || cookie == nil { return reading }
            } catch {
                if cookie == nil { throw error }
            }
        }
        if let cookie {
            var headers = [
                "Cookie": cookie, "Referer": "https://\(consoleHost)/console/usage",
                "User-Agent": "Mozilla/5.0 (Macintosh; Intel Mac OS X 10.15; rv:152.0) Gecko/20100101 Firefox/152.0",
            ]
            let group = identifier(environment["MINIMAX_GROUP_ID"]) ?? cookieValue(cookie, name: "minimax_group_id_v2").flatMap(identifier)
            if let group { headers["X-Group-Id"] = group }
            let result = try await AccountProbe.getJSON("https://\(cookieHost)/v1/api/openplatform/coding_plan/remains", headers: headers)
            return parseMiniMax(result, model: model)
        }
        return Reading()
    }

    static func parseMiniMax(_ result: JSONObject, model: String?, now: Date = Date()) -> Reading {
        let data = result["data"] as? JSONObject ?? result
        if let status = (result["base_resp"] as? JSONObject)?["status_code"], JSONFields.integer(status) != 0 {
            return Reading(message: "The provider did not return account quota. Check your sign-in or API key.")
        }
        let rows = data["model_remains"] as? [JSONObject] ?? []
        let selection = model ?? "general"
        let selected = rows.first { ($0["model_name"] as? String)?.caseInsensitiveCompare(selection) == .orderedSame }
            ?? (model == nil && rows.count == 1 ? rows.first : nil)
        guard let row = selected else {
            return Reading(message: "MiniMax did not return quota for the selected model.")
        }
        func quota(_ window: String, name: String, reset: Any?, minutes: Int64) -> QuotaWindow? {
            if JSONFields.integer(row["current_\(window)_status"]) == 3 { return nil }
            let reportedRemaining = AccountProbe.number(row["current_\(window)_remaining_count"] ?? row["current_\(window)_usage_count"])
            let total = AccountProbe.number(row["current_\(window)_total_count"])
            let fromCount = total.flatMap { limit in
                reportedRemaining.flatMap { limit > 0 && (0...limit).contains($0) ? 100 * $0 / limit : nil }
            }
            let remaining = AccountProbe.number(row["current_\(window)_remaining_percent"])
                .flatMap { (0...100).contains($0) ? $0 : nil } ?? fromCount
            return AccountProbe.window(name, remaining.map { 100 - $0 }, reset, durationMinutes: minutes,
                                       remainingAmount: reportedRemaining, limitAmount: total, unit: "requests")
        }
        let weeklyReset: Any? = row["weekly_end_time"] ?? AccountProbe.number(row["weekly_remains_time"]).flatMap {
            $0 >= 0 ? now.addingTimeInterval($0 / 1000).timeIntervalSince1970 : nil
        }
        return Reading(windows: [
            quota("interval", name: "Five-hour limit", reset: row["end_time"], minutes: 300),
            quota("weekly", name: "Weekly limit", reset: weeklyReset, minutes: 10_080),
        ].compactMap { $0 }, planName: AccountProbe.planLabel(data["plan_name"] ?? row["plan_name"]))
    }

    private static func identifier(_ input: String?) -> String? {
        guard let value = AccountProbe.credential(input), value.utf8.count <= 128,
              value.range(of: #"^[A-Za-z0-9_.-]+$"#, options: .regularExpression) != nil else { return nil }
        return value
    }

    static func cookieHeader(_ input: String?, requiring name: String) -> String? {
        guard var value = input.flatMap({ try? PlanCredentials.validateSecret($0) }) else { return nil }
        if value.lowercased().hasPrefix("cookie:") { value = String(value.dropFirst(7)).trimmingCharacters(in: .whitespaces) }
        guard cookieValue(value, name: name) != nil else { return nil }
        return value
    }

    private static func cookieValue(_ cookie: String, name: String) -> String? {
        cookie.split(separator: ";").lazy.compactMap { pair -> String? in
            let parts = pair.split(separator: "=", maxSplits: 1)
            guard parts.count == 2, parts[0].trimmingCharacters(in: .whitespaces) == name else { return nil }
            return AccountProbe.credential(String(parts[1]))
        }.first
    }
}

private extension String {
    func trimmingSuffixSlash() -> String {
        String(reversed().drop(while: { $0 == "/" }).reversed())
    }
}
