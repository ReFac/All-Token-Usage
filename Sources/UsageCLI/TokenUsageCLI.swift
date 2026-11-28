import Darwin
import Foundation
import UsageCore

@main
struct TokenUsageCLI {
    static func main() async {
        let arguments = Array(CommandLine.arguments.dropFirst())
        let engine = UsageEngine()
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
        let knownCommands = [
            "overview", "sessions", "models", "sources", "accounts", "refresh", "scan", "watch", "settings",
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
            let query = try Query(rest, language: language)
            let snapshot = try await usageSnapshot(query)
            try report(command, snapshot: snapshot, query: query)
        case "sources", "accounts":
            let query = try Query(rest, language: language)
            let scope: UsageEngine.CheckKind = command == "sources" ? .usage : .quota
            let snapshot = if query.cached {
                try await engine.load()
            } else {
                try await engine.tick(force: true, provider: query.provider, fetch: scope)
            }
            if command == "sources" {
                try sources(snapshot, provider: query.provider, json: query.json)
            } else {
                try accounts(snapshot, provider: query.provider, json: query.json)
            }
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
        var json = false
        var cached = false
        var watchEvery = 5

        init(_ arguments: [String], language: AppLanguage, allowedOptions: Set<String>? = nil) throws {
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
                case "--provider":
                    provider = try Terminal.provider(value(argument), language: language)
                case "--model":
                    model = try value(argument)
                case "--search":
                    search = try value(argument)
                case "--session":
                    session = try value(argument)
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
        }

        func records(in snapshot: UsageSnapshot) -> [UsageRecord] {
            let rows = snapshot.filtered(provider: provider, model: model, search: search, since: since)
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

    private func usageSnapshot(_ query: Query) async throws -> UsageSnapshot {
        if query.cached { return try await engine.load() }
        return try await engine.tick(provider: query.provider, fetch: .usage)
    }

    private func report(
        _ command: String, snapshot: UsageSnapshot, query: Query, includeReadings: Bool = false
    ) throws {
        let records = query.records(in: snapshot)
        let pricing = snapshot.pricing
        let rows: [Rollup]
        let title: String
        switch command {
        case "sessions":
            title = language.text("Conversation usage", "对话用量")
            var inventory = query.model == nil ? snapshot.filteredInventory(
                provider: query.provider, search: query.search, since: query.since
            ) : []
            if let id = query.session {
                inventory = ConversationUsage.matching(sessionID: id, records: records, inventory: inventory).inventory
            }
            rows = ConversationUsage.group(records, inventory: inventory).map { group in
                Rollup(
                    group.title, provider: group.id.provider, conversationID: group.id.conversationID,
                    origin: group.id.origin, source: group.source, project: group.project, latest: group.latest,
                    usage: UsageSummary(group.records, pricing: pricing),
                    models: modelRollups(group.records, pricing: pricing), members: group.members.map(\.conversationID)
                )
            }
        case "models":
            title = language.text("Model usage", "模型用量")
            rows = modelRollups(records, pricing: pricing)
        default:
            title = language.text("Usage overview", "用量概览")
            let groups = Dictionary(grouping: records, by: \.provider)
            rows = snapshot.settings.orderedProviders.compactMap { provider in
                guard let events = groups[provider] else { return nil }
                return Rollup(provider.name, provider: provider, usage: UsageSummary(events, pricing: pricing))
            }
        }

        let totals = UsageSummary(records, pricing: pricing)
        if query.json {
            struct Report: Encodable {
                let summary: UsageSummary
                let rows: [Rollup]
                let sources: [SourceStatus]?
                let accounts: [AccountStatus]?
                let remote: [String: String]?
            }
            try writeJSON(Report(
                summary: totals, rows: rows,
                sources: includeReadings ? snapshot.sources.filter { query.provider == nil || $0.provider == query.provider } : nil,
                accounts: includeReadings ? snapshot.accounts.filter { query.provider == nil || $0.provider == query.provider } : nil,
                remote: includeReadings ? snapshot.remoteStatus : nil
            ))
            return
        }

        print(title)
        print(metricLine(totals))
        if rows.isEmpty {
            print(language.text("No usage records match this view.", "暂无符合筛选条件的用量记录。"))
        }
        for row in rows {
            printRollup(row, indent: "  ", includeProvider: command != "overview")
            for model in row.models ?? [] {
                printRollup(model, indent: "    ", includeProvider: false)
            }
        }
        if includeReadings {
            print("\n" + language.text("Usage sources", "用量来源"))
            try sources(snapshot, provider: query.provider, json: false)
            print("\n" + language.text("Account quota", "账户配额"))
            try accounts(snapshot, provider: query.provider, json: false)
        }
    }

    private func modelRollups(_ records: [UsageRecord], pricing: PricingCatalog) -> [Rollup] {
        let models = Dictionary(grouping: records) {
            ModelKey(provider: $0.provider, model: $0.model, vendor: $0.modelVendor)
        }
        return models.map { key, events in
            Rollup(
                key.model ?? "Unknown model", provider: key.provider, modelVendor: key.vendor,
                usage: UsageSummary(events, pricing: pricing)
            )
        }.sorted {
            if $0.usage.total.sum != $1.usage.total.sum { return $0.usage.total.sum > $1.usage.total.sum }
            return [$0.name, $0.provider?.rawValue ?? "", $0.modelVendor ?? ""]
                .lexicographicallyPrecedes([$1.name, $1.provider?.rawValue ?? "", $1.modelVendor ?? ""])
        }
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
        let hitRate = usage.cacheHitRate.map {
            $0.formatted(.percent.precision(.fractionLength(0...2))) + (usage.cacheHitRateEvents < usage.eventCount ? " +" : "")
        } ?? "—"
        return [
            language.text("Tokens", "Token") + " " + usage.total.text,
            language.text("Input", "输入") + " " + usage.input.text,
            language.text("Output", "输出") + " " + usage.output.text,
            language.text("Cache hit", "缓存命中") + " " + usage.cacheHit.text,
            language.text("Cache hit rate", "缓存命中率") + " " + hitRate,
            language.text("Cache miss", "未命中缓存") + " " + usage.cacheMiss.text,
            language.text("Cache write", "缓存写入") + " " + usage.cacheWrite.text,
            language.text("Cache tokens", "缓存 Token") + " " + usage.cacheTokens.text,
            language.text("Reasoning", "推理") + " " + usage.reasoning.text,
            language.text("Estimated cost", "预估成本") + " " + usage.cost.text,
            language.text("Requests", "请求") + " " + usage.eventCount.formatted(),
        ].joined(separator: " · ")
    }

    private func sources(_ snapshot: UsageSnapshot, provider: Provider?, json: Bool) throws {
        let entries = snapshot.sources.filter { provider == nil || $0.provider == provider }
        if json {
            struct Report: Encodable {
                let sources: [SourceStatus]
                let remote: [String: String]
            }
            try writeJSON(Report(sources: entries, remote: snapshot.remoteStatus))
            return
        }
        if entries.isEmpty { print(language.text("No source checks in this process.", "当前进程尚未检查数据源。")) }
        for item in entries {
            let status = switch item.label {
            case "Read error": language.text(item.label, "读取错误")
            case "Usage available": language.text(item.label, "已读取用量")
            case "No usage in source": language.text(item.label, "数据源无用量")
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

    private func accounts(_ snapshot: UsageSnapshot, provider: Provider?, json: Bool) throws {
        let entries = snapshot.accounts.filter { provider == nil || $0.provider == provider }
        if json {
            try writeJSON(entries)
            return
        }
        if entries.isEmpty { print(language.text("No account checks in this process.", "当前进程尚未检查账号。")) }
        printAccounts(entries)
    }

    private func printAccounts(_ entries: [AccountStatus]) {
        for account in entries {
            let name = [account.provider.name, account.planName.map(Self.safe)].compactMap { $0 }.joined(separator: " · ")
            print(name + " · " + (account.executablePath == nil
                ? language.text("CLI unavailable", "未找到 CLI")
                : language.text("CLI available", "已安装 CLI")))
            if let path = account.executablePath { print("  " + Self.safe(path)) }
            for window in account.windows {
                let title = Self.safe(language.quotaTitle(window.name))
                let percentage = window.usedPercent.formatted(.number.precision(.fractionLength(0...2)))
                var detail = "  \(title) · \(percentage)% \(language.text("used", "已用"))"
                if let reset = window.resetsAt { detail += " · \(language.text("resets", "重置时间")) \(reset.ISO8601Format())" }
                print(detail)
            }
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
            let records = query.records(in: snapshot)
            let changedUsage = snapshot.scannedAt != previousScan || records.count != previousCount
            let changedAccounts = snapshot.accounts.filter { previousAccounts[$0.provider] != $0.checkedAt }
            if changedUsage || !changedAccounts.isEmpty {
                if query.json {
                    try writeJSON(Status(
                        timestamp: Date(), summary: UsageSummary(records, pricing: snapshot.pricing),
                        accounts: snapshot.accounts, remote: snapshot.remoteStatus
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
            print(language.text("Theme", "主题") + " · " + (settings.theme ?? .system).rawValue)
            print(language.text("Provider logos", "提供商图标") + " · " + settings.providerLogoStyle.rawValue)
            print(language.text("Menu bar", "菜单栏") + " · " + status(settings.showMenuBar))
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
                   settings.menuBar.measure.rawValue, settings.menuBar.order.rawValue].joined(separator: " · "))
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
            guard arguments.count == 2, let theme = DisplayTheme(rawValue: arguments[1].lowercased()) else {
                throw failure("Theme must be system, light, or dark.", "主题必须为 system、light 或 dark。")
            }
            update = { $0.theme = theme }
        case "logo-style":
            guard arguments.count == 2, let style = ProviderLogoStyle(rawValue: arguments[1].lowercased()) else {
                throw settingsUsage()
            }
            update = { $0.providerLogoStyle = style }
        case "claude-switch":
            guard arguments.count == 2, let preference = ClaudeSwitchPreference(rawValue: arguments[1]) else {
                throw settingsUsage()
            }
            update = { $0.claudeSwitchPreference = preference }
        case "provider-order", "menu-providers":
            guard arguments.count == 2 else { throw settingsUsage() }
            let input = arguments[1]
            let ids: [Provider]?
            if (setting == "provider-order" && input == "default")
                || (setting == "menu-providers" && input == "all") {
                ids = nil
            } else if setting == "menu-providers" && input == "none" {
                ids = []
            } else {
                let parts = input.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
                let parsed = try parts.map { try Self.provider($0, language: language) }
                guard !parsed.isEmpty, Set(parsed).count == parsed.count else { throw settingsUsage() }
                ids = parsed
            }
            update = {
                if setting == "provider-order" { $0.providerOrder = ids }
                else { $0.menuBar.visibleProviders = ids }
            }
        case "menu-label":
            guard arguments.count == 2, let label = MenuBarLabelStyle(rawValue: arguments[1]) else { throw settingsUsage() }
            update = { $0.menuBar.label = label }
        case "menu-layout":
            guard arguments.count == 2, let layout = MenuBarDensity(rawValue: arguments[1]) else { throw settingsUsage() }
            update = { $0.menuBar.density = layout }
        case "menu-measure":
            guard arguments.count == 2, let measure = MenuBarMeasure(rawValue: arguments[1]) else { throw settingsUsage() }
            update = { $0.menuBar.measure = measure }
        case "menu-order":
            guard arguments.count == 2, let order = MenuBarOrder(rawValue: arguments[1]) else { throw settingsUsage() }
            update = { $0.menuBar.order = order }
        case "menu-bar", "dock", "price-auto", "update-auto":
            guard arguments.count == 2 else { throw settingsUsage() }
            let enabled = try toggle(arguments[1])
            update = {
                switch setting {
                case "menu-bar": $0.showMenuBar = enabled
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
            update = try pollingUpdate(arguments)
        default:
            throw settingsUsage()
        }
        let saved = try await engine.updateSettings(update)
        print(saved.language.text("Settings saved.", "设置已保存。"))
    }

    private func pollingUpdate(_ arguments: [String]) throws -> @Sendable (inout AppSettings) -> Void {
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
        return { settings in
            for kind in kinds { settings.setPollingInterval(seconds, kind: kind, for: provider) }
        }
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
                let executable = URL(filePath: CommandLine.arguments[0])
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
        let message = imported ? (usage == nil ? language.text("No Cursor usage CSV has been imported.", "尚未导入 Cursor 用量 CSV。") : nil)
            : snapshot.cursorAccountUsageMessage
        if arguments.contains("--json") {
            struct Report: Encodable {
                let report: CursorAccountUsage?
                let message: String?
            }
            try writeJSON(Report(report: usage, message: message))
            return
        }
        print(language.text("Cursor account activity", "Cursor 账户活动"))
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
            ? language.text("Cursor desktop capture is enabled.", "已启用 Cursor 桌面端采集。")
            : language.text("Cursor desktop capture is disabled.", "已关闭 Cursor 桌面端采集。"))
    }

    private func importUsage(_ arguments: [String]) async throws {
        guard let path = arguments.first else {
            throw failure("Provide the path to a usage file.", "请提供用量文件路径。")
        }
        let query = try Query(Array(arguments.dropFirst()), language: language)
        let count = try await engine.importFile(URL(filePath: path), provider: query.provider)
        let accountCSV = URL(filePath: path).pathExtension.lowercased() == "csv"
        let message = accountCSV ? language.text("Cursor account events imported", "已导入 Cursor 账户事件")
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
            throw failure("Pipe a Cursor or Grok structured stream to token-usage capture cursor|grok.",
                          "请将 Cursor 或 Grok 的结构化输出用管道传入 token-usage capture cursor|grok。")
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
                Self.safe(source.name), source.url.absoluteString,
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
        let id = value.lowercased()
        if id == "claudecode" || id == "claude-code" { return .claude }
        guard let provider = Provider(rawValue: id) else {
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
          token-usage [overview|sessions|models] [--provider ID] [--days N] [--model NAME]
                [--session ID] [--search TEXT] [--json] [--cached]
          token-usage refresh [--provider ID] [--json]
          token-usage scan [--provider ID] [--json]
          token-usage watch [--provider ID] [--every DISPLAY_SECONDS] [--json]
          token-usage sources [--provider ID] [--json]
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
          token-usage settings theme system|light|dark
          token-usage settings logo-style official|monochrome
          token-usage settings claude-switch ask|nextLaunch
          token-usage settings polling PROVIDER|all usage|quota|both MINUTES|off|default
            \(PollingInterval.inputHint(language))
            \(language.text("Run token-usage help settings polling for bulk settings and reset examples.", "运行 token-usage help settings polling 查看批量设置及恢复默认值的示例。"))
          token-usage settings menu-bar|dock|price-auto on|off
          token-usage settings provider-order ID,ID,…|default
          token-usage settings menu-providers ID,ID,…|all|none
          token-usage settings menu-label iconOnly|tokensToday|quota
          token-usage settings menu-layout compact|detailed
          token-usage settings menu-measure used|remaining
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
          token-usage export FILE|- [--provider ID] [--days N] [--cached]
          token-usage capture cursor|grok < output.jsonl

        \(language.text("Provider IDs", "CLI 标识")) · \(Provider.allCases.map(\.rawValue).joined(separator: ", "))
        \(language.text("Examples and options", "示例与选项")) · token-usage help COMMAND
        """)
    }

    private func helpTopic(_ command: String, subcommand: String?) -> String {
        command == "settings" && subcommand == "polling" ? "polling" : command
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

            \(language.text("Account and API key profiles", "支持账户与 API 密钥配置")) · codex, claude, grok, opencode, kimi
            \(language.text("Cursor device sign-in uses agent login. Cursor named profiles use a CLI API key.", "Cursor 设备登录使用 agent login，Cursor 命名配置使用 CLI API 密钥。"))
            \(language.text("Gemini API keys and gcloud apply to Antigravity.", "Gemini API 密钥和 gcloud 适用于 Antigravity。"))
            \(language.text("Devin uses its own account sign-in.", "Devin 使用自己的账户登录方式。"))
            \(language.text("Account selection applies to new managed commands and quota checks.", "所选账户用于新启动的托管命令和配额检查。"))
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
        case "overview", "sessions", "models", "scan", "watch", "sources", "accounts":
            print("""
            token-usage \(command) [--provider ID] [--model NAME] [--session ID] [--days N]
                [--search TEXT] [--cached] [--json]
            token-usage watch [--every DISPLAY_SECONDS]

            \(language.text("Use --cached to query saved data without a new check. Watch uses per-provider polling settings.", "使用 --cached 读取已保存的数据。持续监视使用每个提供商自己的检测间隔。"))
            \(language.text("Sessions includes locally indexed Cursor IDE conversations.", "sessions 包含在本机编入索引的 Cursor IDE 对话。"))
            """)
        case "settings":
            help()
        case "polling":
            let defaults = PollingInterval.format(minutesFrom: PollingSettings.defaultIntervalSeconds)
            print("""
            token-usage settings polling PROVIDER|all usage|quota|both MINUTES|off|default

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

            \(language.text("Cursor account activity is grouped by day and model. Sessions lists the local conversations.", "Cursor 账户活动按日期和模型归组。sessions 列出本机对话。"))
            \(language.text("Import a Cursor Dashboard usage CSV, then use --imported to read its separate account report.", "导入 Cursor 账户面板的用量 CSV 后，可用 --imported 查看单独的账户报告。"))
            """)
        case "cursor-hooks":
            print("""
            token-usage cursor-hooks enable|disable|status

            \(language.text("Enable a Cursor desktop completion hook to capture reported token counters. Existing hooks are preserved.", "启用 Cursor 桌面端的完成钩子以采集 Token 计数。保留现有钩子。"))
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
            token-usage export FILE|- [--provider ID] [--model NAME] [--session ID] [--days N] [--search TEXT] [--cached]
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
