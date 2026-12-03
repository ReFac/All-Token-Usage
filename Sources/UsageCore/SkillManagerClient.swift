import Foundation

public enum SkillManagerClient {
    public struct Entry: Codable, Sendable, Identifiable {
        public let id: String
        public let slug: String
        public let name: String
        public let description: String
        public let repository: String?
        public let path: String?
        public let revision: String?
        public let url: URL?
        public let installs: Int?
    }

    public struct Installed: Decodable, Sendable, Identifiable {
        public let entry: Entry
        public let enabled: [String]
        public let external: [String]
        public let locked: [String]?
        public let managed: Bool
        public func isInstalled(_ target: String) -> Bool { enabled.contains(target) || external.contains(target) }
        public func isLocked(_ target: String) -> Bool { (locked ?? external).contains(target) }
        public var id: String { entry.id }
    }

    public struct Target: Decodable, Sendable, Identifiable {
        public let id: String
        public let name: String
        public let available: Bool?
    }

    public struct Preview: Decodable, Sendable, Identifiable {
        public let entry: Entry
        public let manifest: String
        public var id: String { entry.id }
    }

    public struct SyncReport: Decodable, Sendable {
        public let skills: Int
        public let installations: Int
        public let errors: [String]
    }

    public struct Operation: Decodable, Sendable, Identifiable {
        public struct Change: Decodable, Sendable {
            public let slug: String
            public let target: String
            public let installed: Bool
        }

        public let id: String
        public let timestamp: String
        public let kind: String
        public let changes: [Change]
        public let canUndo: Bool
    }

    public struct Response: Decodable, Sendable {
        public let installed: [Installed]?
        public let targets: [Target]?
        public let canUndo: Bool?
        public let retentionHours: Int?
        public let history: [Operation]?
        public let entries: [Entry]?
        public let preview: Preview?
        public let hiddenTargets: [String]?
        public let syncReport: SyncReport?
    }

    public enum Action: String, Encodable, Sendable {
        case list, configure, syncAll, discover, inspect, install, set, undo, bulkInstall, bulkUninstall
    }

    public static func request(_ action: Action, query: String = "", refresh: Bool = false,
                               entry: Entry? = nil, source: String? = nil,
                               targets: [String] = [], slugs: [String] = [], entries: [Entry] = [],
                               host: String? = nil, retentionHours: Int? = nil, operationID: String? = nil) async throws -> Response {
        struct Input: Encodable {
            let action: Action
            let query: String
            let refresh: Bool
            let repository: String?
            let path: String?
            let revision: String?
            let slug: String?
            let localSource: String?
            let targets: [String]
            let slugs: [String]
            let entries: [Entry]
            let host: String?
            let retentionHours: Int?
            let operationID: String?
        }
        struct Reply: Decodable {
            let result: Response?
            let error: String?
        }
        guard let executable = RustCollector.executableURL else {
            throw UsageError.operation("The Terminal core is unavailable.")
        }
        let input = Input(action: action, query: query, refresh: refresh,
                          repository: entry?.repository, path: entry?.path, revision: entry?.revision,
                          slug: entry?.slug, localSource: source, targets: targets, slugs: slugs,
                          entries: entries, host: host, retentionHours: retentionHours, operationID: operationID)
        let output = try await ProcessCapture.run(executable, arguments: ["__skills"],
                                                  timeout: host != nil || [.syncAll, .undo, .bulkInstall, .bulkUninstall].contains(action) ? 300 : 115,
                                                  stdin: JSONEncoder().encode(input))
        guard output.status == 0 else { throw UsageError.operation("Could not load the Skills Manager.") }
        let reply = try JSONDecoder().decode(Reply.self, from: output.output)
        guard let result = reply.result else {
            throw UsageError.operation(reply.error ?? "Could not load the Skills Manager.")
        }
        return result
    }
}
