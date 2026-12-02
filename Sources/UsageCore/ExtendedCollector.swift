import Foundation

/// Uses the same metadata-only readers as the portable Terminal and SSH editions.
enum ExtendedCollector {
    static let traeInternationalKey = "TOKENTRACKER_TRAE_SQLCIPHER_KEY"
    static let traeEnterpriseKeys: Set<String> = ["TOKEN_USAGE_TRAE_CN_ACCESS_TOKEN", "TOKEN_USAGE_TRAE_CN_MEMBER_ID"]
    static let localTraeKeys = traeEnterpriseKeys.union([traeInternationalKey])

    struct Reading {
        var accounts: [AccountStatus] = []
        var events: [UsageRecord] = []
        var status: [Provider: SourceStatus] = [:]
    }

    static func environment(_ context: ScanContext) -> [String: String] {
        let keys: Set<String> = [
            "PATH", "XDG_DATA_HOME", "XDG_CONFIG_HOME", "TOKEN_USAGE_DATA_DIR",
            "CLAUDE_CONFIG_DIR", "CODEX_HOME", "GROK_HOME", "CODE_HOME", "GEMINI_HOME", "GEMINI_CLI_HOME",
            "CODEBUDDY_CONFIG_DIR", "CODEBUDDY_HOME", "WORKBUDDY_HOME", "WORKBUDDY_AI_HOME",
            "OPENCODE_CONFIG_DIR", "OPENCLAW_CONFIG_PATH", "OPENCLAW_STATE_DIR", "OMP_CODING_AGENT_DIR", "OMP_HOME",
            "PI_CODING_AGENT_DIR", "PI_CONFIG_DIR", "CRAFT_CONFIG_DIR", "CLINE_DATA_DIR", "DROID_SESSIONS_DIR", "DSH_HOME",
            "KIRO_HOME", "KIRO_DB_PATH", "KIRO_CLI_DB_PATH", "HERMES_HOME", "LM_STUDIO_HOME", "UNSLOTH_STUDIO_HOME",
            "OPENSQUILLA_HOME", "OPENSQUILLA_PROFILE", "OPENSQUILLA_STATE_DIR", "OPENSQUILLA_GATEWAY_STATE_DIR",
            "COPILOT_HOME", "COPILOT_OTEL_FILE_EXPORTER_PATH", "KILO_DB", "GOOSE_PATH_ROOT",
            "QODER_HOME", "QODER_LOG_ROOT", "QODER_DB_PATH", "QODER_CN_HOME", "QODER_CN_LOG_ROOT", "QODER_CN_DB_PATH",
            "CLAUDE_SCIENCE_HOME", "CLAUDE_SCIENCE_DB_PATH",
            "TOKENTRACKER_ACODE_HOME", "TOKENTRACKER_ANYTHINGLLM_DB", "TOKENTRACKER_CLINE_SESSIONS_DIR",
            "TOKENTRACKER_COMMANDCODE_HOME", "TOKENTRACKER_COPILOT_APP_DB", "TOKENTRACKER_COPILOT_SESSION_STORE_DB",
            "TOKENTRACKER_DEEPAI_CODE_USERDATA", "TOKENTRACKER_DEVIN_DB", "TOKENTRACKER_DUMATE_HOME", "TOKENTRACKER_GOOSE_DB",
            "TOKENTRACKER_KILOCODE_ROOTS", "TOKENTRACKER_LMSTUDIO_HOME", "TOKENTRACKER_MIMO_DB", "TOKENTRACKER_MINIMAX_HOME",
            "TOKENTRACKER_MUSE_HOME", "TOKENTRACKER_OMO_AGENT_DIR", "TOKENTRACKER_OMP_AGENT_DIR", "TOKENTRACKER_OPENSQUILLA_DB",
            "TOKENTRACKER_PRIME_AGENT_DIR", "TOKENTRACKER_REASONIX_HOME", "TOKENTRACKER_UNSLOTH_DB", "TOKENTRACKER_ZED_DB",
            "TOKENTRACKER_TRAE_HOME", "TOKENTRACKER_TRAE_DB",
        ]
        return context.environment.filter { keys.contains($0.key) }
    }

    static func invoke(_ payload: Data, paths: AppPaths, traeCredentials: [String: String] = [:]) throws -> ProcessCapture.Result {
        let fileManager = FileManager.default
        var subprocessEnvironment = ProcessInfo.processInfo.environment.filter { !localTraeKeys.contains($0.key) }
        if let executable = RustCollector.executableURL { subprocessEnvironment["TOKEN_USAGE_FRONTEND"] = executable.path }
        for (key, value) in traeCredentials where localTraeKeys.contains(key) { subprocessEnvironment[key] = value }
        let executable = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL.resolvingSymlinksInPath()
        let companions = [executable.deletingLastPathComponent().appending(path: "RemoteAgent"), Bundle.main.resourceURL?.appending(path: "RemoteAgent"), paths.dataDirectory.appending(path: "RemoteAgent")]
        let helper = companions.compactMap { $0?.appending(path: "token-usage-scan") }.first { fileManager.isExecutableFile(atPath: $0.path) }
        let script = [Bundle.main.resourceURL?.appending(path: "RemoteAgent"), paths.dataDirectory.appending(path: "RemoteAgent"),
                      URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appending(path: "remote")]
            .compactMap { $0?.appending(path: "extended_scan.py") }.first { fileManager.fileExists(atPath: $0.path) }
        if let helper {
            return try ProcessCapture.runBlocking(helper, arguments: [], timeout: 100, stdin: payload, environment: subprocessEnvironment)
        } else if let script, let python = ["/opt/homebrew/bin/python3", "/opt/local/bin/python3", "/usr/local/bin/python3", "/usr/bin/python3"].first(where: { fileManager.isExecutableFile(atPath: $0) }) {
            return try ProcessCapture.runBlocking(URL(filePath: python), arguments: ["-B", script.path], timeout: 100,
                                                  stdin: payload, environment: subprocessEnvironment)
        } else { throw UsageError.operation("The source reader is unavailable.") }
    }

    static func read(_ providers: [Provider], quotas: [Provider] = [], discovering: [Provider] = [], settings: AppSettings,
                     context: ScanContext, paths: AppPaths) -> Reading {
        let reading = Set(providers)
        let readingQuota = Set(quotas)
        let discovering = Set(discovering)
        let tracked = reading.union(readingQuota).union(discovering).filter { settings.sourcePreference(for: $0).mode != .removed }
        guard !tracked.isEmpty else { return Reading() }

        // Transmit only local directory overrides that the readers honor. No API or authentication environment is needed.
        let sources: [[String: Any]] = tracked.sorted { $0.rawValue < $1.rawValue }.map { id in
            var request: [String: Any] = ["id": id.rawValue, "read": reading.contains(id), "quota": readingQuota.contains(id),
                                          "installedOnly": discovering.contains(id) && !reading.contains(id)]
            if let path = settings.sourcePreference(for: id).path { request["path"] = path }
            return request
        }
        var results = Reading()
        do {
            var optIn: Set<String> = reading.contains(.trae) && tracked.contains(.trae) ? [traeInternationalKey] : []
            if reading.contains(.traeCN) && tracked.contains(.traeCN) { optIn.formUnion(traeEnterpriseKeys) }
            let payload = try JSONSerialization.data(withJSONObject: ["home": context.home.path, "environment": environment(context), "sources": sources])
            let response = try invoke(payload, paths: paths, traeCredentials: context.environment.filter { optIn.contains($0.key) })
            guard response.status == 0, let data = try? CollectorBatchEntry.decode(response.output) else {
                throw UsageError.operation("The source reader did not return usage.")
            }
            for id in tracked {
                let showStatus = reading.contains(id) || discovering.contains(id)
                guard let row = data[id.rawValue], row.provider == id else {
                    if showStatus { results.status[id] = unavailable(id) }
                    continue
                }
                if readingQuota.contains(id), let account = row.quota, account.provider == id { results.accounts.append(account) }
                guard showStatus else { continue }
                guard let files = row.files, files >= 0, let failures = row.failures, failures >= 0,
                      let detected = row.detected, let records = row.records
                else {
                    results.status[id] = unavailable(id)
                    continue
                }
                let count = results.events.count
                if reading.contains(id) { results.events.append(contentsOf: records.lazy.filter { $0.provider == id }) }
                results.status[id] = SourceStatus(provider: id, files: files, failures: failures,
                                                  events: results.events.count - count, note: row.note, detected: detected)
            }
        } catch {
            for id in tracked where (reading.contains(id) || discovering.contains(id)) && results.status[id] == nil {
                results.status[id] = unavailable(id)
            }
        }
        return results
    }

    private static func unavailable(_ provider: Provider) -> SourceStatus {
        SourceStatus(provider: provider, files: 0, failures: 1, events: 0, note: "The source reader is unavailable.")
    }
}

/// Both the bundled reader and an SSH collector return a dictionary keyed by tool.
/// A malformed entry must not discard successful readings from the same batch.
struct CollectorBatchEntry: Decodable {
    let records: [UsageRecord]?
    let provider: Provider?
    let failures: Int?
    let files: Int?
    let detected: Bool?
    let note: String?
    let quota: AccountStatus?

    private enum CodingKeys: CodingKey { case records, provider, failures, files, detected, note, quota }

    init(from decoder: Decoder) throws {
        let entry = try? decoder.container(keyedBy: CodingKeys.self)
        let rows = try? entry?.decode([UsageRecord].self, forKey: .records)
        records = rows?.allSatisfy(\.isValid) == true ? rows : nil
        provider = try? entry?.decodeIfPresent(Provider.self, forKey: .provider)
        failures = try? entry?.decodeIfPresent(Int.self, forKey: .failures)
        files = try? entry?.decodeIfPresent(Int.self, forKey: .files)
        detected = try? entry?.decodeIfPresent(Bool.self, forKey: .detected)
        note = try? entry?.decodeIfPresent(String.self, forKey: .note)
        quota = try? entry?.decodeIfPresent(AccountStatus.self, forKey: .quota)
    }

    static func decode(_ data: Data) throws -> [String: Self] {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { reader in
            // Quota dates use Swift's reference date. Usage records use the interchange timestamp.
            switch reader.codingPath.last?.stringValue {
            case "checkedAt", "resetsAt": return try Date(from: reader)
            default: return try Interchange.timestamp(from: reader)
            }
        }
        return try decoder.decode([String: Self].self, from: data)
    }
}
