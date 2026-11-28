import Foundation

struct RemoteScanResult: Sendable {
    let host: String
    let provider: Provider
    var records: [UsageRecord] = []
    var error: String?
}

enum RemoteUsage {
    static func fetch(
        _ host: RemoteHost, providers: [Provider], sshConfig: String?
    ) async -> [RemoteScanResult] {
        guard !providers.isEmpty else { return [] }
        // Revalidate a destination read from disk before passing it as a process argument.
        guard let remote = try? RemoteHost(destination: host.destination) else {
            return providers.map { RemoteScanResult(host: host.destination, provider: $0, error: "Invalid SSH destination") }
        }
        let configuration: [String]
        let runner: RemoteCommand
        do {
            configuration = try Self.configuration(sshConfig)
            if let payload = RemotePayload.load() {
                runner = try await prepare(host: remote, configuration: configuration, payload: payload)
            } else {
                runner = RemoteCommand(prefix: ["token-usage-agent"])
            }
        } catch {
            return providers.map {
                RemoteScanResult(host: remote.destination, provider: $0, error: error.localizedDescription)
            }
        }
        return await withTaskGroup(of: RemoteScanResult.self, returning: [RemoteScanResult].self) { group in
            for provider in providers {
                group.addTask {
                    var result = RemoteScanResult(host: remote.destination, provider: provider)
                    do {
                        let response = try await connect(
                            host: remote, configuration: configuration, command: runner.scan(provider),
                            timeout: 45
                        )
                        guard response.status == 0 else {
                            throw UsageError.operation("SSH or remote agent failed (exit \(response.status)).")
                        }
                        result.records = try Interchange.decode(response.output).compactMap {
                            $0.provider == provider ? $0.withMetadata(origin: remote.destination) : nil
                        }
                    } catch {
                        result.error = error.localizedDescription
                    }
                    return result
                }
            }
            var results: [RemoteScanResult] = []
            for await result in group { results.append(result) }
            return results
        }
    }
}

enum ProcessCapture {
    struct Result: Sendable {
        let status: Int32
        let output: Data
    }

    static func run(
        _ executable: URL, arguments: [String], timeout: TimeInterval, stdin: Data? = nil
    ) async throws -> Result {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(with: Swift.Result {
                    try runBlocking(executable, arguments: arguments, timeout: timeout, stdin: stdin)
                })
            }
        }
    }

    private static func runBlocking(
        _ executable: URL, arguments: [String], timeout: TimeInterval, stdin: Data?
    ) throws -> Result {
        let manager = FileManager.default
        let directory = manager.temporaryDirectory.appending(path: UUID().uuidString)
        try manager.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? manager.removeItem(at: directory) }
        let outputURL = directory.appending(path: "stdout")
        guard manager.createFile(atPath: outputURL.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw UsageError.operation("Unable to create process output.")
        }
        let output = try FileHandle(forWritingTo: outputURL)
        defer { try? output.close() }
        var input: FileHandle?
        defer { try? input?.close() }
        if let stdin {
            let inputURL = directory.appending(path: "stdin")
            try stdin.write(to: inputURL)
            input = try FileHandle(forReadingFrom: inputURL)
        }
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.standardInput = input ?? FileHandle.nullDevice
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        try process.run()
        let deadline = Date().addingTimeInterval(timeout)
        while exited.wait(timeout: .now() + 0.3) == .timedOut {
            let size = (try? outputURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            if Date() >= deadline || size > 100_000_000 {
                process.terminate()
                if exited.wait(timeout: .now() + 1) == .timedOut { kill(process.processIdentifier, SIGKILL) }
                throw UsageError.operation(size > 100_000_000 ? "Process output is too large." : "Process timed out.")
            }
        }
        let size = try outputURL.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard size <= 100_000_000 else { throw UsageError.operation("Process output is too large.") }
        return Result(status: process.terminationStatus, output: try Data(contentsOf: outputURL))
    }
}
