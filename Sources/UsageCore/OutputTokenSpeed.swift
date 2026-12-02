import Foundation
import WidgetData

/// Throughput observed in completed usage records, grouped by the minute each record was logged.
public struct OutputTokenSpeed: Codable, Equatable, Sendable {
    public struct Minute: Codable, Equatable, Sendable {
        public let start: Date
        public let tokens: Double
    }

    public let activeMinutes: Int
    public let average: Double?
    public let peak: Minute?
    public let latestHour: [Minute]
    public let missingEvents: Int

    public init(_ records: [UsageRecord]) {
        if !records.isEmpty, let reading = NativeUsageAnalysis.result("recorded-speed", records, as: Self.self) {
            self = reading
        } else {
            activeMinutes = 0
            average = nil
            peak = nil
            latestHour = []
            missingEvents = records.count
        }
    }
}

/// Observes the counters reported by real CLI sessions in a sliding time window.
public struct LiveOutputInspection: Decodable, Sendable {
    public let records: [UsageRecord]
    let turns: [CodexTurn]

    public func activeSessions(in reading: LiveOutputSpeed) -> [LiveOutputSpeed.Session] {
        let latest = Dictionary(turns.map { ($0.key, $0) }, uniquingKeysWith: { $0.timestamp > $1.timestamp ? $0 : $1 })
        var sessions = reading.sessions.filter { latest[$0.conversationKey]?.running != false }
        let observed = Set(sessions.map(\.conversationKey))
        for turn in latest.values where turn.running && (0..<180).contains(reading.sampledAt.timeIntervalSince(turn.timestamp)) {
            if observed.contains(turn.key) {
                for index in sessions.indices where sessions[index].conversationKey == turn.key {
                    sessions[index].isRunning = true
                }
            } else {
                sessions.append(.init(provider: .codex, conversationID: turn.conversationID, origin: nil,
                                      model: turn.model, title: nil, project: turn.project,
                                      parentConversationID: turn.parentConversationID, output: 0, isRunning: true))
            }
        }
        return sessions
    }
}

public struct LiveOutputSpeed: Codable, Equatable, Sendable {
    public static let defaultInterval = 15
    public static let allowedIntervals = 15...60

    public struct Session: Codable, Equatable, Sendable, Identifiable {
        public let provider: Provider
        public let conversationID: String
        public let origin: String?
        public let model: String?
        public var title: String?
        public let project: String?
        public let parentConversationID: String?
        public var output: Double
        public var isRunning: Bool?

        public var id: String { "\(provider.rawValue):\(origin ?? ""):\(conversationID):\(model ?? "")" }
        public var conversationKey: ConversationKey {
            ConversationKey(provider: provider, conversationID: conversationID, origin: origin)
        }
        public var rootKey: ConversationKey {
            ConversationKey(provider: provider, conversationID: parentConversationID ?? conversationID, origin: origin)
        }
    }

    public struct Family: Codable, Equatable, Identifiable, Sendable {
        public struct Member: Codable, Equatable, Identifiable, Sendable {
            public let conversationID: String
            public let title: String?
            public let models: [String]
            public let tokensPerSecond: Double
            public var id: String { conversationID }
        }

        public let provider: Provider
        public let conversationID: String
        public let origin: String?
        public let title: String?
        public let models: [String]
        public let tokensPerSecond: Double
        public let members: [Member]
        public var id: ConversationKey {
            ConversationKey(provider: provider, conversationID: conversationID, origin: origin)
        }
        public var hasChildren: Bool { members.contains { $0.conversationID != conversationID } }
    }

    public let sampledAt: Date
    public let windowSeconds: Int
    public let sessions: [Session]
    public let families: [Family]
    public var tokensPerSecond: Double { sessions.reduce(0) { $0 + $1.output } / Double(windowSeconds) }

    public func matching(origin: UsageOrigin) -> Self {
        guard origin != .all else { return self }
        return Self(sampledAt: sampledAt, windowSeconds: windowSeconds, sessions: sessions.filter { origin.includes($0.origin) },
                    families: families.filter { origin.includes($0.origin) })
    }

    public func widgetReading() -> WidgetSpeedSnapshot {
        struct Scope: Hashable {
            let provider: Provider
            let origin: String?
        }
        let groups = Dictionary(grouping: sessions) { Scope(provider: $0.provider, origin: $0.origin) }
        let output = groups.map { scope, entries in
            WidgetSpeedSnapshot.Output(provider: scope.provider.rawValue, origin: scope.origin,
                                       tokens: entries.reduce(0) { $0 + $1.output })
        }
        return WidgetSpeedSnapshot(sampledAt: sampledAt, windowSeconds: windowSeconds, output: output)
    }

    public struct Observer: Sendable {
        private var state: String?
        public init() {}

        public mutating func sample(
            _ records: [UsageRecord], at now: Date, interval: Int, inventory: [ConversationInventoryEntry] = []
        ) -> LiveOutputSpeed {
            struct Request: Encodable {
                let state: String?
                let records: [UsageRecord]
                let inventory: [ConversationInventoryEntry]
                let now: Date
                let period: Int
            }
            struct Response: Decodable {
                let state: String
                let reading: LiveOutputSpeed
            }
            let request = Request(state: state, records: records, inventory: inventory, now: now, period: interval)
            if let result = NativeUsageAnalysis.result("sample", request, as: Response.self, isoDates: true) {
                state = result.state
                return result.reading
            }
            return LiveOutputSpeed(sampledAt: now, windowSeconds: max(30, interval * 2), sessions: [], families: [])
        }
    }
}
