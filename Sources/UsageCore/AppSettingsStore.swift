import Foundation

public struct AppSettingsStore: Sendable {
    private let paths: AppPaths

    public init(paths: AppPaths) { self.paths = paths }

    public func read() throws -> AppSettings {
        do {
            return try DiskStore(paths: paths).read("settings.json", default: AppSettings())
        } catch {
            // Older CLI preferences may omit Swift's required default fields.
            guard let data = RustCollector.run(["__settings-read"], dataDirectory: paths.dataDirectory) else { throw error }
            return try JSONDecoder().decode(AppSettings.self, from: data)
        }
    }

    public func update(_ change: (inout AppSettings) throws -> Void) throws -> AppSettings {
        guard let executable = RustCollector.executableURL else { throw UsageError.operation("The settings service is unavailable.") }
        let process = Process(), input = Pipe(), output = Pipe()
        process.executableURL = executable
        process.arguments = ["__settings-edit"]
        var environment = ProcessInfo.processInfo.environment
        environment["TOKEN_USAGE_DATA_DIR"] = paths.dataDirectory.path
        process.environment = environment
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        let writes = input.fileHandleForWriting, reads = output.fileHandleForReading
        defer {
            try? writes.close()
            try? reads.close()
            process.waitUntilExit()
        }

        // Rust holds the shared lock until it receives this edit or the pipe closes.
        var data = Data()
        while data.last != 10 {
            let chunk = reads.availableData
            guard !chunk.isEmpty else { throw UsageError.operation("Could not read the shared settings.") }
            data.append(chunk)
        }
        let before = try JSONDecoder().decode(AppSettings.self, from: data)
        var after = before
        try change(&after)
        try after.validate()
        try writes.write(contentsOf: JSONEncoder().encode([before, after]))
        try writes.close()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw UsageError.operation("Could not save the shared settings.") }
        return after
    }
}
