import Darwin
import Foundation
import UsageCore

@main
struct TokenUsageCLI {
    static func main() async {
        let arguments = Array(CommandLine.arguments.dropFirst())
        let dataDirectory = ProcessInfo.processInfo.environment["TOKEN_USAGE_DATA_DIR"]
            .flatMap { $0.isEmpty ? nil : URL(filePath: ($0 as NSString).expandingTildeInPath, directoryHint: .isDirectory) }
        let engine = UsageEngine(paths: AppPaths(dataDirectory: dataDirectory))
        var language = AppLanguage.english
        do {
            if arguments == ["cursor-hooks", "record"] {
                try CursorHooks.recordFromStandardInput()
                print("{}")
                return
            }
            language = try await engine.loadSettings().language
            let cli = Terminal(engine: engine, language: language)
            try await cli.run(arguments)
        } catch {
            let prefix = language.text("Error", "错误")
            FileHandle.standardError.write(Data("\(prefix) · \(Terminal.safe(error.localizedDescription))\n".utf8))
            exit(1)
        }
    }
}

private struct Terminal {
    let engine: UsageEngine
    let language: AppLanguage

    func run(_ arguments: [String]) async throws {
        if arguments.first == "__prepare-rust-report" {
            try await prepareRustReport(Array(arguments.dropFirst()))
            return
        }
        let knownCommands = [
            "overview", "sessions", "models", "speed", "sources", "accounts", "refresh", "scan", "watch", "settings",
            "pricing", "updates", "remote", "import", "export", "capture", "cursor-usage", "cursor-hooks",
            "account", "plan", "help", "version",
        ]
        let command: String
        let rest: [String]
        if let first = arguments.first, knownCommands.contains(first) || first == "--version" {
            command = first
            rest = Array(arguments.dropFirst())
        } else if arguments.first?.hasPrefix("-") == true || arguments.isEmpty {
            command = "overview"
            rest = arguments
        } else {
            throw failure("Unknown command. Run token-usage help.", "未知命令，请运行 token-usage help。")
        }
        if command == "help" {
            if let topic = rest.first {
                commandHelp(helpTopic(topic, subcommand: rest.dropFirst().first))
            } else {
                help()
            }
            return
        }
        if rest.prefix(while: { $0 != "--" }).contains(where: { $0 == "--help" || $0 == "-h" }) {
            if arguments.first?.hasPrefix("-") == true {
                help()
            } else {
                commandHelp(helpTopic(command, subcommand: rest.first))
            }
            return
        }

        switch command {
        case "version", "--version":
            print("token-usage \(UpdateFeed.version)")
        case "overview", "sessions", "models":
            let query = try Query(rest, language: language, allowSorting: command == "models")
            let snapshot = try await usageSnapshot(query, includeQuota: command == "overview")
            try report(command, snapshot: snapshot, query: query)
        case "speed":
            if rest.contains("--live") {
                let options = rest.filter { $0 != "--live" && $0 != "--follow" }
                try await liveOutputSpeed(Query(options, language: language, allowedOptions: ["--provider", "--model", "--session", "--json"]),
                                          follow: rest.contains("--follow"))
            } else {
                try await outputSpeed(Query(rest, language: language))
            }
        case "sources":
            try await manageSources(rest)
        case "accounts":
            let query = try Query(rest, language: language)
            let scope: UsageEngine.CheckKind = .quota
            let snapshot = if query.cached {
                try await engine.load()
            } else {
                try await engine.tick(force: true, provider: query.provider, fetch: scope)
            }
            try accounts(snapshot, provider: query.provider, json: query.json)
        case "scan":
            let query = try Query(rest, language: language)
            let snapshot = try await engine.tick(force: true, provider: query.provider, fetch: .all)
            try report("overview", snapshot: snapshot, query: query)
        case "refresh":
            let query = try Query(rest, language: language, allowedOptions: ["--provider", "--json"])
            let snapshot = try await engine.tick(force: true, provider: query.provider, fetch: .all, checkPricing: false)
            try report("overview", snapshot: snapshot, query: query, includeReadings: true)
        case "watch":
            try await watch(Query(rest, language: language))
        case "account":
            if let status = try await AccountCommands(engine: engine, language: language).accounts(rest), status != 0 {
                exit(status)
            }
        case "plan":
            try await AccountCommands(engine: engine, language: language).plans(rest)
        case "cursor-usage":
            try await cursorUsage(rest)
        case "cursor-hooks":
            try cursorHooks(rest)
        case "settings":
            try await settings(rest)
        case "pricing":
            try await pricing(rest)
        case "updates":
            try await updates(rest)
        case "remote":
            try await remote(rest)
        case "import":
            try await importUsage(rest)
        case "export":
            try await exportUsage(rest)
        case "capture":
            try await capture(rest)
        default:
            break
        }
    }

    private struct Query {
        var provider: Provider?
        var model: String?
        var search = ""
        var session: String?
        var since: Date?
        var until: Date?
        var json = false
        var cached = false
        var watchEvery = 5
        var sortBy: ModelUsageSort = .tokens
        var ascending: Bool?

        init(_ arguments: [String], language: AppLanguage, allowedOptions: Set<String>? = nil, allowSorting: Bool = false) throws {
            if arguments.contains("--days") && (arguments.contains("--from") || arguments.contains("--until")) {
                throw UsageError.invalidData(language.text("Choose a preset or a date range.", "请选择预设时间或自定义范围。"))
            }
            var args = arguments.makeIterator()
            func value(_ option: String) throws -> String {
                guard let value = args.next() else {
                    throw UsageError.invalidData(language.text("Missing value for \(option).", "\(option) 缺少参数。"))
                }
                return value
            }
            while let argument = args.next() {
                if let allowedOptions, !allowedOptions.contains(argument) {
                    throw UsageError.invalidData(language.text("Unknown option \(argument).", "未知选项 \(argument)。"))
                }
                switch argument {
                case "--sort" where allowSorting:
                    guard let sort = ModelUsageSort(rawValue: try value(argument)) else {
                        throw UsageError.invalidData(language.text("Choose tokens, cost, cacheHitRate, name, or recent.",
                                                                   "请选择 tokens、cost、cacheHitRate、name 或 recent。"))
                    }
                    sortBy = sort
                case "--ascending" where allowSorting, "--descending" where allowSorting:
                    let direction = argument == "--ascending"
                    if let ascending, ascending != direction {
                        throw UsageError.invalidData(language.text("Choose one sort direction.", "请选择一个排序方向。"))
                    }
                    ascending = direction
                case "--provider":
                    provider = try Terminal.provider(value(argument), language: language)
                case "--model":
                    model = try value(argument)
                case "--search":
                    search = try value(argument)
                case "--session":
                    session = try value(argument)
                case "--from", "--until":
                    let raw = try value(argument)
                    let date = DateFormatter()
                    date.locale = Locale(identifier: "en_US_POSIX")
                    date.calendar = Calendar(identifier: .gregorian)
                    date.timeZone = .current
                    date.dateFormat = "yyyy-MM-dd"
                    let day = date.date(from: raw).flatMap { date.string(from: $0) == raw ? $0 : nil }
                    guard let bound = day ?? (try? Date(raw, strategy: .iso8601)) ?? (try? Date(raw, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true))) else {
                        throw UsageError.invalidData(language.text("Enter YYYY-MM-DD or an ISO 8601 timestamp with a timezone.", "请输入 YYYY-MM-DD 或带时区的 ISO 8601 时间。"))
                    }
                    if argument == "--from" { since = bound } else { until = bound }
                case "--days":
                    let raw = try value(argument)
                    guard let days = Int(raw), (1...36_500).contains(days) else {
                        throw UsageError.invalidData(language.text("Days must be an integer from 1 to 36500.", "天数必须是 1 到 36500 之间的整数。"))
                    }
                    since = Calendar.current.date(byAdding: .day, value: -days, to: Date())
                case "--every":
                    let raw = try value(argument)
                    guard let seconds = Int(raw), (1...60).contains(seconds) else {
                        throw UsageError.invalidData(language.text("Watch display interval must be 1–60 seconds.", "监视显示间隔必须为 1 至 60 秒。"))
                    }
                    watchEvery = seconds
                case "--json":
                    json = true
                case "--cached":
                    cached = true
                default:
                    throw UsageError.invalidData(language.text("Unknown option \(argument).", "未知选项 \(argument)。"))
                }
            }
            if let since, let until, since >= until { throw UsageError.invalidData(language.text("The start must precede the end.", "开始时间需早于结束时间。")) }
        }

        func records(in snapshot: UsageSnapshot) -> [UsageRecord] {
            let rows = snapshot.filtered(provider: provider, model: model, search: search, since: since, until: until).filter {
                snapshot.settings.tracksCLIUsage($0.provider, on: $0.origin.map(UsageOrigin.remote) ?? .local)
            }
            guard let session else { return rows }
            return ConversationUsage.matching(sessionID: session, records: rows, inventory: snapshot.conversationInventory).records
        }
    }

    private struct Rollup: Encodable {
        let name: String
        let provider: Provider?
        let modelVendor: String?
        let conversationID: String?
        let origin: String?
        let source: String?
        let project: String?
        let latest: Date?
        let usage: UsageSummary
        let members: [String]?
        let models: [Rollup]?

        init(
            _ name: String, provider: Provider? = nil, modelVendor: String? = nil, conversationID: String? = nil,
            origin: String? = nil, source: String? = nil, project: String? = nil, latest: Date? = nil,
            usage: UsageSummary, models: [Rollup]? = nil, members: [String]? = nil
        ) {
            self.name = name
            self.provider = provider
            self.modelVendor = modelVendor
            self.conversationID = conversationID
            self.origin = origin
            self.source = source
            self.project = project
            self.latest = latest
            self.usage = usage
            self.models = models
            self.members = members
        }
    }

    private struct ModelKey: Hashable {
        let provider: Provider
        let model: String?
        let vendor: String?
    }

    private func usageSnapshot(_ query: Query, includeQuota: Bool = false) async throws -> UsageSnapshot {
        if query.cached { return try await engine.load() }
        return try await engine.tick(provider: query.provider, fetch: includeQuota ? .all : .usage)
    }

    private func prepareRustReport(_ arguments: [String]) async throws {
        guard let mode = arguments.first, mode == "overview" || mode == "usage" else {
            throw UsageError.invalidData("Choose a supported Terminal report.")
        }
        let text = arguments.contains("--text")
        let options = arguments.dropFirst().filter { $0 != "--text" }
        let query = try Query(Array(options), language: language, allowedOptions: ["--provider", "--cached"])
        let overview = mode == "overview"
        let snapshot = try await usageSnapshot(query, includeQuota: overview)
        let quotas = overview ? planAccounts(snapshot, provider: query.provider) : []
        struct Preparation: Encodable {
            let planQuota: [PlanAllowance]
            let quotaText: String
        }
        try writeJSON(Preparation(planQuota: quotas.map(PlanAllowance.init),
                                  quotaText: text ? quotaDescription(quotas) : ""), compact: true)
    }

    private func outputSpeed(_ query: Query) async throws {
        let snapshot = try await usageSnapshot(query)
        let exclusions = UsageSourceExclusions(snapshot: snapshot, settings: snapshot.settings)
        let rows = query.records(in: snapshot).filter { exclusions.includes($0.provider, origin: $0.origin) }
        let speed = OutputTokenSpeed(rows)
        if query.json { try writeJSON(speed); return }
        print(language.text("Recorded output token speed", "已记录的输出 Token 速度"))
        let unit = language.text("tokens/min", "Token/分钟")
        let format = FloatingPointFormatStyle<Double>.number.precision(.fractionLength(0...1)).locale(language.locale)
        if let average = speed.average, let peak = speed.peak {
            print(language.text("Average per active minute", "活跃分钟平均") + " · " + average.formatted(format) + " " + unit)
            print(language.text("Peak minute", "峰值分钟") + " · " + peak.tokens.formatted(format) + " " + unit + " · " + peak.start.ISO8601Format())
        } else {
            print(language.text("No timed output usage in this view.", "当前视图没有带时间的输出用量。"))
        }
        if speed.missingEvents > 0 {
            print(language.text("Incomplete records", "不完整记录") + " · " + speed.missingEvents.formatted())
        }
    }

    private func liveOutputSpeed(_ query: Query, follow: Bool) async throws {
        let interval = try await engine.loadSettings().liveSpeedInterval
        var observer = LiveOutputSpeed.Observer()
        repeat {
            let rows = try await engine.liveOutputRecords(provider: query.provider).filter {
                (query.model == nil || $0.model?.localizedCaseInsensitiveCompare(query.model ?? "") == .orderedSame)
                    && (query.session == nil || $0.conversationID == query.session || $0.parentConversationID == query.session)
            }
            let sample = observer.sample(rows, at: .now, interval: interval)
            if query.json {
                try writeJSON(sample)
            } else if sample.sessions.isEmpty {
                print(language.text("Waiting for a CLI to report output…", "等待 CLI 报告输出…"))
            } else {
                let format = FloatingPointFormatStyle<Double>.number.precision(.fractionLength(0...2)).locale(language.locale)
                let unit = language.text(" tokens/s", " Token/秒")
                print(language.text("Live CLI output", "CLI 实时输出") + " · " + sample.tokensPerSecond.formatted(format) + unit)
                for row in sample.sessions {
                    let rate = (row.output / Double(sample.windowSeconds)).formatted(format)
                    print([row.provider.name, row.model, row.title ?? row.conversationID, row.origin, rate + unit]
                        .compactMap { $0 }.map(Self.safe).joined(separator: " · "))
                }
            }
            if follow { try await Task.sleep(for: .seconds(interval)) }
        } while follow
    }

    private func report(
        _ command: String, snapshot: UsageSnapshot, query: Query, includeReadings: Bool = false
    ) throws {
        let overview = command == "overview"
        func includes(_ provider: Provider) -> Bool {
            snapshot.settings.sourcePreference(for: provider).mode != .removed
                && (query.provider == nil || provider == query.provider)
        }
        let queriedRecords = query.records(in: snapshot)
        let records = overview ? queriedRecords.filter { includes($0.provider) } : queriedRecords
        let pricing = snapshot.pricing
        var summaryRecords = records
        let rows: [Rollup]
        let title: String
        switch command {
        case "sessions":
            title = language.text("Conversation usage", "对话用量")
            // Parent metadata can be outside the selected date or model.
            // group() emits only families with measured records in this query.
            let inventory = snapshot.conversationInventory
            let conversations = ConversationUsage.group(records, inventory: inventory)
            summaryRecords = conversations.flatMap(\.records)
            rows = conversations.map { group in
                Rollup(
                    group.title, provider: group.id.provider, conversationID: group.id.conversationID,
                    origin: group.id.origin, source: group.source, project: group.project, latest: group.latest,
                    usage: UsageSummary(group.records, pricing: pricing),
                    models: modelRollups(group.records, pricing: pricing), members: group.members.map(\.conversationID)
                )
            }
        case "models":
            title = language.text("Model usage", "模型用量")
            rows = modelRollups(records, pricing: pricing, by: query.sortBy, ascending: query.ascending)
        default:
            title = language.text("Usage overview", "用量概览")
            let groups = Dictionary(grouping: records, by: \.provider)
            rows = snapshot.settings.orderedProviders.compactMap { provider in
                guard let events = groups[provider] else { return nil }
                return Rollup(provider.name, provider: provider, usage: UsageSummary(events, pricing: pricing))
            }
        }

        let quotaPreference = snapshot.settings.menuBar.quotaWindowPreference
        let displayAccounts = (overview || includeReadings) ? snapshot.accounts.filter { includes($0.provider) }
            .map { $0.prioritizingQuotaWindows(quotaPreference) } : []
        let quotas = overview ? snapshot.settings.trackedQuotaAccounts(in: displayAccounts) : []
        let totals = UsageSummary(summaryRecords, pricing: pricing)
        if query.json {
            struct Report: Encodable {
                let summary: UsageSummary
                let rows: [Rollup]
                let planQuota: [PlanAllowance]?
                let sources: [SourceStatus]?
                let accounts: [AccountStatus]?
                let remote: [String: String]?
            }
            try writeJSON(Report(
                summary: totals, rows: rows, planQuota: command == "overview" ? quotas.map(PlanAllowance.init) : nil,
                sources: includeReadings ? snapshot.sources.filter { includes($0.provider) } : nil,
                accounts: includeReadings ? displayAccounts : nil,
                remote: includeReadings ? snapshot.remoteStatus : nil
            ))
            return
        }

        var seenColumns: Set<ModelUsageSort> = []
        let columns = command == "models" ? (snapshot.settings.modelUsageColumns ?? [])
            .compactMap(ModelUsageSort.init(rawValue:)).filter { seenColumns.insert($0).inserted } : []
        print(title)
        let summary = columns.isEmpty ? metricLine(totals) : columns.compactMap { usageMetric($0, totals) }.joined(separator: " · ")
        if !summary.isEmpty { print(summary) }
        if rows.isEmpty {
            print(language.text("No usage records match this view.", "暂无符合筛选条件的用量记录。"))
        }
        for row in rows {
            if !columns.isEmpty {
                print("  " + columns.compactMap { modelColumn($0, row) }.joined(separator: " · "))
                continue
            }
            printRollup(row, indent: "  ", includeProvider: command != "overview")
            for model in row.models ?? [] {
                printRollup(model, indent: "    ", includeProvider: false)
            }
        }
        if !quotas.isEmpty, !includeReadings {
            print(quotaDescription(quotas), terminator: "")
        }
        if includeReadings {
            print("\n" + language.text("Usage sources", "用量来源"))
            try sources(snapshot, provider: query.provider, json: false, includeRemoved: false)
            print("\n" + language.text("Account quota", "账户配额"))
            try accounts(snapshot, provider: query.provider, json: false, includeRemoved: false)
        }
    }

    private func modelRollups(
        _ records: [UsageRecord], pricing: PricingCatalog, by field: ModelUsageSort = .tokens, ascending: Bool? = nil
    ) -> [Rollup] {
        let models = Dictionary(grouping: records) {
            ModelKey(provider: $0.provider, model: $0.model, vendor: $0.modelVendor)
        }
        let sorted = models.map { key, events in
            let summary = UsageSummary(events, pricing: pricing)
            let latest = events.lazy.compactMap(\.timestamp).max()
            let value = ModelUsageSortValue(name: key.model, provider: key.provider, vendor: key.vendor,
                                            summary: summary, latest: latest)
            let row = Rollup(key.model ?? "Unknown model", provider: key.provider, modelVendor: key.vendor,
                             latest: latest, usage: summary)
            return (value, row)
        }.sorted { $0.0.precedes($1.0, by: field, ascending: ascending ?? field.defaultAscending) }
        return sorted.map { $0.1 }
    }

    private func printRollup(_ row: Rollup, indent: String, includeProvider: Bool) {
        let name = row.name == "Unknown model" ? language.text("Unknown model", "未知模型") : Self.safe(row.name)
        let nameDetails = [
            name,
            includeProvider ? row.provider?.name : nil,
            row.modelVendor.map(Self.safe),
            row.origin.map(Self.safe),
            row.source == "ide" ? language.text("IDE", "IDE") : row.source.map(Self.safe),
        ].compactMap { $0 }
        print(indent + nameDetails.joined(separator: " · "))
        if let id = row.conversationID {
            let metadata = [id, row.project, row.latest?.ISO8601Format()].compactMap { $0 }.map(Self.safe)
            print(indent + "  " + metadata.joined(separator: " · "))
        }
        if let children = row.members?.filter({ $0 != row.conversationID }), !children.isEmpty {
            print(indent + "  " + language.text("Agent IDs", "子代理 ID") + " · " + children.map(Self.safe).joined(separator: ", "))
        }
        print(indent + "  " + metricLine(row.usage))
    }

    private func metricLine(_ usage: UsageSummary) -> String {
        let columns: [ModelUsageSort] = [.tokens, .input, .output, .cacheHit, .cacheHitRate, .cacheMiss, .cacheWrite,
                                        .cacheTokens, .reasoning, .cost, .events]
        return columns.compactMap { usageMetric($0, usage) }.joined(separator: " · ")
    }

    private func usageMetric(_ column: ModelUsageSort, _ usage: UsageSummary) -> String? {
        switch column {
        case .tokens: language.text("Tokens", "Token") + " " + usage.total.text
        case .input: language.text("Input", "输入") + " " + usage.input.text
        case .output: language.text("Output", "输出") + " " + usage.output.text
        case .cacheHit: language.text("Cache hit", "缓存命中") + " " + usage.cacheHit.text
        case .cacheHitRate:
            language.text("Cache hit rate", "缓存命中率") + " " + (usage.cacheHitRate.map {
                $0.formatted(.percent.precision(.fractionLength(0...2)).locale(language.locale))
                    + (usage.cacheHitRateEvents < usage.eventCount ? " +" : "")
            } ?? "—")
        case .cacheMiss: language.text("Cache miss", "未命中缓存") + " " + usage.cacheMiss.text
        case .cacheWrite: language.text("Cache write", "缓存写入") + " " + usage.cacheWrite.text
        case .cacheTokens: language.text("Cache tokens", "缓存 Token") + " " + usage.cacheTokens.text
        case .reasoning: language.text("Reasoning", "推理") + " " + usage.reasoning.text
        case .cost: language.text("Estimated cost", "预估成本") + " " + usage.cost.text
        case .events: language.text("Requests", "请求") + " " + usage.eventCount.formatted()
        case .name, .recent: nil
        }
    }

    private func modelColumn(_ column: ModelUsageSort, _ row: Rollup) -> String? {
        switch column {
        case .name:
            let name = row.name == "Unknown model" ? language.text("Unknown model", "未知模型") : Self.safe(row.name)
            let identity = [name, row.provider?.name, row.modelVendor.map(Self.safe)].compactMap { $0 }.joined(separator: " / ")
            return language.text("Model", "模型") + " " + identity
        case .recent:
            return language.text("Last used", "最近使用") + " " + (row.latest?.ISO8601Format() ?? "—")
        default:
            return usageMetric(column, row.usage)
        }
    }

    private func manageSources(_ arguments: [String]) async throws {
        if let action = arguments.first, ["add", "remove", "restore", "path", "hooks", "notify"].contains(action) {
            guard arguments.count >= 2 else { throw failure("Specify a source.", "请选择一个来源。") }
            let id = try Self.provider(arguments[1], language: language)
            let path = arguments.count == 3 ? arguments[2] : nil
            if action == "hooks" || action == "notify" {
                guard action == "notify" ? (2...3).contains(arguments.count) : (path.map { ["status", "enable", "disable"].contains($0) } ?? false) else {
                    throw failure("Choose status, enable or disable.", "请选择 status、enable 或 disable。")
                }
                print(try await engine.sourceHook(id, action: action == "notify" ? "notify" : (path ?? "status")))
                return
            }
            guard arguments.count == 2 || (["add", "path"].contains(action) && arguments.count == 3),
                  action != "path" || path != nil else { throw failure("Check the source arguments.", "请检查来源参数。") }
            _ = try await engine.updateSettings { settings in
                switch action {
                case "add": try settings.setSource(id, mode: .added, path: path)
                case "remove": try settings.setSource(id, mode: .removed)
                case "restore": settings.restoreSource(id)
                default: try settings.setSource(id, mode: settings.sourcePreference(for: id).mode, path: path)
                }
            }
            print(language.text("Settings saved.", "设置已保存。"))
            return
        }
        let all = arguments.contains("--all")
        let query = try Query(arguments.filter { $0 != "--all" }, language: language,
                              allowedOptions: ["--provider", "--search", "--cached", "--json"])
        let snapshot = try await (query.cached ? engine.load() : engine.tick(force: true, provider: query.provider, fetch: .usage))
        try sources(snapshot, provider: query.provider, json: query.json, all: all, search: query.search)
    }

    private func sources(_ snapshot: UsageSnapshot, provider: Provider?, json: Bool, all: Bool = false, search: String = "",
                         includeRemoved: Bool = true) throws {
        let available = all || provider != nil ? snapshot.settings.orderedProviders : snapshot.settings.activeSources(in: snapshot)
        let detected = snapshot.detectedSources()
        let known = Dictionary(uniqueKeysWithValues: snapshot.sources.map { ($0.provider, $0) })
        let entries = available.filter {
            (includeRemoved || snapshot.settings.sourcePreference(for: $0).mode != .removed)
                && (provider == nil || $0 == provider) && SourceCatalog.matches($0, query: search)
        }.map { id in
            known[id] ?? SourceStatus(provider: id, files: 0, failures: 0, events: 0, note: nil, detected: detected.contains(id))
        }
        if json {
            struct Report: Encodable {
                let sources: [SourceStatus]
                let preferences: [String: SourcePreference]
                let remote: [String: String]
            }
            try writeJSON(Report(sources: entries, preferences: Dictionary(uniqueKeysWithValues: entries.map { ($0.provider.rawValue, snapshot.settings.sourcePreference(for: $0.provider)) }), remote: snapshot.remoteStatus))
            return
        }
        if entries.isEmpty { print(language.text("No source checks in this process.", "当前进程尚未检查数据源。")) }
        for item in entries {
            let status = switch item.label {
            case "Read error": language.text(item.label, "读取错误")
            case "Usage available": language.text(item.label, "已读取用量")
            case "No usage in source": language.text(item.label, "数据源无用量")
            case "Installed without usage": language.text(item.label, "已安装，尚无用量记录")
            default: language.text(item.label, "未发现数据源")
            }
            print("\(item.provider.name) · \(status) · \(item.files) \(language.text("files", "个文件")) · \(item.events) \(language.text("requests", "个请求"))")
            if item.failures > 0 { print("  \(item.failures) \(language.text("read errors", "项读取错误"))") }
            if let note = item.note { print("  \(Self.safe(language.sourceNote(note)))") }
        }
        for (host, status) in snapshot.remoteStatus.sorted(by: { $0.key < $1.key }) {
            let title = status == "Connected" ? language.text("Connected", "已连接") : status
            print(Self.safe(host) + " · " + Self.safe(title))
        }
    }

    private func accounts(_ snapshot: UsageSnapshot, provider: Provider?, json: Bool, includeRemoved: Bool = true) throws {
        let entries = snapshot.accounts.filter {
            (includeRemoved || snapshot.settings.sourcePreference(for: $0.provider).mode != .removed)
                && (provider == nil || $0.provider == provider)
        }.map { $0.prioritizingQuotaWindows(snapshot.settings.menuBar.quotaWindowPreference) }
        if json {
            try writeJSON(entries)
            return
        }
        if entries.isEmpty { print(language.text("No account checks in this process.", "当前进程尚未检查账号。")) }
        printAccounts(entries)
    }

    private struct PlanAllowance: Encodable {
        struct Window: Encodable {
            let name: String
            let usedPercent: Double
            let remainingPercent: Double
            let remainingAmount: Double?
            let limitAmount: Double?
            let unit: String?
            let resetsAt: Date?
        }

        let provider: Provider
        let planName: String?
        let checkedAt: Date?
        let windows: [Window]

        init(_ account: AccountStatus) {
            provider = account.provider
            planName = account.planName
            checkedAt = account.checkedAt
            windows = account.windows.map {
                Window(name: $0.name, usedPercent: $0.usedPercent, remainingPercent: $0.remainingPercent,
                       remainingAmount: $0.remainingAmount, limitAmount: $0.limitAmount, unit: $0.unit, resetsAt: $0.resetsAt)
            }
        }
    }

    private func planAccounts(_ snapshot: UsageSnapshot, provider: Provider?) -> [AccountStatus] {
        let settings = snapshot.settings
        let accounts = snapshot.accounts.filter {
            (provider == nil || $0.provider == provider) && settings.sourcePreference(for: $0.provider).mode != .removed
        }.map { $0.prioritizingQuotaWindows(settings.menuBar.quotaWindowPreference) }
        return settings.trackedQuotaAccounts(in: accounts)
    }

    private func quotaDescription(_ quotas: [AccountStatus]) -> String {
        guard !quotas.isEmpty else { return "" }
        var lines = ["", language.text("Remaining plan allowance", "套餐剩余额度")]
        for account in quotas {
            lines.append([account.provider.name, account.planName.map(Self.safe)].compactMap { $0 }.joined(separator: " · "))
            lines.append(contentsOf: account.windows.map(quotaLine))
        }
        return lines.joined(separator: "\n") + "\n"
    }

    private func quotaLine(_ window: QuotaWindow) -> String {
        let format = FloatingPointFormatStyle<Double>.number.precision(.fractionLength(0...2)).locale(language.locale)
        var parts = [Self.safe(language.quotaTitle(window.name)),
                     window.remainingPercent.formatted(format) + "% " + language.text("remaining", "剩余"),
                     window.usedPercent.formatted(format) + "% " + language.text("used", "已用")]
        if let amount = window.remainingAmount {
            let balance = [amount.formatted(format), window.unit.map(Self.safe)].compactMap { $0 }.joined(separator: " ")
            parts.append(balance + " " + language.text("remaining", "剩余"))
        }
        if let reset = window.resetsAt { parts.append(language.text("resets", "重置时间") + " " + reset.ISO8601Format()) }
        return "  " + parts.joined(separator: " · ")
    }

    private func printAccounts(_ entries: [AccountStatus]) {
        for account in entries {
            let name = [account.provider.name, account.planName.map(Self.safe)].compactMap { $0 }.joined(separator: " · ")
            print(name + " · " + (account.executablePath == nil
                ? language.text("CLI unavailable", "未找到 CLI")
                : language.text("CLI available", "已安装 CLI")))
            if let path = account.executablePath { print("  " + Self.safe(path)) }
            for window in account.windows { print(quotaLine(window)) }
            if let message = account.message { print("  \(Self.safe(language.accountNote(message)))") }
        }
    }

    private func watch(_ query: Query) async throws {
        struct Status: Encodable {
            let timestamp: Date
            let summary: UsageSummary
            let accounts: [AccountStatus]
            let remote: [String: String]
        }

        var previousScan: Date?
        var previousCount: Int?
        var previousAccounts: [Provider: Date] = [:]
        while !Task.isCancelled {
            let snapshot = try await engine.tick(provider: query.provider, fetch: .all)
            let records = query.records(in: snapshot).filter { snapshot.settings.sourcePreference(for: $0.provider).mode != .removed }
            let accounts = snapshot.accounts.filter { snapshot.settings.sourcePreference(for: $0.provider).mode != .removed }
                .map { $0.prioritizingQuotaWindows(snapshot.settings.menuBar.quotaWindowPreference) }
            let changedUsage = snapshot.scannedAt != previousScan || records.count != previousCount
            let changedAccounts = accounts.filter { previousAccounts[$0.provider] != $0.checkedAt }
            if changedUsage || !changedAccounts.isEmpty {
                if query.json {
                    try writeJSON(Status(
                        timestamp: Date(), summary: UsageSummary(records, pricing: snapshot.pricing),
                        accounts: accounts, remote: snapshot.remoteStatus
                    ), compact: true)
                } else {
                    print(Date().ISO8601Format())
                    if changedUsage { try report("overview", snapshot: snapshot, query: query) }
                    printAccounts(changedAccounts)
                }
                fflush(nil)
                previousScan = snapshot.scannedAt
                previousCount = records.count
                for account in changedAccounts { previousAccounts[account.provider] = account.checkedAt }
            }
            try await Task.sleep(for: .seconds(query.watchEvery))
        }
    }

    private func settings(_ arguments: [String]) async throws {
        guard let setting = arguments.first else {
            let settings = try await engine.loadSettings()
            print(language.text("Language", "语言") + " · " + settings.language.rawValue)
            for surface in UsageSurface.allCases {
                print(surface.rawValue + " · " + settings.theme(for: surface).rawValue
                      + " / " + settings.appearance(for: surface).rawValue)
            }
            let months = settings.activityCalendarMonths
            let menuMonths = settings.menuActivityCalendarMonths
            print(language.text("Overview activity calendar · \(months) months", "概览活动日历 · \(months) 个月"))
            print(language.text("Menu bar activity calendar · \(menuMonths) months", "菜单栏活动日历 · \(menuMonths) 个月"))
            print(language.text("Provider logos", "提供商图标") + " · " + settings.providerLogoStyle.rawValue)
            print(language.text("App icon", "应用图标") + " · " + settings.appIconStyle.rawValue)
            print(language.text("Menu bar", "菜单栏") + " · " + status(settings.showMenuBar))
            print(language.text("Show plans in menu", "在弹出菜单中显示套餐") + " · " + status(settings.menuBar.showsPlanQuota))
            print(language.text("Show quota in menu bar", "在菜单栏显示配额") + " · " + status(settings.menuBar.showsStatusQuota))
            let statusProviders = settings.menuBar.statusQuotaProviders.map { providers in
                providers.isEmpty ? language.text("None", "无") : providers.map(\.rawValue).joined(separator: ", ")
            } ?? language.text("Default", "默认")
            print(language.text("Quota labels beside the icon", "图标旁显示配额的 CLI") + " · " + statusProviders)
            print(language.text("Preferred quota window", "优先显示的配额周期") + " · " + settings.menuBar.quotaWindowPreference.rawValue)
            print("Dock · " + status(settings.showDock))
            print(language.text("Automatic pricing refresh", "自动刷新价格") + " · " + status(settings.refreshPricesAutomatically))
            print(language.text("Automatic app updates", "自动应用更新") + " · " + status(settings.automaticUpdatesEnabled))
            print(language.text("Update feed", "更新源") + " · " + (settings.updateManifestURL?.absoluteString ?? "GitHub Releases"))
            print(language.text("Provider order", "提供商顺序") + " · " + settings.orderedProviders.map(\.rawValue).joined(separator: ", "))
            print(language.text("Menu bar providers", "菜单栏提供商") + " · " + (
                settings.menuBar.visibleProviders.map { $0.map(\.rawValue).joined(separator: ", ") } ?? language.text("All", "全部")
            ))
            print(language.text("Menu bar display", "菜单栏显示") + " · " +
                  [settings.menuBar.label.rawValue, settings.menuBar.density.rawValue,
                   settings.menuBar.preferredTab.rawValue, settings.menuBar.order.rawValue].joined(separator: " · "))
            print(language.text("Menu token host", "菜单栏 Token 主机") + " · " + Self.safe(settings.menuBar.tokenUsageHost.storageValue))
            for provider in settings.orderedProviders {
                let value = settings.polling(for: provider)
                let usage = intervalLabel(value.usageSeconds)
                let quota = intervalLabel(value.quotaSeconds)
                print(provider.name + " · " + language.text("Usage", "用量") + " " + usage
                    + " · " + language.text("Quota", "配额") + " " + quota)
            }
            return
        }
        if setting == "--json", arguments.count == 1 {
            try await writeJSON(engine.loadSettings())
            return
        }
        let update: @Sendable (inout AppSettings) throws -> Void
        switch setting {
        case "language":
            guard arguments.count == 2 else { throw settingsUsage() }
            let selected: AppLanguage = switch arguments[1].lowercased() {
            case "system": .system
            case "en", "english": .english
            case "zh-cn", "simplifiedchinese": .simplifiedChinese
            default: throw failure("Language must be system, en, or zh-CN.", "语言必须为 system、en 或 zh-CN。")
            }
            update = { $0.language = selected }
        case "theme":
            guard arguments.count == 2, let theme = DisplayTheme(rawValue: arguments[1].lowercased())
            else { throw settingsUsage() }
            update = {
                if theme == .glass { $0.theme = .glass }
                else { $0.setTheme(theme, for: .app) }
            }
        case "surface-theme":
            guard arguments.count == 3, let surface = UsageSurface(rawValue: arguments[1]),
                  let theme = DisplayTheme(rawValue: arguments[2].lowercased()),
                  DisplayTheme.colorThemes.contains(theme) else { throw settingsUsage() }
            update = { $0.setTheme(theme, for: surface) }
        case "activity-calendar", "menu-activity-calendar":
            guard arguments.count == 2, let months = Int(arguments[1]),
                  AppSettings.activityCalendarMonthRange.contains(months) else { throw settingsUsage() }
            update = {
                if setting == "menu-activity-calendar" { $0.menuActivityCalendarMonths = months }
                else { $0.activityCalendarMonths = months }
            }
        case "logo-style":
            guard arguments.count == 2, let style = ProviderLogoStyle(rawValue: arguments[1].lowercased()) else {
                throw settingsUsage()
            }
            update = { $0.providerLogoStyle = style }
        case "app-icon":
            guard arguments.count == 2, let style = AppIconStyle(rawValue: arguments[1].lowercased()) else {
                throw settingsUsage()
            }
            update = { $0.appIconStyle = style }
        case "claude-switch":
            guard arguments.count == 2, let preference = ClaudeSwitchPreference(rawValue: arguments[1]) else {
                throw settingsUsage()
            }
            update = { $0.claudeSwitchPreference = preference }
        case "provider-order", "menu-providers", "menu-status-providers", "menu-custom-order":
            guard arguments.count == 2 else { throw settingsUsage() }
            let input = arguments[1]
            let ids: [Provider]?
            if (setting != "menu-providers" && input == "default")
                || (setting == "menu-providers" && input == "all") {
                ids = nil
            } else if ["menu-providers", "menu-status-providers"].contains(setting) && input == "none" {
                ids = []
            } else {
                let parts = input.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
                let parsed = try parts.map { try Self.provider($0, language: language) }
                guard !parsed.isEmpty, Set(parsed).count == parsed.count,
                      setting != "menu-status-providers" || parsed.allSatisfy(SourceCatalog.quotaProviders.contains) else {
                    throw settingsUsage()
                }
                ids = parsed
            }
            update = {
                if setting == "provider-order" { $0.providerOrder = ids }
                else if setting == "menu-custom-order" { $0.menuBar.customOrder = ids }
                else if setting == "menu-status-providers" { $0.menuBar.statusQuotaProviders = ids }
                else { $0.menuBar.visibleProviders = ids }
            }
        case "model-columns":
            guard arguments.count == 2 else { throw settingsUsage() }
            let columns = arguments[1].split(separator: ",").map(String.init)
            guard columns == ["default"] || (!columns.isEmpty && Set(columns).count == columns.count
                    && columns.allSatisfy({ ModelUsageSort(rawValue: $0) != nil })) else { throw settingsUsage() }
            update = { $0.modelUsageColumns = columns == ["default"] ? nil : columns }
        case "menu-label":
            guard arguments.count == 2, let label = MenuBarLabelStyle(rawValue: arguments[1]) else { throw settingsUsage() }
            update = {
                $0.menuBar.label = label
                if label == .quota { $0.menuBar.showsStatusQuota = true }
            }
        case "quota-window":
            guard arguments.count == 2, let preference = QuotaWindowPreference(rawValue: arguments[1]) else { throw settingsUsage() }
            update = { $0.menuBar.quotaWindowPreference = preference }
        case "menu-layout":
            guard arguments.count == 2, let layout = MenuBarDensity(rawValue: arguments[1]) else { throw settingsUsage() }
            update = { $0.menuBar.density = layout }
        case "surface":
            guard arguments.count == 3, let surface = UsageSurface(rawValue: arguments[1]) else { throw settingsUsage() }
            let style = SurfaceAppearance(rawValue: arguments[2])
            guard style != nil || arguments[2] == "theme" else { throw settingsUsage() }
            update = { $0.setAppearance(style, for: surface) }
        case "menu-account-labels":
            guard arguments.count == 2 else { throw settingsUsage() }
            let enabled = try toggle(arguments[1])
            update = { $0.menuBar.showsMultipleAccountLabels = enabled }
        case "menu-tab":
            guard arguments.count == 2, let tab = MenuBarTab(rawValue: arguments[1]) else { throw settingsUsage() }
            update = { $0.menuBar.preferredTab = tab }
        case "menu-token-host":
            guard arguments.count == 2, let origin = UsageOrigin(storageValue: arguments[1]) else { throw settingsUsage() }
            if case .remote(let host) = origin {
                guard try RemoteHost(destination: host).destination == host else { throw settingsUsage() }
            }
            update = { $0.menuBar.tokenUsageHost = origin }
        case "menu-trend":
            guard arguments.count == 2, let period = MenuTokenTrendRange(rawValue: arguments[1]) else { throw settingsUsage() }
            update = { $0.menuBar.tokenTrendRange = period }
        case "menu-token-sections":
            guard arguments.count == 2 else { throw settingsUsage() }
            let names = Set(arguments[1].split(separator: ",").map(String.init))
            guard names == ["all"] || names.isSubset(of: ["cards", "heatmap", "trend", "models"]) && !names.isEmpty else { throw settingsUsage() }
            update = { settings in
                var value = MenuTokenSections()
                value.cards = names.contains("all") || names.contains("cards")
                value.heatmap = names.contains("all") || names.contains("heatmap")
                value.trend = names.contains("all") || names.contains("trend")
                value.models = names.contains("all") || names.contains("models")
                settings.menuBar.tokenSections = value
            }
        case "menu-order":
            guard arguments.count == 2, let order = MenuBarOrder(rawValue: arguments[1]) else { throw settingsUsage() }
            update = { $0.menuBar.order = order }
        case "menu-bar", "menu-quota", "menu-status-quota", "menu-live-speed", "dock", "price-auto", "update-auto":
            guard arguments.count == 2 else { throw settingsUsage() }
            let enabled = try toggle(arguments[1])
            update = {
                switch setting {
                case "menu-bar": $0.showMenuBar = enabled
                case "menu-quota": $0.menuBar.showsPlanQuota = enabled
                case "menu-status-quota":
                    $0.menuBar.showsStatusQuota = enabled
                    if enabled { $0.menuBar.label = .quota }
                case "menu-live-speed": $0.menuBar.showsLiveSpeed = enabled
                case "dock": $0.showDock = enabled
                case "update-auto": $0.installUpdatesAutomatically = enabled
                default: $0.refreshPricesAutomatically = enabled
                }
            }
        case "update-feed":
            guard arguments.count == 2 else { throw settingsUsage() }
            let value = arguments[1]
            let url = value.lowercased() == "off" ? nil : URL(string: value)
            if url == nil && value.lowercased() != "off" {
                throw failure("The update feed must be an HTTPS URL.", "更新源必须为 HTTPS 网址。")
            }
            update = { $0.updateManifestURL = url }
        case "polling":
            if arguments.count == 6, arguments[4] == "--host" {
                let changes = try pollingChanges(Array(arguments.prefix(4)))
                let snapshot = try await engine.setRemotePolling(destination: arguments[5], provider: changes.provider,
                                                                 changes: changes.fields)
                print(snapshot.settings.language.text("Remote polling intervals saved.", "已保存远程主机检测频率。"))
                return
            }
            update = try pollingUpdate(arguments)
        case "live-speed":
            guard arguments.count == 2, let seconds = PollingInterval.parse(minutes: arguments[1]),
                  LiveOutputSpeed.allowedIntervals.contains(seconds) else {
                throw UsageError.invalidData(language.text("Enter 0.25–1 minute for live output updates.", "请输入 0.25–1 分钟。"))
            }
            update = { $0.liveSpeedSeconds = seconds }
        default:
            throw settingsUsage()
        }
        let saved = try await engine.updateSettings(update)
        print(saved.language.text("Settings saved.", "设置已保存。"))
    }

    private func pollingUpdate(_ arguments: [String]) throws -> @Sendable (inout AppSettings) -> Void {
        let changes = try pollingChanges(arguments)
        return { settings in
            for (kind, seconds) in changes.fields { settings.setPollingInterval(seconds, kind: kind, for: changes.provider) }
        }
    }

    private func pollingChanges(_ arguments: [String]) throws -> (provider: Provider?, fields: [(PollingKind, Int?)]) {
        guard arguments.count == 4 else {
            throw failure("Run token-usage help settings polling.", "请运行 token-usage help settings polling。")
        }
        let provider: Provider? = if arguments[1].lowercased() == "all" {
            nil
        } else {
            try Self.provider(arguments[1], language: language)
        }
        let kinds: [PollingKind] = switch arguments[2].lowercased() {
        case "usage": [.usage]
        case "quota": [.quota]
        case "both": [.usage, .quota]
        default:
            throw failure("Choose usage, quota, or both.", "请选择 usage、quota 或 both。")
        }
        let seconds: Int?
        switch arguments[3].lowercased() {
        case "off":
            seconds = nil
        case "default":
            seconds = PollingSettings.defaultIntervalSeconds
        default:
            guard let parsed = PollingInterval.parse(minutes: arguments[3]) else {
                throw UsageError.invalidData(PollingInterval.inputHint(language))
            }
            seconds = parsed
        }
        return (provider, kinds.map { ($0, seconds) })
    }

    private func toggle(_ value: String) throws -> Bool {
        switch value.lowercased() {
        case "on": true
        case "off": false
        default: throw failure("Enter on or off.", "请输入 on 或 off。")
        }
    }

    private func status(_ value: Bool) -> String {
        value ? language.text("On", "开启") : language.text("Off", "关闭")
    }

    private func intervalLabel(_ seconds: Int?) -> String {
        guard let seconds else { return status(false) }
        return PollingInterval.format(minutesFrom: seconds) + " " + language.text("min", "分钟")
    }

    private func settingsUsage() -> UsageError {
        failure("Run token-usage help for setting names and values.", "请运行 token-usage help 查看设置项与参数。")
    }

    private func pricing(_ arguments: [String]) async throws {
        let verb = arguments.first ?? "sources"
        let json = arguments.dropFirst().elementsEqual(["--json"])
        guard ["sources", "refresh"].contains(verb), arguments.count <= 1 || json else {
            throw failure("Usage: token-usage pricing [sources|refresh] [--json]", "用法 token-usage pricing [sources|refresh] [--json]")
        }
        let snapshot = if verb == "refresh" { try await engine.refreshPricing() } else { try await engine.load() }
        if json {
            try writeJSON(snapshot.pricing)
            return
        }
        try printPricing(snapshot.pricing)
    }

    private func updates(_ arguments: [String]) async throws {
        if arguments == ["install"] {
            let paths = AppPaths()
            let destination = GitHubUpdates.installedDesktop(in: paths)
            let current = try destination.map(GitHubUpdates.desktopVersion) ?? UpdateFeed.version
            guard let release = try await GitHubUpdates.check(currentVersion: current) else {
                print(language.text("You're using the latest version.", "当前已是最新版本。"))
                return
            }
            if let destination {
                try await GitHubUpdates.installDesktop(release, at: destination, paths: paths)
            } else {
                let frontend = ProcessInfo.processInfo.environment["TOKEN_USAGE_FRONTEND"] ?? CommandLine.arguments[0]
                let executable = URL(filePath: frontend)
                try await GitHubUpdates.installTerminal(release, paths: paths, current: executable)
            }
            print(language.text("Installed version", "已安装版本") + " " + release.version)
            return
        }
        guard arguments.isEmpty || arguments == ["check"] else {
            throw failure("Run token-usage updates check or install.", "请运行 token-usage updates check 或 install。")
        }
        guard let update = try await engine.checkForUpdate() else {
            print(language.text("You're using the latest version.", "当前已是最新版本。"))
            return
        }
        print(language.text("Update available", "有可用更新") + " · " + Self.safe(update.version))
        print(update.url.absoluteString)
        if let notes = update.notes { print(Self.safe(notes)) }
    }

    private func remote(_ arguments: [String]) async throws {
        let command = arguments.first ?? "list"
        switch command {
        case "list":
            guard arguments.count <= 1 else { throw remoteUsage() }
            let hosts = try await engine.loadSettings().remoteHosts
            if hosts.isEmpty { print(language.text("No SSH hosts saved.", "尚未保存 SSH 主机。")) }
            for host in hosts { print(host.destination) }
        case "discover":
            guard arguments.count == 1 || arguments == ["discover", "--json"] else { throw remoteUsage() }
            let hosts = try await engine.sshHosts()
            if arguments.count == 2 { try writeJSON(hosts) }
            else { hosts.forEach { print(Self.safe($0)) } }
        case "deploy":
            guard arguments.count == 2 else { throw remoteUsage() }
            let host = try RemoteHost(destination: arguments[1])
            try await engine.deployRemoteAgent(host)
            print(language.text("Remote Terminal edition deployed.", "已部署远程 Terminal 版。"))
        case "add", "remove":
            guard arguments.count == 2 else { throw remoteUsage() }
            let host = try RemoteHost(destination: arguments[1])
            _ = try await engine.updateSettings {
                if command == "add", !$0.remoteHosts.contains(host) { $0.remoteHosts.append(host) }
                if command == "remove" { $0.remoteHosts.removeAll { $0 == host } }
            }
            print(language.text("SSH hosts saved.", "SSH 主机已保存。"))
        case "check", "scan":
            let query = try Query(Array(arguments.dropFirst()), language: language)
            let snapshot = try await engine.tick(force: true, provider: query.provider, fetch: .usage)
            try sources(snapshot, provider: query.provider, json: query.json)
        default:
            throw remoteUsage()
        }
    }

    private func remoteUsage() -> UsageError {
        failure("Run token-usage help remote.", "请运行 token-usage help remote 查看 SSH 命令。")
    }

    private func cursorUsage(_ arguments: [String]) async throws {
        guard arguments.allSatisfy({ ["--cached", "--imported", "--json"].contains($0) }) else {
            throw failure("Run token-usage help cursor-usage.", "请运行 token-usage help cursor-usage。")
        }
        let imported = arguments.contains("--imported")
        let snapshot = if arguments.contains("--cached") || imported {
            try await engine.load()
        } else {
            try await engine.tick(force: true, provider: .cursor, fetch: .quota)
        }
        let usage = imported ? snapshot.cursorImportedUsage : snapshot.cursorAccountUsage ?? snapshot.cursorImportedUsage
        let message = imported ? (usage == nil ? language.text("No Grok Build usage CSV has been imported.", "尚未导入 Grok Build 用量 CSV。") : nil)
            : snapshot.cursorAccountUsageMessage
        if arguments.contains("--json") {
            struct Report: Encodable {
                let report: CursorAccountUsage?
                let message: String?
            }
            try writeJSON(Report(report: usage, message: message))
            return
        }
        print(language.text("Grok Build account activity", "Grok Build 账户活动"))
        if let usage {
            let dateLabel = usage.importedFromCSV == true ? language.text("CSV imported", "已导入 CSV") : language.text("Updated", "更新于")
            print(dateLabel + " · " + usage.fetchedAt.ISO8601Format())
            for bucket in usage.buckets {
                let values = [
                    String(bucket.day.ISO8601Format().prefix(10)), bucket.model ?? language.text("Unknown model", "未知模型"),
                    bucket.source ?? language.text("Account", "账户"), bucket.tokens.resolvedTotal?.formatted() ?? "—",
                ]
                print("  " + values.map(Self.safe).joined(separator: " · "))
            }
        }
        if let message {
            print(Self.safe(language.accountNote(message)))
        }
    }

    private func cursorHooks(_ arguments: [String]) throws {
        switch arguments {
        case ["enable"]: try CursorHooks.setEnabled(true)
        case ["disable"]: try CursorHooks.setEnabled(false)
        case ["status"]: break
        default: throw failure("Run token-usage help cursor-hooks.", "请运行 token-usage help cursor-hooks。")
        }
        print(try CursorHooks.isEnabled()
            ? language.text("Grok Build desktop capture is enabled.", "已启用 Grok Build 桌面端采集。")
            : language.text("Grok Build desktop capture is disabled.", "已关闭 Grok Build 桌面端采集。"))
    }

    private func importUsage(_ arguments: [String]) async throws {
        guard let path = arguments.first else {
            throw failure("Provide the path to a usage file.", "请提供用量文件路径。")
        }
        let query = try Query(Array(arguments.dropFirst()), language: language)
        let count = try await engine.importFile(URL(filePath: path), provider: query.provider)
        let accountCSV = URL(filePath: path).pathExtension.lowercased() == "csv"
        let message = accountCSV ? language.text("Grok Build account events imported", "已导入 Grok Build 账户事件")
            : language.text("Usage records updated", "已更新用量记录")
        print(message + " · " + count.formatted())
    }

    private func exportUsage(_ arguments: [String]) async throws {
        guard let path = arguments.first else {
            throw failure("Provide an export destination or - for stdout.", "请提供导出路径，或用 - 输出到标准输出。")
        }
        let query = try Query(Array(arguments.dropFirst()), language: language)
        let snapshot = try await usageSnapshot(query)
        let records = query.records(in: snapshot)
        let data = try Interchange.encode(records)
        if path == "-" {
            FileHandle.standardOutput.write(data)
            FileHandle.standardOutput.write(Data([10]))
        } else {
            let url = URL(filePath: path)
            try data.write(to: url, options: [.atomic])
            print(language.text("Usage records exported", "已导出用量记录") + " · " + records.count.formatted())
        }
    }

    private func capture(_ arguments: [String]) async throws {
        guard arguments.count == 1, let argument = arguments.first,
              let provider = Provider(rawValue: argument), provider == .cursor || provider == .grok else {
            throw failure("Pipe a Grok Build structured stream to token-usage capture cursor|grok.",
                          "请将 Grok Build 的结构化输出用管道传入 token-usage capture cursor|grok。")
        }
        guard isatty(STDIN_FILENO) == 0 else {
            throw failure("Capture expects structured data on stdin.", "capture 需要从标准输入读取结构化数据。")
        }

        let manager = FileManager.default
        let temp = manager.temporaryDirectory.appending(path: "token-usage-capture-" + UUID().uuidString)
        try manager.createDirectory(at: temp, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? manager.removeItem(at: temp) }
        let file = temp.appending(path: temp.lastPathComponent)
        guard manager.createFile(atPath: file.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw failure("Could not open a temporary capture file.", "无法创建临时捕获文件。")
        }
        let output = try FileHandle(forWritingTo: file)
        defer { try? output.close() }
        while let block = try FileHandle.standardInput.read(upToCount: 262_144), !block.isEmpty {
            try output.write(contentsOf: block)
        }
        try output.close()
        let count = try await engine.importFile(file, provider: provider)
        print(language.text("Usage records updated", "已更新用量记录") + " · " + count.formatted())
    }

    private func printPricing(_ catalog: PricingCatalog) throws {
        print(language.text("Official pricing sources", "官方价格来源"))
        if let attempt = catalog.lastAttemptAt {
            print(language.text("Last refresh attempt", "最近刷新尝试") + " · " + attempt.ISO8601Format())
        }
        for source in catalog.sources.sorted(by: { $0.name < $1.name }) {
            let sourceDetails = [
                Self.safe(source.displayName), source.url.absoluteString,
                "\(source.rates.count) \(language.text("rates", "个价格条目"))",
                source.fetchedAt?.ISO8601Format()
            ].compactMap { $0 }
            print("  " + sourceDetails.joined(separator: " · "))
            if let message = source.message { print("    " + Self.safe(message)) }
        }
        if catalog.sources.isEmpty {
            print(language.text("Run token-usage pricing refresh to load the official prices.", "请运行 token-usage pricing refresh 获取官方价格。"))
        }
    }

    private func writeJSON(_ value: some Encodable, compact: Bool = false) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = compact ? [.sortedKeys] : [.sortedKeys, .prettyPrinted]
        FileHandle.standardOutput.write(try encoder.encode(value))
        FileHandle.standardOutput.write(Data([10]))
    }

    private func failure(_ english: String, _ chinese: String) -> UsageError {
        .invalidData(language.text(english, chinese))
    }

    static func provider(_ value: String, language: AppLanguage) throws -> Provider {
        guard let provider = SourceCatalog.match(value) else {
            throw UsageError.invalidData(language.text("Unknown CLI provider \(value).", "未知 CLI \(value)。"))
        }
        return provider
    }

    static func safe(_ text: String) -> String {
        String(text.unicodeScalars.filter { scalar in
            scalar.value >= 32 && !(127...159).contains(scalar.value)
        })
    }

    private func help() {
        print("""
        token-usage \(UpdateFeed.version)

        \(language.text("Usage and conversations", "用量与对话"))
          token-usage [overview|sessions|models|speed] [--provider ID] [--days N | --from DATE --until DATE] [--model NAME]
                [--session ID] [--search TEXT] [--json] [--cached]
          token-usage speed --live [--follow] [--provider ID] [--model NAME] [--session ID] [--json]
          token-usage models [--sort tokens|cost|cacheHitRate|name|recent|input|output|cacheHit|cacheMiss|cacheWrite|cacheTokens|reasoning|events] [--ascending|--descending]
          token-usage refresh [--provider ID] [--json]
          token-usage scan [--provider ID] [--json]
          token-usage watch [--provider ID] [--every DISPLAY_SECONDS] [--json]
          token-usage sources [--all] [--search TEXT] [--provider ID] [--cached] [--json]
          token-usage sources add ID [PATH] | remove ID | restore ID | path ID PATH|-
          token-usage sources hooks ID status|enable|disable
          token-usage sources notify ID
          token-usage accounts [--provider ID] [--json]
          token-usage cursor-usage [--cached | --imported] [--json]
          token-usage cursor-hooks enable|disable|status

        \(language.text("Account profiles and plans", "账户与套餐"))
          token-usage account list|add|login|use|remove|run …
          token-usage plan status|configure|check …
          token-usage help account
          token-usage help plan

        \(language.text("Shared settings", "共享设置"))
          token-usage settings [--json]
          token-usage settings language system|en|zh-CN
          token-usage settings theme dark|light|system
          token-usage settings surface-theme app|menu|sidebar|widgets dark|light|system
          token-usage settings activity-calendar|menu-activity-calendar MONTHS
            \(language.text("3–12 months. Default is 5.", "3–12 个月。默认 5 个月。"))
          token-usage settings logo-style official|monochrome
          token-usage settings app-icon dark|light
          token-usage settings claude-switch ask|nextLaunch
          token-usage settings polling PROVIDER|all usage|quota|both MINUTES|off|default [--host SSH_HOST]
          token-usage settings live-speed MINUTES
            \(PollingInterval.inputHint(language))
            \(language.text("Run token-usage help settings polling for bulk settings and reset examples.", "运行 token-usage help settings polling 查看批量设置及恢复默认值的示例。"))
          token-usage settings menu-bar|menu-quota|menu-status-quota|dock|price-auto on|off
          token-usage settings menu-live-speed on|off
          token-usage settings provider-order ID,ID,…|default
          token-usage settings menu-providers ID,ID,…|all|none
          token-usage settings menu-status-providers ID,ID,…|default|none
          token-usage settings menu-label iconOnly|tokensToday|spendToday|spendTotal|quota
          token-usage settings quota-window fiveHour|other
            \(language.text("Prefer five-hour limits (default) or other reported limits.", "优先显示 5 小时（默认）或其他已报告的配额周期。"))
          token-usage settings menu-layout compact|detailed
          token-usage settings menu-account-labels on|off
          token-usage settings menu-tab plans|tokens
          token-usage settings menu-token-host all|local|remote:SSH_HOST
          token-usage settings menu-token-sections cards,heatmap,trend,models|all
          token-usage settings menu-trend day|week|month|total
          token-usage settings surface app|menu|sidebar|widgets theme|standard|glass|clearGlass
          token-usage settings model-columns FIELD,FIELD,…|default
          token-usage settings menu-custom-order ID,ID,…|default
          token-usage settings menu-order configured|mostUsed|nearestReset|name
          token-usage settings update-feed HTTPS_URL|off
          token-usage pricing [sources|refresh] [--json]
          token-usage settings update-auto on|off
          token-usage updates check|install

        \(language.text("Remote hosts and data", "远程主机与数据"))
          token-usage remote list
          token-usage remote discover [--json]
          token-usage remote add|remove SSH_HOST
          token-usage remote deploy SSH_HOST
          token-usage remote scan [--provider ID] [--json]
          token-usage import FILE [--provider ID]
          token-usage export FILE|- [--provider ID] [--days N | --from DATE --until DATE] [--cached]
          token-usage capture cursor|grok < output.jsonl

        \(language.text("Provider IDs", "CLI 标识")) · \(Provider.allCases.map(\.rawValue).joined(separator: ", "))
        \(language.text("Examples and options", "示例与选项")) · token-usage help COMMAND
        """)
    }

    private func helpTopic(_ command: String, subcommand: String?) -> String {
        if command == "settings", let subcommand, subcommand == "polling" { return subcommand }
        return command
    }

    private func commandHelp(_ command: String) {
        switch command {
        case "account":
            print("""
            token-usage account list PROVIDER [--json]
            token-usage account add PROVIDER NAME [--method native|apiKey|geminiKey|gcloud] [--login]
            token-usage account login PROVIDER ID_OR_NAME
            token-usage account use PROVIDER ID_OR_NAME|default
            token-usage account run PROVIDER -- [PROVIDER_ARGUMENTS…]
            token-usage account remove PROVIDER ID_OR_NAME
            token-usage account quotas codex [--cached] [--json]
            token-usage account alias PROVIDER ID_OR_NAME|default NAME|-
            token-usage account reset codex ID_OR_NAME|default

            \(language.text("Account and API key profiles", "支持账户与 API 密钥配置")) · codex, claude, grok, opencode, kimi
            \(language.text("Grok Build device sign-in uses agent login. Grok Build named profiles use a CLI API key.", "Grok Build 设备登录使用 agent login，Grok Build 命名配置使用 CLI API 密钥。"))
            \(language.text("Gemini API keys and gcloud apply to Antigravity.", "Gemini API 密钥和 gcloud 适用于 Antigravity。"))
            \(language.text("Devin uses its own account sign-in.", "Devin 使用自己的账户登录方式。"))
            \(language.text("Account selection applies to new managed commands and quota checks.", "所选账户用于新启动的托管命令和配额检查。"))
            \(language.text("Codex quotas includes all saved accounts. Reset requires two yes confirmations in an interactive terminal.", "Codex 配额包含所有已保存账户。重置需要在交互式终端中输入两次 yes。"))
            """)
        case "plan":
            print("""
            token-usage plan status PLAN [--json]
            token-usage plan check PLAN [--json]
            token-usage plan configure PLAN [--key] [--cookie] [--clear-key] [--clear-cookie]
                [--auth automatic|account|apiKey] [--region global|cn|-] [--workspace ID|-] [--group ID|-] [--model NAME|-]

            \(language.text("Plan IDs", "套餐标识")) · opencode, kimi, glm, minimax
            \(language.text("Secrets are entered at a hidden terminal prompt. Use - to reset an option.", "凭据在终端的隐藏输入框中填写。用 - 清除选项。"))
            \(language.text("Workspace applies to OpenCode. Group and model apply to MiniMax.", "工作区适用于 OpenCode。组和模型适用于 MiniMax。"))
            \(language.text("Kimi membership quota uses Kimi Code sign-in or a Code Console key. Kimi Open Platform is billed separately.", "Kimi 会员配额使用 Kimi Code 登录或 Code 控制台密钥。Kimi 开放平台单独计费。"))
            """)
        case "refresh":
            print("""
            token-usage refresh [--provider ID] [--json]

            \(language.text("Refresh token usage and account quota once. Omit --provider to check all supported CLIs.", "立即检查一次 Token 用量和账户配额。省略 --provider 即可检查所有受支持的 CLI。"))
            \(language.text("JSON output includes the usage overview, source status, account quota, and SSH status.", "JSON 输出包含用量概览、数据源状态、账户配额和 SSH 状态。"))
            """)
        case "models":
            print("""
            token-usage models [--provider ID] [--model NAME] [--session ID] [--days N | --from DATE --until DATE] [--search TEXT]
                [--sort tokens|cost|cacheHitRate|name|recent|input|output|cacheHit|cacheMiss|cacheWrite|cacheTokens|reasoning|events] [--ascending|--descending] [--cached] [--json]

            \(language.text("Defaults to highest token usage. Name sorts A–Z. Unreported values appear last.",
                             "默认按 Token 用量从高到低排列。名称默认升序，缺少数据的模型排在末尾。"))
            """)
        case "sources":
            print("token-usage sources [--all] [--search TEXT] [--provider ID] [--cached] [--json]\ntoken-usage sources add ID [PATH] | remove ID | restore ID | path ID PATH|-\ntoken-usage sources hooks ID status|enable|disable")
        case "overview", "sessions", "speed", "scan", "watch", "accounts":
            print("""
            token-usage \(command) [--provider ID] [--model NAME] [--session ID] [--days N | --from DATE --until DATE]
                [--search TEXT] [--cached] [--json]
            token-usage watch [--every DISPLAY_SECONDS]

            \(language.text("Use --cached to query saved data without a new check. Watch uses per-provider polling settings.", "使用 --cached 读取已保存的数据。持续监视使用每个提供商自己的检测间隔。"))
            \(language.text("Sessions includes conversations and agents with reported token usage.", "sessions 仅显示有 Token 用量记录的对话与子代理。"))
            """)
            if command == "speed" {
                print("token-usage speed --live [--follow] [--provider ID] [--model NAME] [--session ID] [--json]")
                print(language.text("Live mode reads reported CLI counters. Set its update interval with settings live-speed MINUTES.",
                                    "实时模式读取 CLI 报告的计数。可通过 settings live-speed MINUTES 设置更新频率。"))
            }
        case "settings":
            help()
        case "polling":
            let defaults = PollingInterval.format(minutesFrom: PollingSettings.defaultIntervalSeconds)
            print("""
            token-usage settings polling PROVIDER|all usage|quota|both MINUTES|off|default [--host SSH_HOST]

            \(PollingInterval.inputHint(language))
            \(language.text("Choose all to apply the interval to every supported provider. Both updates usage and quota together.", "选择 all 可为所有受支持的提供商设置间隔。both 同时设置用量和配额。"))
            \(language.text("Use off to disable automatic polling or default to restore \(defaults) minutes.", "用 off 关闭自动轮询，或用 default 恢复为 \(defaults) 分钟。"))

            token-usage settings polling codex quota 4.5
            token-usage settings polling all usage off
            token-usage settings polling all both default
            """)
        case "remote":
            print("""
            token-usage remote list
            token-usage remote discover [--json]
            token-usage remote add SSH_ALIAS_OR_USER_AT_HOST
            token-usage remote deploy SSH_ALIAS_OR_USER_AT_HOST
            token-usage remote check|scan [--provider ID] [--json]
            token-usage remote remove SSH_ALIAS_OR_USER_AT_HOST

            \(language.text("Discovery reads OpenSSH aliases. Scans can deploy the bundled Terminal agent to a verified host.", "发现功能读取 OpenSSH 主机别名。扫描可将随附的 Terminal 版部署到已验证的主机。"))
            """)
        case "cursor-usage":
            print("""
            token-usage cursor-usage [--cached | --imported] [--json]
            token-usage sessions --provider cursor [--cached] [--json]

            \(language.text("Grok Build account activity is grouped by day and model. Sessions lists the local conversations.", "Grok Build 账户活动按日期和模型归组。sessions 列出本机对话。"))
            \(language.text("Import a Grok Build Dashboard usage CSV, then use --imported to read its separate account report.", "导入 Grok Build 账户面板的用量 CSV 后，可用 --imported 查看单独的账户报告。"))
            """)
        case "cursor-hooks":
            print("""
            token-usage cursor-hooks enable|disable|status

            \(language.text("Enable a Grok Build desktop completion hook to capture reported token counters. Existing hooks are preserved.", "启用 Grok Build 桌面端的完成钩子以采集 Token 计数。保留现有钩子。"))
            """)
        case "pricing", "updates":
            print("""
            token-usage pricing sources|refresh [--json]
            token-usage updates check|install
            token-usage settings update-auto on|off
            token-usage settings update-feed HTTPS_URL|off
            """)
        case "import", "export", "capture":
            print("""
            token-usage import FILE [--provider ID]
            token-usage export FILE|- [--provider ID] [--model NAME] [--session ID] [--days N | --from DATE --until DATE] [--search TEXT] [--cached]
            token-usage capture cursor|grok < output.jsonl

            \(language.text("Import accepts canonical JSON / JSON Lines and supported provider exports.", "导入接受标准 JSON、JSON Lines 及受支持的提供商导出。"))
            """)
        case "version", "--version":
            print("token-usage version | token-usage --version")
        default:
            help()
        }
    }
}
