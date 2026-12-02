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
        var minutes: [Date: Double] = [:]
        var missing = 0
        var total = 0.0
        for record in records {
            guard let output = record.tokens.output, let timestamp = record.timestamp else {
                missing += 1
                continue
            }
            guard output > 0 else { continue }
            let minute = Date(timeIntervalSince1970: floor(timestamp.timeIntervalSince1970 / 60) * 60)
            minutes[minute, default: 0] += Double(output)
            total += Double(output)
        }
        activeMinutes = minutes.count
        average = minutes.isEmpty ? nil : total / Double(minutes.count)
        peak = minutes.max { left, right in
            left.value == right.value ? left.key < right.key : left.value < right.value
        }.map { Minute(start: $0.key, tokens: $0.value) }
        latestHour = minutes.keys.max().map { latest in
            (0..<60).map { offset in
                let start = latest.addingTimeInterval(Double(offset - 59) * 60)
                return Minute(start: start, tokens: minutes[start, default: 0])
            }
        } ?? []
        missingEvents = missing
    }
}

/// Observes the counters reported by real CLI sessions in a sliding time window.
public struct LiveOutputInspection: Sendable {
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

    public let sampledAt: Date
    public let windowSeconds: Int
    public let sessions: [Session]
    public var tokensPerSecond: Double { sessions.reduce(0) { $0 + $1.output } / Double(windowSeconds) }

    public func matching(origin: UsageOrigin) -> Self {
        guard origin != .all else { return self }
        return Self(sampledAt: sampledAt, windowSeconds: windowSeconds, sessions: sessions.filter { origin.includes($0.origin) })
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
        private var known: [String: (output: Int64, seenAt: Date)] = [:]
        private var deltas: [(reportedAt: Date, session: Session)] = []

        public init() {}

        public mutating func sample(
            _ records: [UsageRecord], at now: Date, interval: Int, inventory: [ConversationInventoryEntry] = []
        ) -> LiveOutputSpeed {
            let seconds = max(30, interval * 2)
            let start = now.addingTimeInterval(-Double(seconds))
            known = known.filter { now.timeIntervalSince($0.value.seenAt) < 300 }
            deltas.removeAll { $0.reportedAt <= start || $0.reportedAt > now }
            var unique: [String: UsageRecord] = [:]
            for record in records {
                guard let stamp = record.timestamp, stamp <= now, let count = record.tokens.output, count >= 0,
                      count > (unique[record.id]?.tokens.output ?? -1) else { continue }
                unique[record.id] = record
            }
            let current = Array(unique.values)
            if current.isEmpty && deltas.isEmpty {
                return LiveOutputSpeed(sampledAt: now, windowSeconds: seconds, sessions: [])
            }
            var hierarchy = ConversationHierarchy(current, inventory: inventory)
            var titles: [ConversationKey: String] = [:]
            for entry in inventory {
                titles[entry.id] = Self.title(entry.title, for: entry.id) ?? titles[entry.id]
            }
            for record in current {
                let key = record.conversation
                titles[key] = titles[key] ?? Self.title(record.title, for: key)
                if let parent = record.parentConversationID {
                    let owner = ConversationKey(provider: key.provider, conversationID: parent, origin: key.origin)
                    titles[owner] = titles[owner] ?? Self.title(record.parentTitle, for: owner)
                }
            }
            for (id, record) in unique {
                guard let count = record.tokens.output, let stamp = record.timestamp else { continue }
                let previous = known[id]?.output
                known[id] = (max(previous ?? 0, count), now)
                let reportedAt = previous == nil ? stamp : now
                let added = count - (previous ?? 0)
                if reportedAt > start, added > 0 {
                    let root = hierarchy.root(record.conversation)
                    deltas.append((reportedAt, Session(provider: record.provider, conversationID: record.conversationID,
                                                       origin: record.origin, model: record.model, title: titles[root],
                                                       project: record.project,
                                                       parentConversationID: root == record.conversation ? nil : root.conversationID,
                                                       output: Double(added))))
                }
            }
            var totals: [String: Session] = [:]
            for delta in deltas {
                var session = delta.session
                let family = hierarchy.root(session.conversationKey)
                let root = family == session.conversationKey ? hierarchy.root(session.rootKey) : family
                session.title = titles[root] ?? (root == session.rootKey ? session.title : nil)
                if totals[session.id] == nil { totals[session.id] = session }
                else {
                    totals[session.id]?.output += session.output
                    if totals[session.id]?.title == nil { totals[session.id]?.title = session.title }
                }
            }
            return LiveOutputSpeed(sampledAt: now, windowSeconds: seconds, sessions: totals.values.sorted {
                $0.output == $1.output ? $0.id < $1.id : $0.output > $1.output
            })
        }

        private static func title(_ text: String?, for key: ConversationKey) -> String? {
            guard let value = text?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty,
                  value != key.conversationID, UUID(uuidString: value) == nil else { return nil }
            return value
        }
    }
}
