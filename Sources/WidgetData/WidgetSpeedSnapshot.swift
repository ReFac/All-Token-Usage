import Foundation

public struct WidgetSpeedSnapshot: Codable, Equatable, Sendable {
    public static let kind = "io.github.clis-token-usage.widgets.speed"
    public static let filename = "widget-speed.json"
    public static let refreshInterval: TimeInterval = 5 * 60

    public struct Output: Codable, Equatable, Sendable {
        public let provider: String
        public let origin: String?
        public let tokens: Double

        public init(provider: String, origin: String?, tokens: Double) {
            self.provider = provider
            self.origin = origin
            self.tokens = tokens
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

    public var expiresAt: Date { sampledAt.addingTimeInterval(Self.refreshInterval) }

    public func rate(provider: String?, host: String, at date: Date) -> Double? {
        guard windowSeconds > 0, (sampledAt..<expiresAt).contains(date) else { return nil }
        let tokens = output.reduce(0.0) { total, entry in
            guard provider == nil || provider == entry.provider,
                  UsageWidgetSnapshot.includes(entry.origin, in: host) else { return total }
            return total + entry.tokens
        }
        return tokens > 0 ? tokens / Double(windowSeconds) : nil
    }

    public static func load(from directory: URL) throws -> Self {
        try JSONDecoder().decode(Self.self, from: Data(contentsOf: directory.appending(path: filename)))
    }

    public func write(to directory: URL) throws {
        try UsageWidgetSnapshot.write(self, named: Self.filename, to: directory)
    }
}
