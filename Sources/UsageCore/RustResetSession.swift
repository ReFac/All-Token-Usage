import Foundation

/// Keeps both macOS confirmation sheets connected to the same short-lived Rust review.
final class RustResetSession: @unchecked Sendable {
    struct Prepared: Decodable {
        let reviewID: UUID
        let account: CodexAccountQuota
        let expiresIn: TimeInterval
    }
    struct Confirmation: Decodable { let confirmed: Bool }
    struct Redemption: Decodable { let outcome: CodexResetOutcome }
    private struct Response<T: Decodable>: Decodable {
        let result: T?
        let error: String?
    }

    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()

    init(paths: AppPaths, environment: [String: String]) throws {
        guard let core = RustCollector.executableURL else { throw UsageError.operation("The account service is unavailable.") }
        process.executableURL = core
        process.arguments = ["__review-session"]
        var scoped = environment.filter { !ExtendedCollector.localTraeKeys.contains($0.key) }
        scoped["TOKEN_USAGE_DATA_DIR"] = paths.dataDirectory.path
        scoped["HOME"] = paths.home.path
        process.environment = scoped
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
    }

    deinit {
        try? input.fileHandleForWriting.close()
        if process.isRunning { process.terminate() }
    }

    // Only the owning UsageEngine actor exchanges messages through this pipe.
    func request<T: Decodable>(_ parameters: [String: String]) throws -> T {
        guard process.isRunning else { throw UsageError.operation("Start a new Codex reset review.") }
        var line = try JSONEncoder().encode(parameters)
        line.append(10)
        try input.fileHandleForWriting.write(contentsOf: line)
        var response = Data()
        while response.count < 1_048_576 {
            let chunk = output.fileHandleForReading.availableData
            if chunk.isEmpty { break }
            response.append(chunk)
            if response.last == 10 { break }
        }
        guard let reply = try? JSONDecoder().decode(Response<T>.self, from: response) else {
            throw UsageError.operation("The Codex account service did not confirm the request.")
        }
        if let error = reply.error { throw UsageError.operation(error) }
        guard let result = reply.result else { throw UsageError.operation("Invalid account response.") }
        return result
    }
}
