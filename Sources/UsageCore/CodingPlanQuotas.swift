import Foundation

enum CodingPlanQuotaProbe {
    struct Reading: Decodable {
        var windows: [QuotaWindow] = []
        var planName: String? = nil
        var message: String? = nil
        var hostIdentityKey: String? = nil
    }

    private static func request(_ provider: Provider, action: String, home: URL, environment: [String: String]) throws -> Data {
        let variables: [String] = switch provider {
        case .antigravity: ["ANTIGRAVITY_CLI_DIR", "AGY_ACCOUNT", "AGY_ADC_AUTH", "GOOGLE_APPLICATION_CREDENTIALS", "GOOGLE_GENAI_USE_VERTEXAI", "GEMINI_API_KEY", "GOOGLE_API_KEY", "XDG_CONFIG_HOME", "XDG_DATA_HOME"]
        case .grok: ["GROK_HOME", "XAI_API_KEY", "XDG_CONFIG_HOME", "XDG_DATA_HOME"]
        case .cursor: ["CURSOR_USAGE_COOKIE", "TOKEN_USAGE_CURSOR_SUBJECT", "TOKEN_USAGE_CURSOR_PLAN"]
        case .claude: ["TOKEN_USAGE_CLAUDE_SESSION", "CLAUDE_CODE_OAUTH_TOKEN", "CLAUDE_CONFIG_DIR", "TOKEN_USAGE_DATA_DIR", "ANTHROPIC_BASE_URL", "ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN"]
        case .kimi: ["KIMI_CODE_BASE_URL", "KIMI_CODE_API_KEY", "KIMI_API_KEY", "KIMI_CODE_HOME", "KIMI_SHARE_DIR", "KIMI_HOME", "KIMI_CODE_OAUTH_HOST", "KIMI_OAUTH_HOST"]
        case .zcode: ["ZAI_CODING_PLAN_REGION", "ZAI_CODING_PLAN_API_KEY", "ZAI_API_KEY", "BIGMODEL_API_KEY", "ZCODE_HOME"]
        case .minimax: ["MINIMAX_REGION", "MINIMAX_MODEL", "MINIMAX_API_KEY", "MINIMAX_COOKIE", "MINIMAX_GROUP_ID"]
        case .opencode: ["XDG_DATA_HOME", "OPENCODE_AUTH_CONTENT", "OPENCODE_GO_API_KEY", "OPENCODE_API_KEY", "OPENCODE_GO_COOKIE", "OPENCODE_GO_WORKSPACE_ID"]
        default: []
        }
        let scoped = variables + [PlanAuthentication.environmentKey, AccountProfiles.authenticationEnvironment]
        let runtime = Set(["HOME", "PATH", "TMPDIR", "LANG", "CARGO", "CARGO_HOME", "RUSTUP_HOME", "HTTP_PROXY", "HTTPS_PROXY", "NO_PROXY", "http_proxy", "https_proxy", "no_proxy"])
        var processEnvironment = ProcessInfo.processInfo.environment.filter { runtime.contains($0.key) }
        for name in scoped { processEnvironment[name] = environment[name] }
        if action == "cli" {
            processEnvironment["TOKEN_USAGE_PROVIDER_HOME"] = environment["HOME"]
            processEnvironment["TOKEN_USAGE_PROVIDER_CF_HOME"] = environment["CFFIXED_USER_HOME"]
            if let path = environment["PATH"] { processEnvironment["PATH"] = path }
        }
        guard let executable = RustCollector.executableURL else { throw UsageError.operation("The quota collector is unavailable.") }
        let result = try ProcessCapture.runBlocking(executable, arguments: ["__plan-quota", provider.rawValue, action, home.path],
                                                    timeout: executable.lastPathComponent == "run-rust-core.sh" ? 300 : 40,
                                                    stdin: nil, environment: processEnvironment)
        guard result.status == 0 else { throw UsageError.operation("Unable to read account quota.") }
        return result.output
    }

    static func claudeUsesAPIRoute(directory: URL, environment: [String: String]) -> Bool {
        guard let data = try? request(.claude, action: "gateway", home: directory, environment: environment) else { return false }
        return (try? JSONDecoder().decode(Bool.self, from: data)) == true
    }

    static func parse(_ provider: Provider, _ result: JSONObject, model: String? = nil, now: Date = Date()) -> Reading {
        var request: JSONObject = ["result": result, "now": now.timeIntervalSince1970]
        if let model { request["model"] = model }
        guard let input = try? JSONSerialization.data(withJSONObject: request),
              let output = RustCollector.run(["__plan-quota", provider.rawValue, "parse"], stdin: input) else { return Reading() }
        return (try? JSONDecoder().decode(Reading.self, from: output)) ?? Reading()
    }

    static func parseKimi(_ result: JSONObject) -> Reading { parse(.kimi, result) }
    static func parseGLM(_ result: JSONObject) -> Reading { parse(.zcode, result) }
    static func parseOpenCode(_ result: JSONObject) -> Reading { parse(.opencode, result) }
    static func parseMiniMax(_ result: JSONObject, model: String?, now: Date = Date()) -> Reading {
        parse(.minimax, result, model: model, now: now)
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
