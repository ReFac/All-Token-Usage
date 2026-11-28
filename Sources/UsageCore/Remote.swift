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
        if let sshConfig, !sshConfig.isEmpty {
            guard sshConfig.hasPrefix("/") else {
                return providers.map {
                    RemoteScanResult(
                        host: remote.destination, provider: $0,
                        error: "TOKEN_USAGE_SSH_CONFIG must be an absolute path."
                    )
                }
            }
            configuration = ["-F", sshConfig]
        } else {
            configuration = []
        }
        return await withTaskGroup(of: RemoteScanResult.self, returning: [RemoteScanResult].self) { group in
            for provider in providers {
                group.addTask {
                    var result = RemoteScanResult(host: remote.destination, provider: provider)
                    do {
                        let response = try await ProcessCapture.run(
                            URL(filePath: "/usr/bin/ssh"),
                            arguments: configuration + [
                                "-o", "BatchMode=yes", "-o", "ConnectTimeout=8",
                                "-o", "StrictHostKeyChecking=yes", "--", remote.destination,
                                "token-usage-agent", "scan", "--provider", provider.rawValue,
                            ],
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

    static func run(_ executable: URL, arguments: [String], timeout: TimeInterval) async throws -> Result {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(with: Swift.Result {
                    try runBlocking(executable, arguments: arguments, timeout: timeout)
                })
            }
        }
    }

    private static func runBlocking(
        _ executable: URL, arguments: [String], timeout: TimeInterval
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
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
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
