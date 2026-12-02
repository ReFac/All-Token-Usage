import Foundation
@testable import UsageCore

struct FixtureReading: Decodable {
    let records: [UsageRecord]
    let files: Int
    let failures: Int
    let detected: Bool
    let quota: AccountStatus?
}

func fixtureRead(_ sources: [[String: Any]], in context: ScanContext) throws -> [String: FixtureReading] {
    let paths = AppPaths(home: context.home)
    var environment = ExtendedCollector.environment(context)
    environment["TOKEN_USAGE_KIMI_SOURCE_PATH"] = context.environment["TOKEN_USAGE_KIMI_SOURCE_PATH"]
    let request: [String: Any] = [
        "home": context.home.path, "dataDirectory": paths.dataDirectory.path, "native": true,
        "sources": sources, "environment": environment,
    ]
    let input = try JSONSerialization.data(withJSONObject: request)
    guard let output = RustCollector.run(["__scan-primary"], stdin: input, dataDirectory: paths.dataDirectory) else {
        throw UsageError.operation("Rust fixture collection failed.")
    }
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .custom { reader in
        switch reader.codingPath.last?.stringValue {
        case "checkedAt", "resetsAt": return try Date(from: reader)
        default: return try Interchange.timestamp(from: reader)
        }
    }
    return try decoder.decode([String: FixtureReading].self, from: output)
}

func fixtureScan(_ provider: Provider, _ context: ScanContext) throws -> FixtureReading {
    let result = try fixtureRead([["id": provider.rawValue, "read": true]], in: context)
    guard let reading = result[provider.rawValue] else { throw UsageError.operation("Missing fixture provider.") }
    return reading
}

func fixtureCursorInventory(_ globalStorage: URL) throws -> [ConversationInventoryEntry] {
    struct Inventory: Decodable { let inventory: [ConversationInventoryEntry] }
    guard let data = RustCollector.run(["__cursor", "inventory", globalStorage.path]) else {
        throw UsageError.operation("Rust fixture inventory failed.")
    }
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .custom { try Interchange.timestamp(from: $0) }
    return try decoder.decode(Inventory.self, from: data).inventory
}
