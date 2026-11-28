import Foundation

struct RemoteScanResult: Sendable {
    let host: String
    let provider: Provider
    var records: [UsageRecord] = []
    var inventory: [ConversationInventoryEntry]?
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
        let transport: Transport = { command in
            try await connect(host: remote, configuration: configuration, command: command, timeout: 90)
        }
        if providers.count == 1, let provider = providers.first {
            return [await reading(host: remote.destination, provider: provider, runner: runner, transport: transport)]
        }
        async let inventory = providers.contains(.cursor) ? fetchInventory(host: remote.destination, runner: runner, transport: transport) : nil
        do {
            let result = try await transport(runner.prefix + ["batch"] + providers.map(\.rawValue))
            guard result.status == 0, let rows = try JSONSerialization.jsonObject(with: result.output) as? [String: [String: Any]] else {
                throw UsageError.operation("The remote collector could not return the requested sources.")
            }
            let metadata = await inventory
            return providers.map { id in
                var reading = RemoteScanResult(host: remote.destination, provider: id)
                if let entry = rows[id.rawValue], let array = entry["records"] as? [[String: Any]],
                   let events = try? Interchange.decode(JSONSerialization.data(withJSONObject: array)) {
                    reading.records = events.filter { $0.provider == id }.map { $0.withMetadata(origin: remote.destination) }
                    if (entry["failures"] as? Int ?? 0) > 0 { reading.error = "Some sources could not be read." }
                } else { reading.error = "Invalid remote source data." }
                if id == .cursor { reading.inventory = metadata }
                return reading
            }
        } catch {
            return providers.map { RemoteScanResult(host: remote.destination, provider: $0, error: error.localizedDescription) }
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
        return Result(status: process.terminationStatus, output: try Data(contentsOf: outputURL))
    }
}
