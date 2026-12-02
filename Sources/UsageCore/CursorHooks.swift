import Foundation

public enum CursorHooks {
    static let usageNote = "Reads Cursor desktop turn totals from local hooks. Subagent usage and unresolved routed models may be unavailable."
    private static let maximumPayloadBytes = 128 * 1024

    public static func recordFromStandardInput() throws {
        var data = Data()
        while let chunk = try FileHandle.standardInput.read(upToCount: 4096), !chunk.isEmpty {
            data.append(chunk)
            if data.count > maximumPayloadBytes { return }
        }
        try record(data)
    }

    public static func record(_ data: Data, paths: AppPaths = AppPaths(), now: Date = Date()) throws {
        guard data.count <= maximumPayloadBytes else { return }
        let directory = paths.dataDirectory.appending(path: "CursorHooks")
        guard RustCollector.run(["__cursor", "record", directory.path, now.ISO8601Format()], stdin: data) != nil else {
            throw UsageError.operation("Unable to record Cursor desktop usage.")
        }
    }

    public static func isEnabled(paths: AppPaths = AppPaths()) throws -> Bool {
        try configure(paths, action: nil)
    }

    public static func setEnabled(_ enabled: Bool, paths: AppPaths = AppPaths()) throws {
        if enabled, !FileManager.default.isExecutableFile(atPath: paths.terminalExecutable.path),
           try !isEnabled(paths: paths) {
            throw UsageError.operation("Install the Terminal command before enabling Cursor desktop tracking.")
        }
        _ = try configure(paths, action: enabled ? "enable" : "disable")
    }

    private static func configure(_ paths: AppPaths, action: String?) throws -> Bool {
        let configuration = paths.home.appending(path: ".cursor/hooks.json")
        let executable = paths.terminalExecutable.path.replacingOccurrences(of: "'", with: "'\"'\"'")
        var arguments = ["__cursor", "configure", configuration.path, "'\(executable)' cursor-hooks record"]
        if let action { arguments.append(action) }
        guard let output = RustCollector.run(arguments), let result = try? JSONDecoder().decode(Bool.self, from: output) else {
            throw UsageError.operation("Unable to read or update Cursor hook settings.")
        }
        return result
    }
}
