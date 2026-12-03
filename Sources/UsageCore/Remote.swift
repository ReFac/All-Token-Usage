import Foundation

struct RemoteScanResult: Sendable, Decodable {
    let host: String
    let provider: Provider
    var records: [UsageRecord] = []
    var inventory: [ConversationInventoryEntry]?
    var error: String?
}

struct RemoteHostUpdate: Sendable {
    enum Metadata: Sendable {
        case reading(RemoteHostSettings)
        case unavailable(String)
    }

    let host: String
    let scans: [RemoteScanResult]
    let metadata: Metadata?
}

struct RemoteSpeedReading: Decodable, Sendable {
    let intervalSeconds: Int
    let records: [UsageRecord]
}

/// Shares a single in-flight SSH request per host across the dashboard and menu.
/// Keep serving local samples while a remote collector is starting or reconnecting.
actor RemoteLiveOutput {
    private struct Slot {
        var configuration: String?
        var runner: RemoteCommand?
        var reading: RemoteSpeedReading?
        var intervalHint: Int
        var nextRead = Date.distantPast
        var pending: UUID?
    }

    private var hosts: [String: Slot] = [:]

    func latest(for remote: RemoteHost, sshConfig: String?, intervalHint: Int) -> RemoteSpeedReading {
        let now = Date.now
        var slot = hosts[remote.destination] ?? Slot(configuration: sshConfig, intervalHint: intervalHint)
        if slot.configuration != sshConfig || slot.intervalHint != intervalHint {
            slot = Slot(configuration: sshConfig, intervalHint: intervalHint)
        }
        if slot.pending == nil, now >= slot.nextRead {
            let id = UUID()
            let previous = slot.runner
            slot.pending = id
            Task {
                let result = try? await RemoteUsage.liveSample(remote, sshConfig: sshConfig, runner: previous)
                finish(host: remote.destination, id: id, startedAt: now, reading: result)
            }
        }
        hosts[remote.destination] = slot
        return slot.reading ?? RemoteSpeedReading(intervalSeconds: intervalHint, records: [])
    }

    private func finish(host: String, id: UUID, startedAt: Date, reading: (RemoteCommand, RemoteSpeedReading)?) {
        guard var slot = hosts[host], slot.pending == id else { return }
        slot.pending = nil
        slot.runner = reading?.0
        slot.reading = reading?.1
        if let reading {
            slot.nextRead = startedAt.addingTimeInterval(Double(reading.1.intervalSeconds))
        } else {
            slot.nextRead = Date.now.addingTimeInterval(Double(max(30, slot.intervalHint)))
        }
        hosts[host] = slot
    }

    func reset() { hosts.removeAll() }
}

enum RemoteUsage {
    static func liveSample(
        _ host: RemoteHost, sshConfig: String?, runner saved: RemoteCommand?
    ) async throws -> (RemoteCommand, RemoteSpeedReading) {
        let remote = try RemoteHost(destination: host.destination)
        let configuration = try Self.configuration(sshConfig)
        let runner: RemoteCommand
        if let saved {
            runner = saved
        } else {
            runner = try await prepare(host: remote, configuration: configuration)
        }
        let response = try await connect(host: remote, configuration: configuration,
                                         command: runner.prefix + ["live", "--sampling"], timeout: 15)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { try Interchange.timestamp(from: $0) }
        let payload: RemoteSpeedReading
        if response.status == 0, let sample = try? decoder.decode(RemoteSpeedReading.self, from: response.output) {
            payload = sample
        } else if response.status == 0, let records = try? Interchange.decode(response.output) {
            payload = RemoteSpeedReading(intervalSeconds: HostPerformance.standardSpeedSeconds, records: records)
        } else {
            let legacy = try await connect(host: remote, configuration: configuration,
                                           command: runner.prefix + ["live"], timeout: 15)
            guard legacy.status == 0 else { throw UsageError.operation("Could not read recent output from this SSH host.") }
            payload = RemoteSpeedReading(intervalSeconds: HostPerformance.standardSpeedSeconds,
                                         records: try Interchange.decode(legacy.output))
        }
        let records = payload.records
            .filter { $0.tokens.output != nil }
            .map { $0.withMetadata(origin: remote.destination) }
        let interval = LiveOutputSpeed.allowedIntervals.contains(payload.intervalSeconds)
            ? payload.intervalSeconds : HostPerformance.standardSpeedSeconds
        return (runner, RemoteSpeedReading(intervalSeconds: interval, records: records))
    }

    static func setPolling(
        _ host: RemoteHost, provider: Provider?, changes: [(PollingKind, Int?)], sshConfig: String?
    ) async throws -> RemoteHostSettings {
        let remote = try RemoteHost(destination: host.destination)
        let configuration = try Self.configuration(sshConfig)
        let runner = try await prepare(host: remote, configuration: configuration)
        let fields = changes.flatMap { kind, seconds in
            [kind == .usage ? "--usage-seconds" : "--quota-seconds", seconds.map(String.init) ?? "off"]
        }
        let response = try await connect(host: remote, configuration: configuration,
                                         command: runner.prefix + ["metadata", "--polling-provider", provider?.rawValue ?? "all"] + fields,
                                         timeout: 40)
        guard response.status == 0 else {
            throw UsageError.operation("The remote collector could not save the polling intervals.")
        }
        return try JSONDecoder().decode(RemoteHostSettings.self, from: response.output)
    }

    static func fetch(
        _ host: RemoteHost, providers: [Provider], readMetadata: Bool, sshConfig: String?, forceQuota: String? = nil
    ) async -> RemoteHostUpdate {
        do {
            // Revalidate a destination read from disk before passing it as a process argument.
            let remote = try RemoteHost(destination: host.destination)
            let configuration = try Self.configuration(sshConfig)
            let runner = try await prepare(host: remote, configuration: configuration)
            let transport: Transport = { command in
                try await connect(host: remote, configuration: configuration, command: command, timeout: 90)
            }
            async let scans = sourceReadings(host: remote, providers: providers, runner: runner, configuration: configuration)
            async let metadata = readMetadata ? fetchMetadata(runner: runner, transport: transport, forceQuota: forceQuota) : nil
            return try await RemoteHostUpdate(host: remote.destination, scans: scans, metadata: metadata)
        } catch {
            let scans = providers.map { RemoteScanResult(host: host.destination, provider: $0, error: error.localizedDescription) }
            return RemoteHostUpdate(host: host.destination, scans: scans, metadata: readMetadata ? .unavailable(error.localizedDescription) : nil)
        }
    }

    static func fetchMetadata(
        runner: RemoteCommand, transport: @escaping Transport, forceQuota: String? = nil
    ) async -> RemoteHostUpdate.Metadata {
        do {
            let args = runner.prefix + ["metadata", "--refresh"]
            var response = try await transport(args + (forceQuota.map { ["--force-quota", $0] } ?? []))
            if response.status == 2, forceQuota != nil { response = try await transport(args) }
            guard response.status == 0 else {
                return .unavailable("The SSH collector could not provide host settings.")
            }
            let settings = try JSONDecoder().decode(RemoteHostSettings.self, from: response.output)
            return .reading(settings)
        } catch {
            return .unavailable("The SSH collector could not provide host settings.")
        }
    }

    typealias Transport = @Sendable ([String]) async throws -> ProcessCapture.Result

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

    static func runBlocking(
        _ executable: URL, arguments: [String], timeout: TimeInterval, stdin: Data?, environment: [String: String]? = nil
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
        // An SSH config can forward arbitrary environment variables. Keep
        // opted-in local TRAE credentials on the collector's own machine.
        process.environment = environment ?? ProcessInfo.processInfo.environment.filter { !ExtendedCollector.localTraeKeys.contains($0.key) }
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
        return Result(status: process.terminationStatus, output: try Data(contentsOf: outputURL, options: .mappedIfSafe))
    }
}
