import Foundation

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
public struct LiveOutputSpeed: Codable, Equatable, Sendable {
    public static let defaultInterval = 15
    public static let allowedIntervals = 15...60

    public struct Session: Codable, Equatable, Sendable, Identifiable {
        public let provider: Provider
        public let conversationID: String
        public let origin: String?
        public let model: String?
        public let title: String?
        public var output: Double

        public var id: String { "\(provider.rawValue):\(origin ?? ""):\(conversationID):\(model ?? "")" }
    }

    public let sampledAt: Date
    public let windowSeconds: Int
    public let sessions: [Session]
    public var tokensPerSecond: Double { sessions.reduce(0) { $0 + $1.output } / Double(windowSeconds) }

    public struct Observer: Sendable {
        private var known: [String: (output: Int64, seenAt: Date)] = [:]
        private var deltas: [(reportedAt: Date, session: Session)] = []

        public init() {}

        public mutating func sample(_ records: [UsageRecord], at now: Date, interval: Int) -> LiveOutputSpeed {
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
            for (id, record) in unique {
                guard let count = record.tokens.output, let stamp = record.timestamp else { continue }
                let previous = known[id]?.output
                known[id] = (max(previous ?? 0, count), now)
                let reportedAt = previous == nil ? stamp : now
                let added = count - (previous ?? 0)
                if reportedAt > start, added > 0 {
                    deltas.append((reportedAt, Session(provider: record.provider, conversationID: record.conversationID,
                                                       origin: record.origin, model: record.model, title: record.title,
                                                       output: Double(added))))
                }
            }
            var totals: [String: Session] = [:]
            for delta in deltas {
                let session = delta.session
                if totals[session.id] == nil { totals[session.id] = session }
                else { totals[session.id]?.output += session.output }
            }
            return LiveOutputSpeed(sampledAt: now, windowSeconds: seconds, sessions: totals.values.sorted {
                $0.output == $1.output ? $0.id < $1.id : $0.output > $1.output
            })
        }
    }
}
