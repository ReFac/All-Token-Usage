import Foundation

enum RustCollector {
    static var executableURL: URL? {
        ProcessInfo.processInfo.environment["TOKEN_USAGE_FRONTEND"].map { URL(filePath: $0) }
            ?? Bundle.main.url(forResource: "token-usage", withExtension: nil)
    }

    static func transcripts(_ format: String, files: [URL]) -> [SourceScan?] {
        struct Rollout: Decodable {
            let records: [UsageRecord]
            let turn: CodexTurn?
        }
        guard let paths = try? JSONEncoder().encode(files.map(\.path)),
              let output = run(["__read-transcripts", format], stdin: paths) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { try Interchange.timestamp(from: $0) }
        guard let scans = try? decoder.decode([Rollout?].self, from: output) else { return [] }
        return scans.map { reading in
            reading.map { SourceScan(records: $0.records.filter(\.isValid), turns: $0.turn.map { [$0] } ?? []) }
        }
    }

    static func run(_ arguments: [String], stdin: Data? = nil, dataDirectory: URL? = nil) -> Data? {
        let environment = dataDirectory.map { ["TOKEN_USAGE_DATA_DIR": $0.path] }
        guard let executable = executableURL,
              let result = try? ProcessCapture.runBlocking(executable, arguments: arguments, timeout: 60,
                                                          stdin: stdin, environment: environment),
              result.status == 0 else { return nil }
        return result.output
    }
}
