import Foundation

enum RustCollector {
    private static let developmentCore: URL? = {
        let root = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let launcher = root.appending(path: "Scripts/run-rust-core.sh")
        guard FileManager.default.isExecutableFile(atPath: launcher.path),
              let build = try? ProcessCapture.runBlocking(launcher, arguments: [], timeout: 300, stdin: nil),
              build.status == 0,
              let path = String(data: build.output, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
              path.hasPrefix("/"), FileManager.default.isExecutableFile(atPath: path) else { return nil }
        return URL(filePath: path)
    }()

    static var executableURL: URL? {
        if let override = ProcessInfo.processInfo.environment["TOKEN_USAGE_FRONTEND"] {
            return URL(filePath: override)
        }
        if let bundled = Bundle.main.url(forResource: "token-usage", withExtension: nil) { return bundled }
        // Standalone native helper in a Terminal distribution.
        let folder = URL(filePath: CommandLine.arguments[0]).standardizedFileURL.deletingLastPathComponent()
        if folder.lastPathComponent == "RemoteAgent" {
            let companion = folder.deletingLastPathComponent().appending(path: "token-usage")
            if FileManager.default.isExecutableFile(atPath: companion.path) { return companion }
        }
        let root = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        // SwiftPM products in this checkout use a source-built core in either build configuration.
        if folder.resolvingSymlinksInPath().path.hasPrefix(root.resolvingSymlinksInPath().appending(path: ".build").path + "/") { return developmentCore }
        #if DEBUG
        if Bundle.main.bundleURL.pathExtension != "app" { return developmentCore }
        #endif
        return nil
    }

    static func transcript(_ file: URL, format: String) throws -> [UsageRecord] {
        struct Rollout: Decodable { let records: [UsageRecord] }
        let paths = try JSONEncoder().encode([file.path])
        guard let output = run(["__read-transcripts", format], stdin: paths) else {
            throw UsageError.operation("The Terminal could not read this transcript.")
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { try Interchange.timestamp(from: $0) }
        guard let reading = try decoder.decode([Rollout?].self, from: output).first ?? nil else {
            throw UsageError.invalidData("The usage collector could not read this source.")
        }
        return reading.records.filter(\.isValid)
    }

    static func run(_ arguments: [String], stdin: Data? = nil, dataDirectory: URL? = nil,
                    localTraeCredentials: [String: String] = [:], processEnvironment: [String: String]? = nil) -> Data? {
        var environment = (processEnvironment ?? ProcessInfo.processInfo.environment).filter { !ExtendedCollector.localTraeKeys.contains($0.key) }
        for (key, value) in localTraeCredentials where ExtendedCollector.localTraeKeys.contains(key) { environment[key] = value }
        if let dataDirectory { environment["TOKEN_USAGE_DATA_DIR"] = dataDirectory.path }
        guard let executable = executableURL,
              let result = try? ProcessCapture.runBlocking(executable, arguments: arguments, timeout: 100,
                                                          stdin: stdin, environment: environment),
              result.status == 0 else { return nil }
        return result.output
    }
}
