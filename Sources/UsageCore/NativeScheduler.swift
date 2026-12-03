import Foundation

/// Serialized transport for the Rust collector. The UI retains custody of macOS Keychain prompts.
actor NativeScheduler {
    struct Wake: Decodable, Sendable {
        let interval: TimeInterval
        let hooks: [String: TimeInterval]
    }
    private let connection: Connection
    private var pending: Task<Wake, Error>?

    init(paths: AppPaths, environment: [String: String]) {
        connection = Connection(paths: paths, environment: environment)
    }

    func tick(force: Bool, provider: Provider?, kind: String, origin: UsageOrigin,
              pricing: Bool, allowPrompt: Bool,
              onStart: (@MainActor @Sendable () -> Void)?) async throws -> Wake {
        struct Request: Encodable {
            let force: Bool
            let provider: String?
            let kind: String
            let origin: String
            let pricing: Bool
        }
        let data = try JSONEncoder().encode(Request(force: force, provider: provider?.rawValue, kind: kind,
                                                    origin: origin.storageValue, pricing: pricing))
        return try await submit(data, allowPrompt: allowPrompt, onStart: onStart)
    }

    func hosts(origin: UsageOrigin, edits: [(PollingKind, Int?)]? = nil, provider: Provider? = nil,
               liveMinutes: String? = nil) async throws {
        let operation = edits == nil && liveMinutes == nil ? "hostRefresh" : "hostPolling"
        var request = ["operation": operation, "origin": origin.storageValue]
        if let provider { request["provider"] = provider.rawValue }
        request["liveMinutes"] = liveMinutes
        for (kind, seconds) in edits ?? [] {
            request[kind.rawValue + "Minutes"] = seconds.map { "\($0 / 60)\"\($0 % 60)" } ?? "off"
        }
        let data = try JSONEncoder().encode(request)
        _ = try await submit(data, allowPrompt: false, onStart: nil)
    }

    private func submit(_ data: Data, allowPrompt: Bool,
                        onStart: (@MainActor @Sendable () -> Void)?) async throws -> Wake {
        let predecessor = pending
        let task = Task.detached(priority: .utility) { [connection] in
            _ = await predecessor?.result
            return try await connection.request(data, allowPrompt: allowPrompt, onStart: onStart)
        }
        pending = task
        return try await task.value
    }

    // All reads and writes are sequenced by the actor's task chain, including Keychain round trips.
    private final class Connection: @unchecked Sendable {
        let paths: AppPaths
        let environment: [String: String]
        var child: Process?
        var input: FileHandle?
        var output: FileHandle?
        var buffer = Data()

        init(paths: AppPaths, environment: [String: String]) {
            self.paths = paths
            self.environment = environment
        }

        deinit { close() }

        private func close() {
            try? input?.close()
            try? output?.close()
            if let child, child.isRunning { child.terminate() }
            input = nil
            output = nil
            child = nil
            buffer.removeAll()
        }

        private func connect() throws {
            if child?.isRunning == true { return }
            close()
            guard let executable = RustCollector.executableURL else {
                throw UsageError.operation("The Rust collector is unavailable.")
            }
            let process = Process()
            let incoming = Pipe(), outgoing = Pipe()
            var env = environment
            env["TOKEN_USAGE_DATA_DIR"] = paths.dataDirectory.path
            env["HOME"] = paths.home.path
            env["CFFIXED_USER_HOME"] = paths.home.path
            process.executableURL = executable
            process.arguments = ["__native-scheduler"]
            process.environment = env
            process.standardInput = incoming
            process.standardOutput = outgoing
            process.standardError = FileHandle.nullDevice
            try process.run()
            child = process
            input = incoming.fileHandleForWriting
            output = outgoing.fileHandleForReading
        }

        private func write(_ payload: Data) throws {
            var line = payload
            line.append(10)
            try input?.write(contentsOf: line)
        }

        private func read() throws -> Data {
            while buffer.count < 256_000 {
                if let end = buffer.firstIndex(of: 10) {
                    let data = Data(buffer[..<end])
                    buffer.removeSubrange(...end)
                    return data
                }
                guard let bytes = output?.availableData, !bytes.isEmpty else { break }
                buffer.append(bytes)
            }
            throw UsageError.operation("Lost the connection to the Rust collector.")
        }

        private func grants(_ providers: [String], allowPrompt: Bool) async -> [String: [String: String]] {
            var result: [String: [String: String]] = [:]
            for id in providers {
                guard let provider = Provider(rawValue: id),
                      let base = try? PlanCredentials.environment(for: provider, paths: paths, base: environment),
                      let scoped = try? AccountProfiles.selectedEnvironment(for: provider, paths: paths, base: base),
                      scoped[AccountProfiles.authenticationEnvironment] != AccountLoginMethod.apiKey.rawValue else { continue }
                var row: [String: String] = [:]
                row["profile"] = try? AccountProfiles.activeID(provider, paths: paths)
                if provider == .cursor {
                    switch await CursorAccountLogin.lookup(home: paths.home, environment: scoped, allowPrompt: allowPrompt) {
                    case let .active(session):
                        row["cookie"] = session.cookie
                        row["subject"] = session.subject
                        row["plan"] = session.plan
                    case .accessDenied: row["message"] = "Allow Cursor sign-in access to load dashboard token usage."
                    case .expired: row["message"] = "The Cursor sign-in expired. Sign in again in Cursor."
                    case .missing: row["message"] = "Sign in to Cursor to load dashboard token usage."
                    }
                } else if provider == .claude {
                    row["session"] = AccountProbe.claudeAccountToken(home: paths.home, environment: scoped)
                }
                result[id] = row
            }
            return result
        }

        func request(_ data: Data, allowPrompt: Bool, onStart: (@MainActor @Sendable () -> Void)?) async throws -> Wake {
            struct Reply: Decodable {
                let result: Wake?
                let error: String?
                let event: String?
                let keychain: [String]?
            }
            do {
                try connect()
                try write(data)
                var reply = try JSONDecoder().decode(Reply.self, from: read())
                if reply.event == "started" {
                    await onStart?()
                    let values = await grants(reply.keychain ?? [], allowPrompt: allowPrompt)
                    try write(JSONEncoder().encode(values))
                    reply = try JSONDecoder().decode(Reply.self, from: read())
                }
                guard let result = reply.result else {
                    throw UsageError.operation(reply.error ?? "Invalid collector response.")
                }
                return result
            } catch {
                close()
                throw error
            }
        }
    }
}
