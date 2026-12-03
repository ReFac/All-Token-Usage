import AppKit
import SwiftUI
import UniformTypeIdentifiers
import UsageCore
import WidgetData
import WidgetKit

@main
struct TokenUsageApp: App {
    @State private var model = UsageAppModel()
    @NSApplicationDelegateAdaptor(AppLifecycle.self) private var lifecycle

    var body: some Scene {
        Window("All Token Usage", id: "dashboard") {
            DashboardHost(model: model, lifecycle: lifecycle)
                .environment(\.usageSurfaceStyle, model.settings.appearance(for: .app))
                .surfaceColorScheme(model.settings.theme(for: .app))
                .task { model.start() }
                .onOpenURL { url in
                    if model.openWidgetURL(url) { lifecycle.showDashboard?() }
                }
                .fileImporter(
                    isPresented: $model.showImporter, allowedContentTypes: [.json, .commaSeparatedText, .plainText, .data]
                ) { result in
                    if let url = try? result.get() { model.importFile(url) }
                }
                .fileExporter(
                    isPresented: $model.showExporter, document: model.exportDocument,
                    contentType: .json, defaultFilename: "token-usage.json"
                ) { result in
                    model.finishedExport(result)
                }
        }
        .defaultSize(width: 1110, height: 750)
        .commands {
            CommandGroup(replacing: .appSettings) {
                Button(model.language.text("Settings…", "设置…")) {
                    model.page = .settings
                    lifecycle.showDashboard?()
                }
                .keyboardShortcut(",")
            }
            CommandGroup(after: .sidebar) {
                Button(model.settings.sidebar.isVisible ? model.language.text("Hide floating sidebar", "隐藏悬浮侧栏")
                       : model.language.text("Show floating sidebar", "显示悬浮侧栏")) {
                    model.modifySettings { $0.sidebar.isVisible.toggle() }
                }
            }
        }

        MenuBarExtra(isInserted: Binding(
            get: { model.settings.showMenuBar },
            set: { enabled in model.modifySettings { $0.showMenuBar = enabled } }
        )) {
            QuotaMenuSurface(model: model)
        } label: {
            MenuBarStatusLabel(model: model)
                .task {
                    lifecycle.model = model
                    model.start()
                }
        }
        .menuBarExtraStyle(.window)
    }
}

@MainActor
private final class AppLifecycle: NSObject, NSApplicationDelegate {
    var showDashboard: (() -> Void)?
    weak var model: UsageAppModel?
    private weak var dashboardWindow: NSWindow?

    func observeDashboard(_ window: NSWindow, model: UsageAppModel) {
        self.model = model
        if dashboardWindow !== window {
            let center = NotificationCenter.default
            if let dashboardWindow { center.removeObserver(self, name: nil, object: dashboardWindow) }
            dashboardWindow = window
            for name in [NSWindow.willCloseNotification, NSWindow.didBecomeKeyNotification,
                         NSWindow.didChangeOcclusionStateNotification, NSWindow.didMiniaturizeNotification,
                         NSWindow.didDeminiaturizeNotification] {
                center.addObserver(self, selector: #selector(dashboardChanged), name: name, object: window)
            }
        }
        model.setDashboardWindow(window)
    }

    @objc private func dashboardChanged(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, window === dashboardWindow else { return }
        if notification.name == NSWindow.willCloseNotification {
            model?.dashboardWillClose()
        } else if notification.name == NSWindow.didBecomeKeyNotification || notification.name == NSWindow.didDeminiaturizeNotification {
            model?.setDashboardWindow(window)
        } else {
            model?.updateDock()
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        model?.flushSettingsWrites()
        return .terminateNow
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows _: Bool) -> Bool {
        guard let showDashboard else { return true }
        showDashboard()
        return false
    }
}

private struct DashboardHost: View {
    @Environment(\.openWindow) private var openWindow
    let model: UsageAppModel
    let lifecycle: AppLifecycle
    @State private var showsReports = true

    var body: some View {
        DashboardView(model: model)
            .environment(\.dashboardWindowVisible, showsReports)
            .background {
                DashboardWindowObserver(changed: { showsReports = $0 },
                                        attached: { lifecycle.observeDashboard($0, model: model) })
            }
            .onAppear {
                lifecycle.model = model
                let open = openWindow
                lifecycle.showDashboard = { model.showDashboard(using: open) }
                model.showDashboardFromSidebar = { [weak model = model] in model?.showDashboard(using: open) }
            }
    }
}

struct WidgetNavigation: Identifiable {
    let id = UUID()
    let provider: Provider?
    let quota: Bool
    let origin: UsageOrigin
    let page: DashboardPage
    var period: UsageWindow? = nil
}

private actor WidgetPublisher {
    private var previous: UsageWidgetSnapshot?
    private var publishedRevision = 0
    private var history = WidgetUsageCache()
    private var lastSpeedHadOutput: Bool?
    private var lastSpeedReload = Date.distantPast
    private var lastSpeedReloadHadOutput = false

    private var directory: URL {
        let group = Bundle.main.object(forInfoDictionaryKey: "UsageWidgetAppGroup") as? String
        return UsageWidgetSnapshot.storageDirectory(home: group?.isEmpty == false ? nil : AppPaths().home)
    }

    func update(_ snapshot: UsageSnapshot, revision: Int) {
        guard revision > publishedRevision else { return }
        publishedRevision = revision
        let next = snapshot.widgetSnapshot(cache: &history)
        guard next.recentUsage != previous?.recentUsage || next.days != previous?.days || next.models != previous?.models || next.accounts != previous?.accounts
                || next.remoteHosts != previous?.remoteHosts || next.quotaScopes != previous?.quotaScopes
                || next.glass != previous?.glass || next.clearGlass != previous?.clearGlass || next.darkAppearance != previous?.darkAppearance
                || next.monochromeLogos != previous?.monochromeLogos || next.language != previous?.language else { return }
        do {
            try next.write(to: directory)
            let onlyQuotaChanged = previous.map {
                $0.recentUsage == next.recentUsage && $0.days == next.days && $0.models == next.models && $0.remoteHosts == next.remoteHosts
                    && $0.glass == next.glass && $0.clearGlass == next.clearGlass
                    && $0.darkAppearance == next.darkAppearance && $0.language == next.language
                    && $0.monochromeLogos == next.monochromeLogos
            } ?? false
            previous = next
            if onlyQuotaChanged {
                WidgetCenter.shared.reloadTimelines(ofKind: UsageWidgetSnapshot.quotaKind)
            } else {
                WidgetCenter.shared.reloadAllTimelines()
            }
        } catch {
            // A later refresh retries publication when the widget directory becomes available.
        }
    }

    func updateSpeed(_ reading: LiveOutputSpeed) {
        let hasOutput = !reading.sessions.isEmpty
        guard hasOutput || lastSpeedHadOutput != false else { return }
        guard (try? reading.widgetReading().write(to: directory)) != nil else { return }
        lastSpeedHadOutput = hasOutput
        let interval = hasOutput && !lastSpeedReloadHadOutput ? 60 : WidgetSpeedSnapshot.refreshInterval
        if reading.sampledAt.timeIntervalSince(lastSpeedReload) >= interval {
            lastSpeedReload = reading.sampledAt
            lastSpeedReloadHadOutput = hasOutput
            WidgetCenter.shared.reloadTimelines(ofKind: WidgetSpeedSnapshot.kind)
        }
    }
}

@MainActor
@Observable
final class UsageAppModel {
    private let paths: AppPaths
    private let engine: UsageEngine
    private let settingsWriter: SettingsWriter
    @ObservationIgnored private let widgetPublisher = WidgetPublisher()
    @ObservationIgnored private let sidebarWindow = SidebarWindowController()
    @ObservationIgnored var showDashboardFromSidebar: (() -> Void)?
    @ObservationIgnored private var widgetRevision = 0
    @ObservationIgnored private weak var dashboardWindow: NSWindow?
    @ObservationIgnored private var dashboardIsOpen = false
    var widgetDestination: WidgetNavigation?

    func openWidgetURL(_ url: URL) -> Bool {
        guard url.scheme == "clis-token-usage", let host = url.host, ["dashboard", "quota", "speed"].contains(host) else { return false }
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let provider = query.first { $0.name == "provider" }?.value.flatMap(SourceCatalog.match)
        let origin = query.first { $0.name == "host" }?.value.flatMap(UsageOrigin.init(storageValue:)) ?? .local
        if case .remote(let destination) = origin, (try? RemoteHost(destination: destination)) == nil { return false }
        let destination: DashboardPage = host == "speed" ? .outputSpeed : .overview
        if destination == .outputSpeed { interface.outputSpeedOrigin = origin }
        let period = query.first { $0.name == "period" }?.value.flatMap(UsageWindow.init(rawValue:))
        widgetDestination = WidgetNavigation(provider: provider, quota: host == "quota", origin: origin, page: destination,
                                            period: period == .custom ? nil : period)
        page = destination
        return true
    }
    @ObservationIgnored private var pollTask: Task<Void, Never>?
    @ObservationIgnored private var automaticScan: Task<Void, Never>?
    @ObservationIgnored private var settingsWrite: Task<Void, Never>?
    @ObservationIgnored private var liveSpeedTask: Task<Void, Never>?
    @ObservationIgnored private var liveSpeedSelection: LiveSpeedSelection?
    @ObservationIgnored private var speedWidgetInstalled = false
    var showRunningConversationsOnly = false
    @ObservationIgnored private var lastAutomaticUpdate = Date.distantPast
    @ObservationIgnored private var settingsRevision = 0
    @ObservationIgnored private var savedSettingsRevision = 0
    @ObservationIgnored private var appliedIconStyle: AppIconStyle?
    var interface: DesktopSelection {
        didSet {
            guard oldValue != interface else { return }
            if oldValue.page != interface.page, pollTask != nil { configureLiveOutputSpeed() }
            settingsWriter.saveSelection(interface, paths: paths) { [weak self] in
                Task { @MainActor in
                    guard let self else { return }
                    self.actionMessage = self.language.text("Could not save desktop selections.", "无法保存桌面选择。")
                }
            }
        }
    }
    var page: DashboardPage {
        get { interface.page ?? .overview }
        set { interface.page = newValue }
    }
    var settingsPage: SettingsPage {
        get { interface.settingsPage ?? .general }
        set { interface.settingsPage = newValue }
    }
    var dashboardLayoutScope: DashboardLayoutScope {
        get { interface.layoutScope ?? .overall }
        set { interface.layoutScope = newValue }
    }
    var snapshot = UsageSnapshot()
    private(set) var menuOutputSpeed: LiveOutputSpeed?
    private(set) var sidebarOutputSpeed: LiveOutputSpeed?
    private(set) var activeSessions: [LiveOutputSpeed.Session] = []
    private(set) var tokenMenuRevision = 0
    var settings: AppSettings {
        didSet {
            if pollTask != nil { configureLiveOutputSpeed() }
            if oldValue.sidebar != settings.sidebar { sidebarWindow.update(model: self) }
            if oldValue.hostCLISwitches != settings.hostCLISwitches { tokenMenuRevision += 1 }
            if widgetRevision > 0, oldValue.menuBar.quotaWindowPreference != settings.menuBar.quotaWindowPreference
                || oldValue.providerLogoStyle != settings.providerLogoStyle || oldValue.hostCLISwitches != settings.hostCLISwitches
                || oldValue.appearance(for: .widgets) != settings.appearance(for: .widgets)
                || oldValue.theme(for: .widgets) != settings.theme(for: .widgets) || oldValue.language != settings.language {
                publishWidgets()
            }
        }
    }

    private struct LiveSpeedSelection: Equatable {
        let menuOrigin: UsageOrigin?
        let sidebarOrigin: UsageOrigin?
        let historyOrigin: UsageOrigin?
        let tracksConversations: Bool
        let publishesWidget: Bool
        let interval: Int
        let switches: [String: HostCLISwitches]?
        let sources: [String: SourcePreference]?
        let remoteHosts: [RemoteHost]
    }
    private var automaticSyncRunning = false
    var isSyncing: Bool { isRefreshing || automaticSyncRunning || isRefreshingPrices }
    var isRefreshing = false
    var checkRefreshMessage: String?
    var isRefreshingPrices = false
    var isCheckingUpdate = false
    var isInstallingUpdate = false
    var showImporter = false
    var showExporter = false
    @ObservationIgnored private var preparingExport = false
    var exportDocument: UsageFile?
    var importProvider: Provider? {
        get { interface.importProvider }
        set { interface.importProvider = newValue }
    }
    var actionMessage: String?
    var terminalMessage: String?
    var updateMessage: String?
    var availableUpdate: AppUpdate?
    var remoteAliases: [String] = []
    var remoteSetupMessage: String?
    var remoteDeployment: RemoteHost?

    init(paths: AppPaths = AppPaths()) {
        self.paths = paths
        let store = AppSettingsStore(paths: paths)
        settings = (try? store.read()) ?? AppSettings()
        engine = UsageEngine(paths: paths)
        settingsWriter = SettingsWriter(store: store)
        interface = DesktopSelection.load(at: paths)
    }

    var language: AppLanguage { settings.language }

    func start() {
        guard pollTask == nil else { return }
        pollTask = Task { [weak self] in
            guard let self else { return }
            if await GitHubUpdates.migrateLegacyDesktop(at: Bundle.main.bundleURL, paths: paths, activate: NSApp.isActive) {
                NSApp.terminate(nil)
                return
            }
            do {
                let revision = settingsRevision
                let stored = try await engine.loadSettings()
                acceptSettings(stored, readingRevision: revision)
                updateAppIcon()
                accept(try await engine.load(), readingRevision: revision)
                installTerminal(automatically: true)
            } catch {
                actionMessage = language.text("Could not read saved usage.", "无法读取已保存的用量。")
            }

            let wakeups = UsagePollWakeups(at: paths.dataDirectory)
            defer { wakeups.stop() }
            while !Task.isCancelled {
                if settings.automaticUpdatesEnabled, !isCheckingUpdate, !isInstallingUpdate,
                   !showImporter, !showExporter, Bundle.main.bundleURL.pathExtension == "app",
                   Date().timeIntervalSince(lastAutomaticUpdate) >= 12 * 60 * 60 {
                    lastAutomaticUpdate = Date()
                    checkForUpdate(automatically: true)
                }
                if !isRefreshing {
                    let scan = Task { await performRefresh() }
                    automaticScan = scan
                    await scan.value
                    automaticScan = nil
                }
                await wakeups.wait(until: engine.nextPoll)
            }
        }
        configureLiveOutputSpeed()
        watchForSpeedWidget()
        sidebarWindow.update(model: self)
    }

    func refresh(_ provider: Provider? = nil, origin: UsageOrigin = .all) {
        runManualCheck(provider: provider, fetch: .all, origin: origin)
    }

    func liveOutputInspection(provider: Provider?, origin: UsageOrigin) async throws -> LiveOutputInspection {
        try await engine.liveOutputInspection(provider: provider, origin: origin, refreshRemote: true)
    }

    func releaseLiveOutputCache() async {
        guard liveSpeedSelection == nil else { return }
        await engine.releaseLiveOutputCache()
    }

    private func watchForSpeedWidget() {
        Task(priority: .utility) { [weak self] in
            while self != nil, !Task.isCancelled {
                if let configurations = try? await WidgetCenter.shared.currentConfigurations(), let self {
                    let installed = configurations.contains { $0.kind == WidgetSpeedSnapshot.kind }
                    if installed != speedWidgetInstalled {
                        speedWidgetInstalled = installed
                        configureLiveOutputSpeed()
                    }
                }
                try? await Task.sleep(for: .seconds(60), tolerance: .seconds(5))
            }
        }
    }

    private func configureLiveOutputSpeed() {
        let menuOrigin: UsageOrigin? = settings.showMenuBar && settings.menuBar.showsLiveSpeed ? settings.menuBar.tokenUsageHost : nil
        let sidebar = settings.sidebar
        let sidebarOrigin: UsageOrigin? = sidebar.isVisible && sidebar.showsSpeed ? sidebar.origin : nil
        let tracksConversations = (page == .conversations && dashboardIsOpen) || (sidebar.isVisible && sidebar.showsConversations)
        let historyOrigin = page == .conversations && dashboardIsOpen ? (settings.dashboardFilters?.origin ?? .all) : nil
        let interactive = menuOrigin != nil || sidebarOrigin != nil || tracksConversations
        let selection = interactive || speedWidgetInstalled
            ? LiveSpeedSelection(menuOrigin: menuOrigin, sidebarOrigin: sidebarOrigin, historyOrigin: historyOrigin,
                                 tracksConversations: tracksConversations,
                                 publishesWidget: speedWidgetInstalled, interval: settings.liveSpeedInterval,
                                 switches: settings.hostCLISwitches, sources: settings.sourceOptions,
                                 remoteHosts: settings.remoteHosts) : nil
        guard selection != liveSpeedSelection else { return }
        liveSpeedSelection = selection
        liveSpeedTask?.cancel()
        liveSpeedTask = nil
        menuOutputSpeed = nil
        sidebarOutputSpeed = nil
        activeSessions = []
        guard let selection else {
            if page != .outputSpeed { Task { await releaseLiveOutputCache() } }
            return
        }
        liveSpeedTask = Task(priority: .utility) { [weak self] in
            let places = Set([selection.menuOrigin, selection.sidebarOrigin, selection.historyOrigin].compactMap { $0 })
            let origin: UsageOrigin = selection.publishesWidget || places.count != 1
                ? .all : places.first ?? .all
            var observer = LiveOutputSpeed.Observer()
            while !Task.isCancelled {
                let remote = selection.publishesWidget || places.contains { $0 != .local }
                let inspection = try? await self?.engine.liveOutputInspection(origin: origin, refreshRemote: remote)
                guard self != nil, !Task.isCancelled else { return }
                var delay = selection.interval
                if let inspection {
                    let sample = observer.sample(inspection.records, at: .now, interval: selection.interval,
                                                 originIntervals: inspection.originIntervals, includesLocal: origin.includes(nil))
                    delay = inspection.checkInterval(local: selection.interval, for: origin)
                    if let menuOrigin = selection.menuOrigin {
                        let filtered = sample.matching(origin: menuOrigin)
                        self?.menuOutputSpeed = filtered.sessions.isEmpty ? nil : filtered
                    }
                    if let sidebarOrigin = selection.sidebarOrigin { self?.sidebarOutputSpeed = sample.matching(origin: sidebarOrigin) }
                    if selection.tracksConversations { self?.activeSessions = inspection.activeSessions(in: sample) }
                    if selection.publishesWidget { await self?.widgetPublisher.updateSpeed(sample) }
                } else {
                    self?.menuOutputSpeed = nil
                    self?.sidebarOutputSpeed = nil
                    if selection.tracksConversations { self?.activeSessions = [] }
                }
                try? await Task.sleep(for: .seconds(delay), tolerance: .seconds(1))
            }
        }
    }

    func refreshQuota(_ provider: Provider) {
        runManualCheck(provider: provider, fetch: .quota)
    }

    func updateSourceHook(_ provider: Provider, action: String) async throws -> String {
        try await engine.sourceHook(provider, action: action)
    }

    func refreshChecks(for provider: Provider? = nil, usage: Bool = true, quota: Bool = true, origin: UsageOrigin = .local) {
        guard usage || quota else { return }
        let fetch: UsageEngine.CheckKind = usage && quota ? .all : usage ? .usage : .quota
        runManualCheck(provider: provider, fetch: fetch, reportInSettings: true, origin: origin)
    }

    func savePolling(on host: UsageOrigin, provider: Provider?, changes: [(PollingKind, Int?)]) {
        guard case .remote(let destination) = host else {
            modifySettings { settings in
                for (kind, seconds) in changes { settings.setPollingInterval(seconds, kind: kind, for: provider) }
            }
            return
        }
        saveRemoteIntervals(on: destination) { engine in
            try await engine.setRemotePolling(destination: destination, provider: provider, changes: changes)
        }
    }

    func saveLiveSpeed(on host: UsageOrigin, seconds: Int?) {
        if case .remote(let destination) = host {
            saveRemoteIntervals(on: destination) { engine in
                try await engine.setRemoteLiveSpeed(destination: destination, seconds: seconds)
            }
        } else {
            modifySettings { $0.liveSpeedSeconds = seconds }
        }
    }

    private func saveRemoteIntervals(
        on destination: String, apply: @escaping @Sendable (UsageEngine) async throws -> UsageSnapshot
    ) {
        guard !isRefreshing else { return }
        isRefreshing = true
        checkRefreshMessage = nil
        Task {
            defer { isRefreshing = false }
            await settingsWrite?.value
            await automaticScan?.value
            let revision = settingsRevision
            do {
                accept(try await apply(engine), readingRevision: revision)
                checkRefreshMessage = language.text("Polling intervals saved on \(destination).", "已保存 \(destination) 的检测频率。")
            } catch {
                checkRefreshMessage = language.text("Could not save polling intervals on \(destination).",
                                                    "无法保存 \(destination) 的检测频率。")
            }
        }
    }

    func refreshHostSettings(origin: UsageOrigin) {
        guard !isRefreshing else { return }
        isRefreshing = true
        checkRefreshMessage = nil
        Task {
            defer { isRefreshing = false }
            await automaticScan?.value
            await settingsWrite?.value
            let revision = settingsRevision
            do {
                let latest = try await engine.refreshHostSettings(origin: origin)
                accept(latest, readingRevision: revision)
            } catch {
                checkRefreshMessage = language.text("Could not refresh host settings.", "无法刷新主机设置。")
            }
        }
    }

    func prepareCodexReset(profileID: String?) async throws -> CodexResetReview {
        await settingsWrite?.value
        return try await engine.prepareCodexReset(profileID: profileID)
    }

    func confirmCodexReset(reviewID: UUID) async throws {
        try await engine.confirmCodexReset(reviewID: reviewID)
    }

    func cancelCodexReset(reviewID: UUID) async {
        await engine.cancelCodexReset(reviewID: reviewID)
    }

    func redeemCodexReset(reviewID: UUID) async throws -> CodexResetOutcome {
        let result = try await engine.redeemCodexReset(reviewID: reviewID)
        let revision = settingsRevision
        if let latest = try? await engine.load() { accept(latest, readingRevision: revision) }
        return result
    }

    func activateCodexQuotaAccount(profileID: String?) throws {
        try AccountProfiles.select(profileID, provider: .codex)
        refreshChecks(for: .codex, usage: false, quota: true)
    }

    private func runManualCheck(
        provider: Provider?, fetch: UsageEngine.CheckKind, reportInSettings: Bool = false, origin: UsageOrigin = .all
    ) {
        guard !isRefreshing else { return }
        isRefreshing = true
        if reportInSettings { checkRefreshMessage = nil }
        Task {
            defer { isRefreshing = false }
            await automaticScan?.value
            await settingsWrite?.value
            do {
                let revision = settingsRevision
                accept(try await engine.tick(
                    force: true, provider: provider, fetch: fetch, checkPricing: !reportInSettings, origin: origin
                ), readingRevision: revision)
                if reportInSettings {
                    let title = provider.map { "\($0.name) · " } ?? ""
                    let result = switch fetch {
                    case .all: language.text("Usage and quota checks completed.", "已完成用量和配额检测。")
                    case .usage: language.text("Token usage check completed.", "已完成 Token 用量检测。")
                    case .quota: language.text("Account quota check completed.", "已完成账户配额检测。")
                    }
                    checkRefreshMessage = title + result
                }
            } catch {
                let message = switch fetch {
                case .all: language.text("Could not refresh usage and quota.", "无法刷新用量和配额。")
                case .usage: language.text("Could not refresh token usage.", "无法刷新 Token 用量。")
                case .quota: language.text("Could not refresh account quota.", "无法刷新账户配额。")
                }
                if reportInSettings { checkRefreshMessage = message }
                else { actionMessage = message }
            }
        }
    }

    func discoverSSHAliases() {
        Task {
            do {
                remoteAliases = try await engine.sshHosts()
            } catch {
                remoteSetupMessage = language.remoteError(error.localizedDescription)
            }
        }
    }

    func deployRemoteAgent(_ host: RemoteHost) {
        guard !isRefreshing, remoteDeployment == nil else { return }
        isRefreshing = true
        remoteDeployment = host
        remoteSetupMessage = nil
        Task {
            defer {
                isRefreshing = false
                remoteDeployment = nil
            }
            await automaticScan?.value
            do {
                try await engine.deployRemoteAgent(host)
                if !settings.remoteHosts.contains(host) {
                    modifySettings { $0.remoteHosts.append(host) }
                    await settingsWrite?.value
                }
            } catch {
                remoteSetupMessage = language.remoteError(error.localizedDescription)
                return
            }
            guard settings.remoteHosts.contains(host) else {
                remoteSetupMessage = language.text("Collector installed. Could not save the host.", "采集器已安装，但无法保存主机。")
                return
            }
            do {
                let revision = settingsRevision
                let latest = try await engine.tick(force: true, fetch: .usage)
                accept(latest, readingRevision: revision)
                if latest.remoteStatus[host.destination] == "Connected" {
                    remoteSetupMessage = language.text("Collector ready and usage refreshed.", "采集器已就绪，用量已刷新。")
                } else {
                    remoteSetupMessage = language.text("Collector installed. Check the host's usage status below.", "采集器已安装。请查看下方主机用量状态。")
                }
            } catch {
                remoteSetupMessage = language.text("Collector installed. Could not refresh usage.", "采集器已安装，但无法刷新用量。")
            }
        }
    }

    func requestCursorQuotaAccess() {
        guard !isRefreshing else { return }
        isRefreshing = true
        Task {
            defer { isRefreshing = false }
            await automaticScan?.value
            do {
                let revision = settingsRevision
                accept(try await engine.tick(
                    force: true, provider: .cursor, fetch: .quota, allowCursorKeychainPrompt: true
                ), readingRevision: revision)
            } catch {
                actionMessage = language.text("Could not refresh Grok Build quota.", "无法刷新 Grok Build 配额。")
            }
        }
    }

    private func performRefresh() async {
        defer { automaticSyncRunning = false }
        let revision = settingsRevision
        if let latest = try? await engine.pollForChanges(onStart: { @MainActor [weak self] in
            self?.automaticSyncRunning = true
        }) {
            accept(latest, readingRevision: revision)
        }
    }

    func modifySettings(_ change: (inout AppSettings) -> Void) {
        var draft = settings
        change(&draft)
        let previous = settings
        guard draft != previous else { return }
        settings = draft
        updateDock()
        updateAppIcon()
        write(SettingsDelta(previous: previous, next: draft))
    }

    private func write(_ delta: SettingsDelta) {
        let previousWrite = settingsWrite
        let result = settingsWriter.enqueue(delta)
        settingsRevision += 1
        let revision = settingsRevision
        settingsWrite = Task {
            await previousWrite?.value
            defer {
                savedSettingsRevision = revision
                if revision == settingsRevision { settingsWrite = nil }
            }
            do {
                var pending = result.makeAsyncIterator()
                if let committed = try await pending.next(), revision == settingsRevision {
                    settings = committed
                    updateDock()
                    updateAppIcon()
                }
            } catch {
                if revision == settingsRevision {
                    let saved = (try? await engine.loadSettings()) ?? delta.previous
                    if revision == settingsRevision {
                        settings = saved
                        updateDock()
                        updateAppIcon()
                    }
                }
                actionMessage = language.text("Could not save settings.", "无法保存设置。")
            }
        }
    }

    func flushSettingsWrites() {
        settingsWriter.flush()
    }

    private func acceptSettings(_ incoming: AppSettings, readingRevision: Int) {
        if readingRevision == settingsRevision, settingsRevision == savedSettingsRevision, settings != incoming {
            settings = incoming
            updateDock()
            updateAppIcon()
        }
    }

    private func accept(_ latest: UsageSnapshot, readingRevision: Int) {
        let changed = latest.presentationRevision == nil || latest.presentationRevision != snapshot.presentationRevision
        if latest.usageRevision == nil || latest.usageRevision != snapshot.usageRevision
            || UsageSourceExclusions(snapshot: latest, settings: latest.settings) != UsageSourceExclusions(snapshot: snapshot, settings: snapshot.settings) {
            tokenMenuRevision += 1
        }
        snapshot = latest
        let previousWidgetRevision = widgetRevision
        acceptSettings(latest.settings, readingRevision: readingRevision)
        if changed, previousWidgetRevision == widgetRevision { publishWidgets() }
    }

    private func publishWidgets() {
        var latest = snapshot
        latest.settings = settings
        widgetRevision += 1
        let revision = widgetRevision
        Task { [latest] in await widgetPublisher.update(latest, revision: revision) }
    }

    func setDashboardWindow(_ window: NSWindow) {
        dashboardWindow = window
        dashboardIsOpen = true
        if pollTask != nil { configureLiveOutputSpeed() }
        updateDock()
    }

    func dashboardWillClose() {
        dashboardIsOpen = false
        if pollTask != nil { configureLiveOutputSpeed() }
        // The window is still visible when AppKit sends willClose.
        Task { @MainActor [weak self] in self?.updateDock() }
    }

    func showDashboard(using open: OpenWindowAction) {
        if let dashboardWindow { DashboardWindowObserver.useActiveSpace(dashboardWindow) }
        guard let dashboardWindow, dashboardIsOpen || dashboardWindow.isMiniaturized else {
            // Let SwiftUI present the scene before activating an application with no visible dashboard.
            open(id: "dashboard")
            return
        }
        if NSApp.isHidden { NSApp.unhide(nil) }
        if dashboardWindow.isMiniaturized { dashboardWindow.deminiaturize(nil) }
        dashboardWindow.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    func updateDock() {
        let keepIcon = settings.showDock || (dashboardIsOpen && dashboardWindow != nil)
        let desired: NSApplication.ActivationPolicy = keepIcon ? .regular : .accessory
        if NSApp.activationPolicy() != desired { NSApp.setActivationPolicy(desired) }
    }

    func updateAppIcon() {
        let style = settings.appIconStyle
        guard appliedIconStyle != style, let image = AppIconAsset.image(for: style) else { return }
        NSApp.applicationIconImage = image
        appliedIconStyle = style
    }

    @ObservationIgnored private var terminalInstall: Task<Void, Never>?

    func installTerminal(automatically: Bool = false) {
        guard terminalInstall == nil else { return }
        guard let bundled = Bundle.main.url(forResource: "token-usage", withExtension: nil) else {
            if !automatically {
                terminalMessage = language.text("The packaged command-line tool is missing.", "应用程序包缺少命令行工具。")
            }
            return
        }
        let paths = self.paths
        terminalInstall = Task {
            defer { terminalInstall = nil }
            do {
                let destination = try await Task.detached(priority: .utility) {
                    try TerminalInstaller.install(bundled: bundled, paths: paths)
                }.value
                terminalMessage = language.text("Installed at", "已安装到") + " " + destination.path
            } catch {
                terminalMessage = language.text("Could not install the command-line tool.", "无法安装终端命令。")
            }
        }
    }

    func importFile(_ url: URL) {
        let provider = importProvider
        Task {
            let access = url.startAccessingSecurityScopedResource()
            defer { if access { url.stopAccessingSecurityScopedResource() } }
            do {
                let count = try await engine.importFile(url, provider: provider)
                let revision = settingsRevision
                accept(try await engine.load(), readingRevision: revision)
                let label = url.pathExtension.lowercased() == "csv"
                    ? language.text("Grok Build account events imported", "已导入 Grok Build 账户事件")
                    : language.text("Events imported", "已导入的事件数")
                actionMessage = label + " · " + count.formatted(.number.locale(language.locale))
            } catch {
                actionMessage = language.text("Could not import this usage file.", "无法导入该用量文件。")
            }
        }
    }

    func startExport() {
        guard !preparingExport, !showExporter else { return }
        preparingExport = true
        let rows = snapshot.records
        Task {
            defer { preparingExport = false }
            do {
                let data = try await Task.detached(priority: .userInitiated) { try Interchange.encode(rows) }.value
                exportDocument = UsageFile(data: data)
                showExporter = true
            } catch {
                actionMessage = language.text("Could not prepare the usage export.", "无法生成用量导出文件。")
            }
        }
    }

    func finishedExport(_ result: Result<URL, Error>) {
        switch result {
        case .success:
            actionMessage = language.text("Usage exported.", "已导出用量。")
        case .failure:
            actionMessage = language.text("Could not export usage.", "无法导出用量。")
        }
        exportDocument = nil
    }

    func refreshPricing() {
        guard !isRefreshingPrices else { return }
        isRefreshingPrices = true
        Task {
            defer { isRefreshingPrices = false }
            let revision = settingsRevision
            do { accept(try await engine.refreshPricing(), readingRevision: revision) }
            catch {
                actionMessage = language.text("Could not refresh official pricing.", "无法刷新官方价格。")
            }
        }
    }

    func checkForUpdate(automatically: Bool = false) {
        guard !isCheckingUpdate, !isInstallingUpdate else { return }
        isCheckingUpdate = true
        updateMessage = nil
        availableUpdate = nil
        Task {
            defer { isCheckingUpdate = false }
            do {
                await settingsWrite?.value
                availableUpdate = try await (automatically ? GitHubUpdates.check() : engine.checkForUpdate())
                if automatically, let release = availableUpdate,
                   settings.automaticUpdatesEnabled, release.canInstallDesktop {
                    installUpdate(release, activate: false)
                } else if availableUpdate == nil && !automatically {
                    updateMessage = language.text("You're using the latest version.", "当前已是最新版本。")
                }
            } catch {
                if !automatically {
                    updateMessage = language.text("Could not check for updates.", "无法检查更新。")
                }
            }
        }
    }

    func installUpdate(_ release: AppUpdate, activate: Bool = true) {
        guard !isInstallingUpdate else { return }
        isInstallingUpdate = true
        updateMessage = language.text("Downloading and verifying the update…", "正在下载和验证更新…")
        Task {
            defer { isInstallingUpdate = false }
            do {
                await settingsWrite?.value
                try await GitHubUpdates.installDesktop(release, at: Bundle.main.bundleURL, activate: activate)
                NSApp.terminate(nil)
            } catch {
                updateMessage = language.text("Could not install the update.", "无法安装更新。")
                if !language.isChinese { updateMessage = error.localizedDescription }
            }
        }
    }

    var settingsHost: UsageOrigin {
        get { settings.hostViewOrigin(for: "settings") }
        set {
            checkRefreshMessage = nil
            modifySettings {
                var selections = $0.hostViewOrigins ?? [:]
                selections["settings"] = newValue
                $0.hostViewOrigins = selections
            }
        }
    }

    var menuPlanHost: UsageOrigin {
        get { settings.hostViewOrigin(for: "menuPlans") }
        set {
            modifySettings {
                var selections = $0.hostViewOrigins ?? [:]
                selections["menuPlans"] = newValue
                $0.hostViewOrigins = selections
            }
        }
    }

    func chooseQuotaAccountHost(key: String, origin: UsageOrigin) {
        modifySettings { $0.setPreferredHost(origin, for: key) }
    }

    var settingsHosts: [UsageOrigin] {
        hostOptions(including: settingsHost)
    }

    var menuPlanHosts: [UsageOrigin] {
        hostOptions(including: menuPlanHost)
    }

    var menuTokenHosts: [UsageOrigin] {
        hostOptions(including: settings.menuBar.tokenUsageHost, historical: true)
    }

    func hostOptions(including selection: UsageOrigin, historical: Bool = false) -> [UsageOrigin] {
        var hosts = Set(settings.remoteHosts.map(\.destination))
        if historical { hosts.formUnion(snapshot.remoteOrigins) }
        if case .remote(let host) = selection { hosts.insert(host) }
        return [.all, .local] + hosts.sorted().map(UsageOrigin.remote)
    }

    func isSourceRemoved(_ provider: Provider, origin: String?) -> Bool {
        if origin == nil { return settings.sourcePreference(for: provider).mode == .removed }
        return snapshot.isSourceRemoved(provider, origin: origin)
    }

    func costText(_ cost: CostSummary) -> String {
        cost.formatted(locale: language.locale)
    }
}

struct UsageFile: FileDocument {
    static let readableContentTypes: [UTType] = [.json]
    let data: Data

    init(data: Data) { self.data = data }

    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else { throw CocoaError(.fileReadUnknown) }
        self.data = data
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}

private struct SettingsWriter: Sendable {
    let store: AppSettingsStore
    private let queue = DispatchQueue(label: "io.github.clis-token-usage.settings", qos: .userInitiated)

    init(store: AppSettingsStore) {
        self.store = store
    }

    func saveSelection(_ value: DesktopSelection, paths: AppPaths, onError: @escaping @Sendable () -> Void) {
        queue.async {
            do { try value.save(at: paths) }
            catch { onError() }
        }
    }

    func enqueue(_ delta: SettingsDelta) -> AsyncThrowingStream<AppSettings, any Error> {
        AsyncThrowingStream(bufferingPolicy: .bufferingNewest(1)) { result in
            queue.async {
                do {
                    result.yield(try store.update(delta.apply))
                    result.finish()
                } catch {
                    result.finish(throwing: error)
                }
            }
        }
    }

    // AppKit may enter a modal event loop during termination. Only wait on disk I/O.
    func flush() {
        queue.sync {}
    }
}

private struct SettingsDelta: Sendable {
    let previous: AppSettings
    let next: AppSettings

    func apply(to current: inout AppSettings) {
        for surface in UsageSurface.allCases
        where previous.appearanceOverride(for: surface) != next.appearanceOverride(for: surface) {
            current.setAppearance(next.appearanceOverride(for: surface), for: surface)
        }
        if previous.menuBar.showsMultipleAccountLabels != next.menuBar.showsMultipleAccountLabels { current.menuBar.showsMultipleAccountLabels = next.menuBar.showsMultipleAccountLabels }
        if previous.menuBar.showsLiveSpeed != next.menuBar.showsLiveSpeed { current.menuBar.showsLiveSpeed = next.menuBar.showsLiveSpeed }
        if previous.menuBar.preferredTab != next.menuBar.preferredTab { current.menuBar.preferredTab = next.menuBar.preferredTab }
        if previous.menuBar.tokenTrendRange != next.menuBar.tokenTrendRange { current.menuBar.tokenTrendRange = next.menuBar.tokenTrendRange }
        if previous.menuBar.tokenSections != next.menuBar.tokenSections { current.menuBar.tokenSections = next.menuBar.tokenSections }
        if previous.menuBar.tokenUsageHost != next.menuBar.tokenUsageHost { current.menuBar.tokenUsageHost = next.menuBar.tokenUsageHost }
        if previous.modelUsageColumns != next.modelUsageColumns { current.modelUsageColumns = next.modelUsageColumns }
        if previous.dashboardFilters != next.dashboardFilters { current.dashboardFilters = next.dashboardFilters }
        if previous.liveSpeedSeconds != next.liveSpeedSeconds { current.liveSpeedSeconds = next.liveSpeedSeconds }
        mergeHostChanges(previous.hostViewOrigins, next.hostViewOrigins, into: &current.hostViewOrigins)
        mergeHostChanges(previous.quotaAccountHostPreferences, next.quotaAccountHostPreferences, into: &current.quotaAccountHostPreferences)
        current.mergeSourceChanges(from: previous, to: next)
        current.mergeCLISwitches(from: previous, to: next)
        current.mergeCodexAliasChanges(from: previous, to: next)
        current.mergeQuotaAliasChanges(from: previous, to: next)
        if previous.menuBar.customOrder != next.menuBar.customOrder { current.menuBar.customOrder = next.menuBar.customOrder }
        if previous.language != next.language { current.language = next.language }
        if previous.theme != next.theme { current.theme = next.theme }
        if previous.menuTheme != next.menuTheme { current.menuTheme = next.menuTheme }
        if previous.sidebarTheme != next.sidebarTheme { current.sidebarTheme = next.sidebarTheme }
        if previous.widgetTheme != next.widgetTheme { current.widgetTheme = next.widgetTheme }
        if previous.activityCalendarMonths != next.activityCalendarMonths {
            current.activityCalendarMonths = next.activityCalendarMonths
        }
        if previous.menuActivityCalendarMonths != next.menuActivityCalendarMonths {
            current.menuActivityCalendarMonths = next.menuActivityCalendarMonths
        }
        if previous.providerLogoStyle != next.providerLogoStyle { current.providerLogoStyle = next.providerLogoStyle }
        if previous.appIconStyle != next.appIconStyle { current.appIconStyle = next.appIconStyle }
        if previous.showMenuBar != next.showMenuBar { current.showMenuBar = next.showMenuBar }
        if previous.showDock != next.showDock { current.showDock = next.showDock }
        if previous.claudeSwitchPreference != next.claudeSwitchPreference {
            current.claudeSwitchPreference = next.claudeSwitchPreference
        }
        if previous.providerOrder != next.providerOrder { current.providerOrder = next.providerOrder }
        if previous.menuBar.showsPlanQuota != next.menuBar.showsPlanQuota { current.menuBar.showsPlanQuota = next.menuBar.showsPlanQuota }
        if previous.menuBar.showsStatusQuota != next.menuBar.showsStatusQuota {
            current.menuBar.showsStatusQuota = next.menuBar.showsStatusQuota
        }
        if previous.menuBar.label != next.menuBar.label { current.menuBar.label = next.menuBar.label }
        if previous.menuBar.statusTextLayout != next.menuBar.statusTextLayout { current.menuBar.statusTextLayout = next.menuBar.statusTextLayout }
        if previous.sidebar != next.sidebar { current.sidebar = next.sidebar }
        if previous.menuBar.density != next.menuBar.density { current.menuBar.density = next.menuBar.density }
        if previous.menuBar.measure != next.menuBar.measure { current.menuBar.measure = next.menuBar.measure }
        if previous.menuBar.quotaWindowPreference != next.menuBar.quotaWindowPreference {
            current.menuBar.quotaWindowPreference = next.menuBar.quotaWindowPreference
        }
        if previous.menuBar.order != next.menuBar.order { current.menuBar.order = next.menuBar.order }
        if previous.menuBar.visibleProviders != next.menuBar.visibleProviders {
            current.menuBar.visibleProviders = next.menuBar.visibleProviders
        }
        if previous.menuBar.statusQuotaProviders != next.menuBar.statusQuotaProviders {
            current.menuBar.statusQuotaProviders = next.menuBar.statusQuotaProviders
        }
        if previous.dashboardDisplay != next.dashboardDisplay {
            var display = current.dashboardDisplay
            if previous.dashboardDisplay.enabled != next.dashboardDisplay.enabled {
                display.enabled = next.dashboardDisplay.enabled
            }
            for scope in DashboardLayoutScope.allCases {
                let before = previous.dashboardDisplay.layout(for: scope)
                let after = next.dashboardDisplay.layout(for: scope)
                guard before != after else { continue }
                var layout = display.layout(for: scope)
                if before.sectionOrder != after.sectionOrder { layout.sectionOrder = after.sectionOrder }
                if before.hiddenSections != after.hiddenSections { layout.hiddenSections = after.hiddenSections }
                if before.density != after.density { layout.density = after.density }
                if before.columns != after.columns { layout.columns = after.columns }
                for section in after.orderedSections(in: scope) where before.width(for: section) != after.width(for: section) {
                    layout.setWidth(after.width(for: section), for: section)
                }
                display.setLayout(layout, for: scope)
            }
            current.dashboardDisplay = display
        }
        if previous.refreshPricesAutomatically != next.refreshPricesAutomatically {
            current.refreshPricesAutomatically = next.refreshPricesAutomatically
        }
        if previous.updateManifestURL != next.updateManifestURL { current.updateManifestURL = next.updateManifestURL }
        if previous.installUpdatesAutomatically != next.installUpdatesAutomatically {
            current.installUpdatesAutomatically = next.installUpdatesAutomatically
        }

        for key in Set(previous.polling.keys).union(next.polling.keys) where previous.polling[key] != next.polling[key] {
            let before = previous.polling[key] ?? PollingSettings()
            let after = next.polling[key] ?? PollingSettings()
            var latest = current.polling[key] ?? PollingSettings()
            if before.usageSeconds != after.usageSeconds { latest.usageSeconds = after.usageSeconds }
            if before.quotaSeconds != after.quotaSeconds { latest.quotaSeconds = after.quotaSeconds }
            current.polling[key] = latest
        }

        if previous.remoteHosts != next.remoteHosts {
            let removed = Set(previous.remoteHosts).subtracting(next.remoteHosts)
            current.remoteHosts.removeAll { removed.contains($0) }
            for host in next.remoteHosts where !previous.remoteHosts.contains(host) && !current.remoteHosts.contains(host) {
                current.remoteHosts.append(host)
            }
        }
    }

    private func mergeHostChanges(_ previous: [String: UsageOrigin]?, _ next: [String: UsageOrigin]?,
                                  into current: inout [String: UsageOrigin]?) {
        let before = previous ?? [:]
        let after = next ?? [:]
        guard before != after else { return }
        var values = current ?? [:]
        for key in Set(before.keys).union(after.keys) where before[key] != after[key] {
            values[key] = after[key]
        }
        current = values.isEmpty ? nil : values
    }
}

@MainActor
enum AppIconAsset {
    private static var cached: (style: AppIconStyle, image: NSImage)?

    static let menuBarImage: NSImage = {
        let image = NSImage(size: AppIconArtwork.menuBarSize, flipped: false) { rect in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            AppIconArtwork.drawMenuBarMark(in: context, rect: rect)
            return true
        }
        image.isTemplate = true
        return image
    }()

    static func image(for style: AppIconStyle) -> NSImage? {
        if let cached, cached.style == style { return cached.image }
        let name = style == .light ? "icon-light" : "icon-dark"
        guard let url = Bundle.module.url(forResource: name, withExtension: "png", subdirectory: "AppIcons"),
              let source = NSImage(contentsOf: url)?.cgImage(forProposedRect: nil, context: nil, hints: nil),
              let tile = AppIconArtwork.render(source) else { return nil }
        let image = NSImage(cgImage: tile, size: NSSize(width: 512, height: 512))
        cached = (style, image)
        return image
    }
}

extension MeasuredCount {
    func displayText(_ locale: Locale) -> String {
        guard knownEvents > 0, !overflowed else { return "—" }
        return sum.formatted(.number.locale(locale)) + (missingEvents > 0 ? " +" : "")
    }
}
