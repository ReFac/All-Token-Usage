import Foundation

struct RemoteScanResult: Sendable {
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

/// Shares a single in-flight SSH request per host across the dashboard and menu.
/// Keep serving local samples while a remote collector is starting or reconnecting.
actor RemoteLiveOutput {
    private struct Slot {
        var configuration: String?
        var runner: RemoteCommand?
        var records: [UsageRecord] = []
        var nextRead = Date.distantPast
        var pending: UUID?
    }

    private var hosts: [String: Slot] = [:]

    func latest(for remote: RemoteHost, sshConfig: String?) -> [UsageRecord] {
        let now = Date.now
        var slot = hosts[remote.destination] ?? Slot(configuration: sshConfig)
        if slot.configuration != sshConfig { slot = Slot(configuration: sshConfig) }
        if slot.pending == nil, now >= slot.nextRead {
            let id = UUID()
            let previous = slot.runner
            slot.pending = id
            Task {
                let result = try? await RemoteUsage.liveSample(remote, sshConfig: sshConfig, runner: previous)
                finish(host: remote.destination, id: id, reading: result)
            }
        }
        hosts[remote.destination] = slot
        return slot.records
    }

    private func finish(host: String, id: UUID, reading: (RemoteCommand, [UsageRecord])?) {
        guard var slot = hosts[host], slot.pending == id else { return }
        slot.pending = nil
        slot.runner = reading?.0
        slot.records = reading?.1 ?? []
        slot.nextRead = Date.now.addingTimeInterval(reading == nil ? 30 : 1)
        hosts[host] = slot
    }

    func reset() { hosts.removeAll() }
}

enum RemoteUsage {
    static func liveSample(
        _ host: RemoteHost, sshConfig: String?, runner saved: RemoteCommand?
    ) async throws -> (RemoteCommand, [UsageRecord]) {
        let remote = try RemoteHost(destination: host.destination)
        let configuration = try Self.configuration(sshConfig)
        let runner: RemoteCommand
        if let saved {
            runner = saved
        } else if let payload = RemotePayload.load() {
            runner = try await prepare(host: remote, configuration: configuration, payload: payload)
        } else {
            runner = RemoteCommand(prefix: ["token-usage-agent"])
        }
        let response = try await connect(host: remote, configuration: configuration,
                                         command: runner.prefix + ["live"], timeout: 15)
        guard response.status == 0 else { throw UsageError.operation("Could not read recent output from this SSH host.") }
        let records = try Interchange.decode(response.output)
            .filter { $0.tokens.output != nil }
            .map { $0.withMetadata(origin: remote.destination) }
        return (runner, records)
    }

    static func setPolling(
        _ host: RemoteHost, provider: Provider?, changes: [(PollingKind, Int?)], sshConfig: String?
    ) async throws -> RemoteHostSettings {
        let remote = try RemoteHost(destination: host.destination)
        let configuration = try Self.configuration(sshConfig)
        let runner: RemoteCommand
        if let payload = RemotePayload.load() {
            runner = try await prepare(host: remote, configuration: configuration, payload: payload)
        } else {
            runner = RemoteCommand(prefix: ["token-usage-agent"])
        }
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
            let runner: RemoteCommand
            if let payload = RemotePayload.load() {
                runner = try await prepare(host: remote, configuration: configuration, payload: payload)
            } else {
                runner = RemoteCommand(prefix: ["token-usage-agent"])
            }
            let transport: Transport = { command in
                try await connect(host: remote, configuration: configuration, command: command, timeout: 90)
            }
            async let scans = readings(host: remote.destination, providers: providers, runner: runner, transport: transport)
            async let metadata = readMetadata ? fetchMetadata(runner: runner, transport: transport, forceQuota: forceQuota) : nil
            return await RemoteHostUpdate(host: remote.destination, scans: scans, metadata: metadata)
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

    static func readings(
        host: String, providers: [Provider], runner: RemoteCommand, transport: @escaping Transport
    ) async -> [RemoteScanResult] {
        guard !providers.isEmpty else { return [] }
        do {
            let result = try await transport(runner.prefix + ["batch"] + providers.map(\.rawValue))
            if result.status == 2, providers.count == 1, let provider = providers.first {
                // Older server collectors only support a single-source scan.
                return [await reading(host: host, provider: provider, runner: runner, transport: transport)]
            }
            guard result.status == 0, let rows = try? CollectorBatchEntry.decode(result.output) else {
                throw UsageError.operation("The remote collector could not return the requested sources.")
            }
            let metadata = providers.contains(.cursor) ? await fetchInventory(host: host, runner: runner, transport: transport) : nil
            return providers.map { id in
                var reading = RemoteScanResult(host: host, provider: id)
                if let entry = rows[id.rawValue], let events = entry.records {
                    reading.records = events.compactMap { $0.provider == id ? $0.withMetadata(origin: host) : nil }
                    if (entry.failures ?? 0) > 0 { reading.error = "Some sources could not be read." }
                } else { reading.error = "Invalid remote source data." }
                if id == .cursor { reading.inventory = metadata }
                return reading
            }
        } catch {
            return providers.map { RemoteScanResult(host: host, provider: $0, error: error.localizedDescription) }
        }
    }

    typealias Transport = @Sendable ([String]) async throws -> ProcessCapture.Result

    static func reading(host: String, provider: Provider, runner: RemoteCommand, transport: @escaping Transport) async -> RemoteScanResult {
        async let metadata = provider == .cursor ? fetchInventory(host: host, runner: runner, transport: transport) : nil
        var result = RemoteScanResult(host: host, provider: provider)
        do {
            let response = try await transport(runner.scan(provider))
            guard response.status == 0 else {
                throw UsageError.operation("SSH or remote agent failed (exit \(response.status)).")
            }
            result.records = try Interchange.decode(response.output).compactMap {
                $0.provider == provider ? $0.withMetadata(origin: host) : nil
            }
        } catch {
            result.error = error.localizedDescription
        }
        result.inventory = await metadata
        return result
    }

    private static func fetchInventory(host: String, runner: RemoteCommand, transport: Transport) async -> [ConversationInventoryEntry]? {
        // Older collectors don't support inventory. Keep their usage and the last inventory for that host.
        guard let response = try? await transport(runner.prefix + ["inventory", "--provider", "cursor"]), response.status == 0,
              let rows = (try? JSONSerialization.jsonObject(with: response.output)) as? [JSONObject] else { return nil }
        var entries: [ConversationKey: ConversationInventoryEntry] = [:]
        for row in rows {
            guard (row["provider"] as? String) == Provider.cursor.rawValue, (row["source"] as? String) == "ide",
                  let id = (row["conversationID"] as? String)?.nilIfEmpty else { return nil }
            let timestamp = JSONFields.date(row["timestamp"])
            if let value = row["timestamp"], !(value is NSNull), timestamp == nil { return nil }
            let entry = ConversationInventoryEntry(provider: .cursor, conversationID: id, title: row["title"] as? String,
                                                   project: row["project"] as? String, timestamp: timestamp, source: "ide", origin: host,
                                                   parentConversationID: (row["parentConversationID"] as? String)?.nilIfEmpty)
            entries[entry.id] = entry
        }
        return entries.values.sorted { $0.conversationID < $1.conversationID }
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
