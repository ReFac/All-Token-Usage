import Foundation

public enum AppLanguage: String, CaseIterable, Codable, Sendable, Identifiable {
    case system, english, simplifiedChinese

    public var id: String { rawValue }

    public var isChinese: Bool {
        switch self {
        case .system:
            guard let language = Locale.preferredLanguages.first?.lowercased() else { return false }
            if language.contains("hant") || ["zh-tw", "zh-hk", "zh-mo"].contains(language) { return false }
            return language == "zh" || language.hasPrefix("zh-")
        case .english: return false
        case .simplifiedChinese: return true
        }
    }

    public func text(_ english: String, _ chinese: String) -> String { isChinese ? chinese : english }
}

public enum DisplayTheme: String, CaseIterable, Codable, Sendable, Identifiable {
    case system, light, dark

    public var id: String { rawValue }
}

public struct PollingSettings: Codable, Equatable, Sendable {
    public static let allowedSeconds = 15...86_400
    public var usageSeconds: Int?
    public var quotaSeconds: Int?

    public init(usageSeconds: Int? = 60, quotaSeconds: Int? = 300) {
        self.usageSeconds = usageSeconds
        self.quotaSeconds = quotaSeconds
    }
}

public struct RemoteHost: Codable, Hashable, Identifiable, Sendable {
    public var id: String { destination }
    public let destination: String

    public init(destination: String) throws {
        let trimmed = destination.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.range(of: #"^(?:[A-Za-z0-9_.-]+@)?(?:[A-Za-z0-9][A-Za-z0-9_.-]*|\[[0-9a-fA-F:]+\])$"#, options: .regularExpression) != nil else {
            throw UsageError.invalidData("Enter an SSH alias or user@host.")
        }
        self.destination = trimmed
    }
}

public struct AppSettings: Codable, Equatable, Sendable {
    public var language: AppLanguage = .english
    public var theme: DisplayTheme?
    public var showMenuBar = true
    public var showDock = true
    public var refreshPricesAutomatically = true
    public var updateManifestURL: URL?
    public var installUpdatesAutomatically: Bool?
    public var polling: [String: PollingSettings] = [:]
    public var remoteHosts: [RemoteHost] = []

    public init() {}

    public var automaticUpdatesEnabled: Bool { installUpdatesAutomatically ?? true }

    public func polling(for provider: Provider) -> PollingSettings {
        polling[provider.rawValue] ?? PollingSettings()
    }

    public mutating func setPolling(_ settings: PollingSettings, for provider: Provider) {
        polling[provider.rawValue] = settings
    }

    func validate() throws {
        for settings in polling.values {
            for interval in [settings.usageSeconds, settings.quotaSeconds].compactMap({ $0 }) {
                guard PollingSettings.allowedSeconds.contains(interval) else {
                    throw UsageError.invalidData(PollingInterval.inputHint(.english))
                }
            }
        }
        if let updateManifestURL, !updateManifestURL.isHTTPS {
            throw UsageError.invalidData("The update feed must be an HTTPS URL.")
        }
        for host in remoteHosts { _ = try RemoteHost(destination: host.destination) }
    }
}

extension URL {
    var isHTTPS: Bool { scheme?.lowercased() == "https" && host != nil && user == nil && password == nil }
}

public struct AppPaths: Sendable {
    public let home: URL
    public let dataDirectory: URL
    public let terminalExecutable: URL

    public init(
        home: URL = FileManager.default.homeDirectoryForCurrentUser,
        dataDirectory: URL? = nil
    ) {
        self.home = home
        self.dataDirectory = dataDirectory ?? home.appending(path: "Library/Application Support/CLI Token Usage")
        terminalExecutable = home.appending(path: ".local/bin/token-usage")
    }
}
