import Foundation

public struct WidgetSpeedSnapshot: Codable, Equatable, Sendable {
    public static let kind = "io.github.clis-token-usage.widgets.speed"
    public static let filename = "widget-speed.json"
    public static let refreshInterval: TimeInterval = 5 * 60

    public struct Output: Codable, Equatable, Sendable {
        public let provider: String
        public let origin: String?
        public let tokens: Double
        public let windowSeconds: Int?

        public init(provider: String, origin: String?, tokens: Double, windowSeconds: Int? = nil) {
            self.provider = provider
            self.origin = origin
            self.tokens = tokens
            self.windowSeconds = windowSeconds
        }
    }

    public let sampledAt: Date
    public let windowSeconds: Int
    public let output: [Output]

    public init(sampledAt: Date, windowSeconds: Int, output: [Output]) {
        self.sampledAt = sampledAt
        self.windowSeconds = windowSeconds
        self.output = output
    }

    public var expiresAt: Date {
        let window = output.compactMap(\.windowSeconds).max() ?? windowSeconds
        return sampledAt.addingTimeInterval(max(Self.refreshInterval, Double(window)))
    }

    public func rate(provider: String?, host: String, at date: Date) -> Double? {
        guard windowSeconds > 0, (sampledAt..<expiresAt).contains(date) else { return nil }
        let rate = output.reduce(0.0) { total, entry in
            guard provider == nil || provider == entry.provider,
                  UsageWidgetSnapshot.includes(entry.origin, in: host) else { return total }
            return total + entry.tokens / Double(max(1, entry.windowSeconds ?? windowSeconds))
        }
        return rate > 0 ? rate : nil
    }

    public static func load(from directory: URL) throws -> Self {
        try JSONDecoder().decode(Self.self, from: Data(contentsOf: directory.appending(path: filename)))
    }

    public func write(to directory: URL) throws {
        try UsageWidgetSnapshot.write(self, named: Self.filename, to: directory)
    }
}
