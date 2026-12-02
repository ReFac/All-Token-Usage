import Darwin
import Foundation

public struct UsageWidgetDay: Codable, Equatable, Sendable {
    public let day: Date
    public let provider: String
    public let total: Int64?
    public let input: Int64?
    public let output: Int64?
    public let events: Int
    public let conversationCount: Int
    public let totalEvents: Int
    public let cost: Double?
    public let pricedEvents: Int
    public let origin: String?

    public init(day: Date, provider: String, total: Int64?, input: Int64?, output: Int64?, events: Int,
                conversationCount: Int, totalEvents: Int, cost: Double?, pricedEvents: Int, origin: String? = nil) {
        self.day = day
        self.provider = provider
        self.total = total
        self.input = input
        self.output = output
        self.events = events
        self.conversationCount = conversationCount
        self.totalEvents = totalEvents
        self.cost = cost
        self.pricedEvents = pricedEvents
        self.origin = origin
    }
}

public struct UsageWidgetModelDay: Codable, Equatable, Sendable {
    public let day: Date
    public let provider: String
    public let model: String?
    public let total: Int64?
    public let events: Int
    public let totalEvents: Int
    public let cost: Double?
    public let pricedEvents: Int
    public let origin: String?

    public init(day: Date, provider: String, model: String?, total: Int64?, events: Int, totalEvents: Int,
                cost: Double?, pricedEvents: Int, origin: String? = nil) {
        self.day = day
        self.provider = provider
        self.model = model
        self.total = total
        self.events = events
        self.totalEvents = totalEvents
        self.cost = cost
        self.pricedEvents = pricedEvents
        self.origin = origin
    }
}

public struct UsageWidgetWindow: Codable, Equatable, Sendable {
    public let name: String
    public let usedPercent: Double
    public let resetsAt: Date?
    public let remainingAmount: Double?
    public let limitAmount: Double?
    public let unit: String?

    public var remainingPercent: Double { 100 - min(100, max(0, usedPercent)) }

    public init(name: String, usedPercent: Double, resetsAt: Date?, remainingAmount: Double?, limitAmount: Double?, unit: String?) {
        self.name = name
        self.usedPercent = usedPercent
        self.resetsAt = resetsAt
        self.remainingAmount = remainingAmount
        self.limitAmount = limitAmount
        self.unit = unit
    }
}

public struct UsageWidgetAccount: Codable, Equatable, Sendable {
    public let provider: String
    public let planName: String?
    public let accountName: String?
    public let windows: [UsageWidgetWindow]
    public let checkedAt: Date?
    public let origin: String?

    public init(provider: String, planName: String?, windows: [UsageWidgetWindow], checkedAt: Date?, accountName: String? = nil,
                origin: String? = nil) {
        self.provider = provider
        self.planName = planName
        self.accountName = accountName
        self.windows = windows
        self.checkedAt = checkedAt
        self.origin = origin
    }
}

public struct UsageWidgetSnapshot: Codable, Equatable, Sendable {
    public static let quotaKind = "io.github.clis-token-usage.widgets.quota"
    public static let filename = "widget-snapshot.json"
    public let glass: Bool?
    public let clearGlass: Bool?
    public let darkAppearance: Bool?
    public let monochromeLogos: Bool?
    public let language: String?
    public let generatedAt: Date
    public let days: [UsageWidgetDay]
    public let recentUsage: [WidgetSampleSeries]?
    public let models: [UsageWidgetModelDay]
    public let accounts: [UsageWidgetAccount]
    public let remoteHosts: [String]?
    public let quotaScopes: [String: [UsageWidgetAccount]]?

    public init(generatedAt: Date, days: [UsageWidgetDay], models: [UsageWidgetModelDay], accounts: [UsageWidgetAccount],
                glass: Bool? = nil, darkAppearance: Bool? = nil, language: String? = nil,
                remoteHosts: [String]? = nil, quotaScopes: [String: [UsageWidgetAccount]]? = nil, monochromeLogos: Bool? = nil,
                clearGlass: Bool? = nil, recentUsage: [WidgetSampleSeries]? = nil) {
        self.glass = glass
        self.clearGlass = clearGlass
        self.darkAppearance = darkAppearance
        self.monochromeLogos = monochromeLogos
        self.language = language
        self.generatedAt = generatedAt
        self.days = days
        self.recentUsage = recentUsage
        self.models = models
        self.accounts = accounts
        self.remoteHosts = remoteHosts
        self.quotaScopes = quotaScopes
    }

    public func quotaAccounts(for scope: String) -> [UsageWidgetAccount] {
        if scope == "local" { return accounts }
        return quotaScopes?[scope] ?? (scope == "all" ? accounts : [])
    }

    public static func includes(_ origin: String?, in scope: String) -> Bool {
        scope == "all" || (origin.map { "remote:" + $0 } ?? "local") == scope
    }

    public static func storageDirectory(home: URL? = nil, bundle: Bundle = .main) -> URL {
        if home == nil, let group = bundle.object(forInfoDictionaryKey: "UsageWidgetAppGroup") as? String,
           !group.isEmpty, let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group) {
            return container.appending(path: "Widgets", directoryHint: .isDirectory)
        }
        let base = home ?? userHome() ?? FileManager.default.homeDirectoryForCurrentUser
        return base.appending(path: "Library/Application Support/CLI Token Usage/Widgets", directoryHint: .isDirectory)
    }

    public static func load(from directory: URL) throws -> Self {
        try JSONDecoder().decode(Self.self, from: Data(contentsOf: directory.appending(path: filename)))
    }

    public func write(to directory: URL) throws {
        try Self.write(self, named: Self.filename, to: directory)
    }

    static func write(_ snapshot: some Encodable, named filename: String, to directory: URL) throws {
        let manager = FileManager.default
        try manager.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let attributes = try manager.attributesOfItem(atPath: directory.path)
        guard attributes[.type] as? FileAttributeType == .typeDirectory,
              (attributes[.posixPermissions] as? NSNumber)?.intValue == 0o700 else {
            throw CocoaError(.fileWriteNoPermission)
        }
        let file = directory.appending(path: filename)
        try JSONEncoder().encode(snapshot).write(to: file, options: .atomic)
        try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }

    private static func userHome() -> URL? {
        var account = passwd()
        var result: UnsafeMutablePointer<passwd>?
        var buffer = [CChar](repeating: 0, count: 4096)
        return buffer.withUnsafeMutableBufferPointer { storage in
            guard getpwuid_r(getuid(), &account, storage.baseAddress, storage.count, &result) == 0,
                  result != nil, let path = account.pw_dir else { return nil }
            return URL(filePath: String(cString: path), directoryHint: .isDirectory)
        }
    }
}
