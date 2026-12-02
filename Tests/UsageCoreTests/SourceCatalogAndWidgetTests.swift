import Foundation
import Testing
@testable import UsageCore
import WidgetData

@Test func grokBuildNamesKeepExistingSourceIDs() {
    #expect(Provider.cursor.name == "Grok Build")
    #expect(Provider.grok.name == "Grok Build CLI")
    #expect(SourceCatalog.match("Grok Build") == .cursor)
    #expect(SourceCatalog.match("Grok Build CLI") == .grok)
    #expect(SourceCatalog.match("cursor") == .cursor)
    #expect(SourceCatalog.match("grok") == .grok)
    #expect(SourceCatalog.match("grok-build") == .grok)
    #expect(AppLanguage.simplifiedChinese.quotaTitle("Cursor Models") == "Grok Build 模型")
}

@Test func compactTokenCountsUseSharedUnits() {
    let counts: [Int64] = [999, 12_000, 1_250_000, 120_000_000, 1_250_000_000]
    let expected = ["999", "12K", "1.2M", "120M", "1.2B"]
    #expect(counts.map { TokenCountDisplay.compact($0) } == expected)
    #expect(counts.map { TokenCountDisplay.compact(Double($0)) } == expected)
}

@Test func sourceChoicesKeepDetectionAndManualPathsIndependent() throws {
    var settings = AppSettings()
    var snapshot = UsageSnapshot()
    snapshot.records = [
        UsageRecord(provider: .claude, conversationID: "local", eventID: "1", model: "known", timestamp: Date(), tokens: TokenCounts(total: 1)),
        UsageRecord(provider: .gemini, conversationID: "remote", eventID: "2", model: "known", timestamp: Date(), tokens: TokenCounts(total: 1), origin: "ssh"),
    ]
    #expect(settings.activeSources(in: snapshot) == [.claude, .gemini])
    #expect(settings.activeSources(in: snapshot, matchingOrigin: { $0 == nil }) == [.claude])
    snapshot.sources = [SourceStatus(provider: .kiro, files: 0, failures: 0, events: 0, note: nil, detected: true)]
    #expect(settings.activeSources(in: snapshot, matchingOrigin: { $0 == nil }) == [.claude, .kiro])
    snapshot.sources = []
    #expect(SourceCatalog.match("GitHub Copilot Chat") == .copilotChat)
    #expect(SourceCatalog.match("pi-dots") == .dots)
    #expect(SourceCatalog.matches(.dsh, query: "deepseek"))
    #expect(throws: UsageError.self) { try settings.setSource(.acode, mode: .added, path: "relative/path") }
    try settings.setSource(.acode, mode: .added, path: "/tmp/a/../fixture")
    try settings.setSource(.acode, mode: .removed)
    let reloaded = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(settings))
    #expect(reloaded.sourcePreference(for: .acode).path == "/tmp/fixture")
    #expect(!reloaded.activeSources(in: snapshot).contains(.acode))
    settings.restoreSource(.acode)
    #expect(settings.activeSources(in: snapshot, matchingOrigin: { $0 == nil }) == [.claude, .acode])

    let original = settings
    try settings.setSource(.acode, mode: .removed)
    var cli = original
    try cli.setSource(.acode, mode: .added, path: "/tmp/second")
    try cli.setSource(.openclaw, mode: .added)
    cli.mergeSourceChanges(from: original, to: settings)
    #expect(cli.sourcePreference(for: .acode).mode == .removed)
    #expect(cli.sourcePreference(for: .acode).path == "/tmp/second")
    #expect(cli.sourcePreference(for: .openclaw).mode == .added)
}

@Test func extendedReaderBridgesInstalledEvidenceUsageAndQuotaIndependently() throws {
    let manager = FileManager.default
    let home = manager.temporaryDirectory.appending(path: "extended-reader-\(UUID())")
    try manager.createDirectory(at: home, withIntermediateDirectories: true)
    defer { try? manager.removeItem(at: home) }
    func write(_ relative: String, _ value: Data, executable: Bool = false) throws -> URL {
        let file = home.appending(path: relative)
        try manager.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try value.write(to: file)
        if executable { try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path) }
        return file
    }

    let plist = try PropertyListSerialization.data(fromPropertyList: ["CFBundleExecutable": "Kiro"], format: .xml, options: 0)
    _ = try write("Applications/kIrO.aPP/Contents/Info.plist", plist)
    _ = try write("Applications/kIrO.aPP/Contents/MacOS/Kiro", Data("fixture must never execute".utf8), executable: true)
    _ = try write("bin/code", Data("fixture is not Every Code".utf8), executable: true)
    let geminiRoot = home.appending(path: "different Gemini home")
    _ = try write("different Gemini home/.gemini/settings.json", Data("{}".utf8))
    let json = """
    {"sessionId":"fixture-session","messages":[{"type":"gemini","id":"fixture-response","model":"gemini-fixture",
      "timestamp":"2026-11-28T10:00:00Z","tokens":{"input":5,"output":3,"total":8},"content":"fixture ignored"}]}
    """
    _ = try write("different Gemini home/.gemini/tmp/project/chats/session-fixture.json", Data(json.utf8))
    let now = Date().ISO8601Format()
    let summary = "[\(now)] {\"qoderUsage\":{\"userType\":\"Pro\",\"userQuota\":{\"used\":12,\"total\":30,\"remaining\":18}}}"
    let log = try write("qoder logs/main.log", Data(summary.utf8))
    let context = ScanContext(home: home, environment: [
        "PATH": home.appending(path: "bin").path,
        "GEMINI_CLI_HOME": geminiRoot.path,
        "QODER_LOG_ROOT": log.deletingLastPathComponent().path,
        "CODEX_HOME": home.appending(path: "codex-scope").path,
        "OPENAI_API_KEY": "excluded-fixture-key",
        "TOKEN_USAGE_FUTURE_CREDENTIAL_PATH": "excluded-fixture-credential-location",
    ])
    #expect(ExtendedCollector.environment(context)["CODEX_HOME"] != nil)
    #expect(ExtendedCollector.environment(context)["OPENAI_API_KEY"] == nil)
    #expect(ExtendedCollector.environment(context)["TOKEN_USAGE_FUTURE_CREDENTIAL_PATH"] == nil)

    let metadata = try fixtureRead(["kiro", Provider.everyCode.rawValue, "gemini"].map {
        ["id": $0, "read": false, "installedOnly": true]
    }, in: context)
    #expect(metadata["kiro"]?.detected == true)
    #expect(metadata[Provider.everyCode.rawValue]?.detected == false)
    #expect(metadata["gemini"]?.detected == true)
    #expect(metadata["gemini"]?.files == 0)
    #expect(metadata.values.allSatisfy { $0.records.isEmpty })

    let reading = try fixtureRead([
        ["id": "gemini", "read": true],
        ["id": "qoder", "read": false, "quota": true],
    ], in: context)
    #expect(reading["kiro"] == nil)
    #expect(reading["gemini"]?.records.count == 1)
    #expect(reading["gemini"]?.records.first?.conversationID == "fixture-session")
    #expect(reading["gemini"]?.records.first?.tokens.total == 8)
    #expect(reading["qoder"]?.quota?.windows.first?.remainingAmount == 18)
    let checkedAt = try #require(reading["qoder"]?.quota?.checkedAt)
    #expect(abs(checkedAt.timeIntervalSinceNow) < 120)
}

@Test func widgetSnapshotKeepsHostScopedAggregatesAndTrackedQuota() throws {
    var snapshot = UsageSnapshot()
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = .gmt
    let now = Date(timeIntervalSince1970: 1_800_001_000)
    snapshot.records = [
        UsageRecord(provider: .codex, conversationID: "sensitive-identity", eventID: "sensitive-event", model: "measured-model",
                    timestamp: now, tokens: TokenCounts(input: 3, output: 2), title: "sensitive-title", project: "/sensitive-path"),
        UsageRecord(provider: .kimi, conversationID: "remote-identity", eventID: "remote-event", model: "remote-model",
                    timestamp: now, tokens: TokenCounts(total: 900), origin: "remote-test"),
        UsageRecord(provider: .cursor, conversationID: "outside-window", eventID: "older", model: "uncounted",
                    timestamp: now.addingTimeInterval(-400 * 86_400), tokens: TokenCounts(total: 700)),
    ]
    snapshot.accounts = [AccountStatus(provider: .codex, executablePath: "/sensitive-executable", windows: [
        QuotaWindow(name: "Five-hour limit", usedPercent: 25, resetsAt: now.addingTimeInterval(3600)),
    ], checkedAt: now, message: "sensitive-diagnostic", planName: "Plus")]
    try snapshot.settings.setQuotaAccountAlias("Personal", for: .codex, profileID: nil)
    let widget = snapshot.widgetSnapshot(now: now, calendar: calendar)
    #expect(widget.remoteHosts == ["remote-test"])
    #expect(widget.days.filter { UsageWidgetSnapshot.includes($0.origin, in: "local") }.map(\.total) == [5])
    #expect(widget.days.filter { UsageWidgetSnapshot.includes($0.origin, in: "remote:remote-test") }.map(\.total) == [900])
    #expect(widget.days.filter { UsageWidgetSnapshot.includes($0.origin, in: "all") }.compactMap(\.total).reduce(0, +) == 905)
    #expect(widget.days.map(\.conversationCount) == [1, 1])
    #expect(widget.models.map(\.model) == ["measured-model", "remote-model"])
    #expect(widget.accounts.first?.windows.first?.remainingPercent == 75)
    #expect(widget.accounts.first?.accountName == nil)
    let encoded = String(decoding: try JSONEncoder().encode(widget), as: UTF8.self)
    #expect(!encoded.contains("sensitive"))
    #expect(!encoded.contains("remote-identity"))
    #expect(!encoded.contains("remote-event"))
    #expect(!encoded.contains("outside-window"))
    #expect(!encoded.contains("Personal"))
}

@Test func widgetQuotaUsesPreferredHostWhileKeepingIndividualHostWindows() throws {
    func account(_ used: Double) -> AccountStatus {
        AccountStatus(provider: .cursor, executablePath: nil,
                      windows: [QuotaWindow(name: "Plan", usedPercent: used, resetsAt: nil)], checkedAt: nil, message: nil)
    }
    var snapshot = UsageSnapshot()
    let digest = HostAccountIdentity.digest("widget@example.com")
    snapshot.accounts = [account(10)]
    snapshot.accountIdentities[.cursor] = [
        UsageAccountIdentity(provider: .cursor, profileID: nil, isSelected: true, profileName: nil,
                             loginName: "widget@example.com", hostIdentity: digest),
    ]
    snapshot.settings.remoteHosts = [try RemoteHost(destination: "box")]
    snapshot.remoteHostSettings["box"] = RemoteHostSettings(
        sources: [:], polling: [:], accounts: [RemoteAccountReading(status: account(30), identityKey: digest)], checkedAt: nil
    )

    let initial = snapshot.widgetSnapshot()
    #expect(initial.quotaAccounts(for: "all").map(\.origin) == [nil])
    #expect(initial.quotaAccounts(for: "local").first?.windows.first?.usedPercent == 10)
    #expect(initial.quotaAccounts(for: "remote:box").first?.windows.first?.usedPercent == 30)

    let key = try #require(HostAccountIdentity.key(digest, provider: .cursor))
    snapshot.settings.setPreferredHost(.remote("box"), for: key)
    let widget = snapshot.widgetSnapshot()
    let restored = try JSONDecoder().decode(UsageWidgetSnapshot.self, from: JSONEncoder().encode(widget))
    #expect(restored.quotaAccounts(for: "all").map(\.origin) == ["box"])
    #expect(restored.quotaAccounts(for: "all").first?.windows.first?.usedPercent == 30)
    #expect(restored.quotaAccounts(for: "remote:offline").isEmpty)
}

@Test func widgetPlanNamesFollowMultipleAccountsAndAliases() throws {
    let id = UUID().uuidString
    let account = AccountStatus(provider: .codex, executablePath: nil, windows: [
        QuotaWindow(name: "Weekly limit", usedPercent: 25, resetsAt: nil),
    ], checkedAt: nil, message: nil)
    var snapshot = UsageSnapshot()
    snapshot.accountIdentities[.codex] = [
        UsageAccountIdentity(provider: .codex, profileID: nil, isSelected: true, profileName: nil, loginName: "Personal"),
        UsageAccountIdentity(provider: .codex, profileID: id, isSelected: false, profileName: "Work", loginName: nil),
    ]
    snapshot.codexAccounts = [
        CodexAccountQuota(profileID: nil, label: "Personal", status: account, isSelected: true),
        CodexAccountQuota(profileID: id, label: "Work", status: account, isSelected: false),
    ]
    try snapshot.settings.setQuotaAccountAlias("Studio", for: .codex, profileID: id)
    #expect(snapshot.widgetSnapshot().accounts.compactMap(\.accountName) == ["Personal", "Studio"])
}

@Test func widgetUsesPreferredQuotaWindowAcrossHostsWithoutRefreshingUsage() throws {
    let now = Date()
    let weekly = QuotaWindow(name: "Weekly limit", usedPercent: 90, resetsAt: nil, durationMinutes: 10_080)
    let short = QuotaWindow(name: "Five-hour limit", usedPercent: 8, resetsAt: nil, durationMinutes: 300)
    let account = AccountStatus(provider: .claude, executablePath: nil, windows: [weekly, short], checkedAt: now, message: nil)
    var snapshot = UsageSnapshot()
    snapshot.accounts = [account]
    snapshot.settings.remoteHosts = [try RemoteHost(destination: "test-host")]
    snapshot.remoteHostSettings["test-host"] = RemoteHostSettings(
        sources: [:], polling: [:], accounts: [RemoteAccountReading(status: account)], checkedAt: now
    )
    snapshot.usageRevision = 1
    var cache = WidgetUsageCache()
    let initial = snapshot.widgetSnapshot(now: now, cache: &cache)
    snapshot.settings.menuBar.quotaWindowPreference = .other
    let changed = snapshot.widgetSnapshot(now: now, cache: &cache)
    for host in ["local", "remote:test-host", "all"] {
        let initialRows = initial.quotaAccounts(for: host)
        let changedRows = changed.quotaAccounts(for: host)
        #expect(!initialRows.isEmpty && initialRows.allSatisfy { $0.windows.map(\.usedPercent) == [8, 90] })
        #expect(initialRows.count == changedRows.count)
        #expect(changedRows.allSatisfy { $0.windows.map(\.usedPercent) == [90, 8] })
    }
}

@Test func themeInheritancePreservesIndependentSurfaceOverridesAndWidgetBrightness() throws {
    var snapshot = UsageSnapshot()
    #expect(snapshot.settings.appearance(for: .widgets) == .standard)
    snapshot.settings.setAppearance(.glass, for: .menu)
    snapshot.settings.theme = .dark
    #expect(snapshot.settings.appearance(for: .menu) == .glass)
    #expect(snapshot.widgetSnapshot().darkAppearance == true)

    snapshot.settings.theme = .glass
    #expect(snapshot.settings.appearance(for: .app) == .glass)
    #expect(snapshot.widgetSnapshot().glass == true)
    #expect(snapshot.widgetSnapshot().darkAppearance == nil)
    snapshot.settings.setAppearance(.standard, for: .widgets)

    snapshot.settings = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(snapshot.settings))
    #expect(snapshot.widgetSnapshot().glass == false)
    #expect(snapshot.settings.appearance(for: .app) == .glass)
    snapshot.settings.setAppearance(nil, for: .widgets)
    #expect(snapshot.widgetSnapshot().glass == true)

    snapshot.settings.theme = .light
    #expect(snapshot.settings.appearance(for: .app) == .standard)
    #expect(snapshot.settings.appearance(for: .menu) == .glass)
    #expect(snapshot.widgetSnapshot().darkAppearance == false)
}

@Test func widgetSnapshotPublishesItsOwnThemeAndMaterialAfterSettingsRoundTrip() throws {
    var snapshot = UsageSnapshot()
    snapshot.settings.setTheme(.dark, for: .app)
    #expect(snapshot.settings.theme(for: .menu) == .system)
    #expect(snapshot.widgetSnapshot().darkAppearance == nil)

    snapshot.settings.setTheme(.light, for: .menu)
    snapshot.settings.setTheme(.dark, for: .widgets)
    snapshot.settings.setAppearance(.glass, for: .widgets)
    snapshot.settings.setAppearance(.standard, for: .menu)
    snapshot.settings.setTheme(.system, for: .app)

    snapshot.settings = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(snapshot.settings))
    #expect(snapshot.settings.theme(for: .app) == .system)
    #expect(snapshot.settings.theme(for: .menu) == .light)
    #expect(snapshot.settings.theme(for: .widgets) == .dark)
    #expect(snapshot.settings.appearance(for: .menu) == .standard)
    let widget = snapshot.widgetSnapshot()
    #expect(widget.darkAppearance == true)
    #expect(widget.glass == true)

    snapshot.settings.setTheme(.system, for: .widgets)
    #expect(snapshot.widgetSnapshot().darkAppearance == nil)
    #expect(snapshot.widgetSnapshot().glass == true)
}

@Test func cachedWidgetSeriesRespectFutureEventsQuotaAndSourceChanges() throws {
    let calendar = Calendar(identifier: .gregorian)
    let now = calendar.startOfDay(for: Date()).addingTimeInterval(1800)
    var snapshot = UsageSnapshot()
    func record(_ id: String, offset: Double, _ amount: Int64, host: String? = nil) -> UsageRecord {
        UsageRecord(provider: .codex, conversationID: id, eventID: id, model: "m",
                    timestamp: now.addingTimeInterval(offset), tokens: .init(total: amount), origin: host)
    }
    snapshot.records = [record("now", offset: 0, 3), record("later", offset: 60, 6), record("remote", offset: 0, 9, host: "server")]
    snapshot.recordIndex = UsageRecordIndex(snapshot.records)
    snapshot.usageRevision = 42
    var cache = WidgetUsageCache()
    let initial = snapshot.widgetSnapshot(now: now, calendar: calendar, cache: &cache)
    #expect(initial.days.compactMap(\.total).reduce(0, +) == 12)
    #expect(snapshot.todayTokens(origin: .all, settings: snapshot.settings).sum == 18)
    let after = now.addingTimeInterval(60)
    let later = snapshot.widgetSnapshot(now: after, calendar: calendar, cache: &cache)
    #expect(later.days.compactMap(\.total).reduce(0, +) == 18)
    #expect(snapshot.widgetSnapshot(now: now, calendar: calendar, cache: &cache) == initial)
    try snapshot.settings.setSource(.codex, mode: .removed)
    let remote = snapshot.widgetSnapshot(now: after, calendar: calendar, cache: &cache)
    #expect(remote.days.map(\.total) == [9])
    #expect(snapshot.todayTokens(origin: .local, settings: snapshot.settings).knownEvents == 0)
    #expect(snapshot.todayTokens(origin: .all, settings: snapshot.settings).sum == 9)
    snapshot.records.removeAll()
    #expect(snapshot.measuredProviders.isEmpty && snapshot.usageRevision == nil)
    #expect(snapshot.widgetSnapshot(now: after, calendar: calendar, cache: &cache).days.isEmpty)
}

@Test func quotaWidgetGroupsAccountsAndUsesPreferredActiveWindowsWithinItsRowBudget() {
    let now = Date()
    func window(_ name: String, expired: Bool = false) -> UsageWidgetWindow {
        UsageWidgetWindow(name: name, usedPercent: 16, resetsAt: expired ? now : nil,
                          remainingAmount: nil, limitAmount: nil, unit: nil)
    }
    func account(_ alias: String?, _ windows: [UsageWidgetWindow]) -> UsageWidgetAccount {
        UsageWidgetAccount(provider: "codex", planName: "Pro", windows: windows, checkedAt: now, accountName: alias)
    }
    let accounts = [account(nil, []), account("Work", [window("old", expired: true), window("5h"), window("week")]),
                    account("Personal", [window("primary"), window("secondary")]), account("Test", [window("single")])]
    let compact = WidgetQuotaList(accounts: accounts, now: now, slots: 2, detailed: false)
    #expect(compact.groups.map(\.account.accountName) == ["Work", "Personal"])
    #expect(compact.groups.map { $0.windows.map(\.name) } == [["5h"], ["primary"]])
    #expect(compact.hiddenCount == 1)
    let detailed = WidgetQuotaList(accounts: accounts, now: now, slots: 8, detailed: true)
    #expect(detailed.groups.map { $0.windows.map(\.name) } == [["5h", "week"], ["primary", "secondary"], ["single"]])
    #expect(detailed.hiddenCount == 1)
    let single = WidgetQuotaList(accounts: [accounts[1]], now: now, slots: 6, detailed: true)
    #expect(single.groups.first?.windows.map(\.name) == ["5h", "week", "old"])
    #expect(single.hiddenCount == 0)
}

@Test func rollingWidgetsScopeHourlyEventsAndExpireThemWhileTheAppIsClosed() throws {
    let now = try #require(ISO8601DateFormatter().date(from: "2026-03-08T19:32:14Z"))
    let start = now.addingTimeInterval(-86400)
    var snapshot = UsageSnapshot()
    for (index, offset) in [-1, 0, 17, 3601, 86399, 86400, 86401].enumerated() {
        snapshot.records.append(UsageRecord(provider: .codex, conversationID: "c", eventID: String(index), model: "fixture",
            timestamp: start.addingTimeInterval(Double(offset)), tokens: TokenCounts(total: 100),
            origin: offset == 17 ? "builder" : nil, reportedCostUSD: 1))
    }
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = try #require(TimeZone(identifier: "America/Los_Angeles"))
    let widget = snapshot.widgetSnapshot(now: now, calendar: calendar)
    let encoded = try JSONEncoder().encode(widget)
    let saved = try JSONDecoder().decode(UsageWidgetSnapshot.self, from: encoded)
    let interval = DateInterval(start: start, end: now)
    let rows = saved.hourlyModels(in: interval, host: "local", provider: "codex")
    #expect(rows.count == 3 && rows.allSatisfy { $0.total == 100 && $0.cost == 1 })
    #expect(rows.map(\.day).sorted() == [start, start.addingTimeInterval(3600), start.addingTimeInterval(23 * 3600)])
    #expect(saved.hourlyModels(in: interval, host: "remote:builder", provider: nil).map(\.total) == [100])
    #expect(saved.hourlyModels(in: interval, host: "all", provider: nil).compactMap(\.total).reduce(0, +) == 400)
    #expect(saved.hourlyModels(in: interval, host: "all", provider: "claude").isEmpty)
    let later = DateInterval(start: start.addingTimeInterval(3602), duration: 86400)
    #expect(saved.hourlyModels(in: later, host: "all", provider: nil).compactMap(\.total).reduce(0, +) == 200)
    var legacy = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
    legacy.removeValue(forKey: "recentUsage")
    let old = try JSONDecoder().decode(UsageWidgetSnapshot.self, from: JSONSerialization.data(withJSONObject: legacy))
    #expect(old.recentUsage == nil && old.days == widget.days)
}
