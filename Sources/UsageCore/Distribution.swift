import Foundation

public enum TerminalInstaller {
    public static var coreExecutable: URL? { RustCollector.executableURL }

    public static func install(bundled: URL, paths: AppPaths = AppPaths()) throws -> URL {
        try install(bundled: bundled, paths: paths, replacingExecutable: nil)
    }

    static func install(bundled: URL, paths: AppPaths, replacingExecutable: URL?) throws -> URL {
        struct Request: Encodable {
            let bundled: String
            let destination: String
            let dataDirectory: String
            let replacingExecutable: String?
        }
        let destination = paths.terminalExecutable.standardizedFileURL
        let request = Request(bundled: bundled.path, destination: destination.path, dataDirectory: paths.dataDirectory.path,
                              replacingExecutable: replacingExecutable?.standardizedFileURL.path)
        guard RustCollector.run(["__release", "install-command"], stdin: try JSONEncoder().encode(request)) != nil else {
            throw UsageError.operation("Could not install the Terminal command. Check the installation path and any existing executable.")
        }
        return destination
    }
}

public struct AppUpdate: Codable, Sendable {
    public let version: String
    public let url: URL
    public let notes: String?
    var githubAssets: [GitHubUpdates.Asset]?
    var githubSignatures: [String: String]?

    public var canInstallDesktop: Bool {
        GitHubUpdates.signedDesktopPackage(in: githubAssets, signatures: githubSignatures) != nil
    }
}

public enum UpdateFeed {
    public static let version = "1.8.0"

    public static func check(_ url: URL) async throws -> AppUpdate? {
        try await GitHubUpdates.check(feed: url, currentVersion: version)
    }

    static func isNewer(_ candidate: String, than installed: String) -> Bool? {
        guard let incoming = parts(candidate), let current = parts(installed) else { return nil }
        return current.lexicographicallyPrecedes(incoming)
    }

    private static func parts(_ version: String) -> [Int]? {
        let pieces = version.split(separator: ".", omittingEmptySubsequences: false)
        guard pieces.count == 3, pieces.allSatisfy({ piece in
            !piece.isEmpty && piece.utf8.allSatisfy { (48...57).contains($0) }
                && (piece.count == 1 || piece.first != "0")
        }) else { return nil }
        let parts = pieces.compactMap { Int($0) }
        guard parts.count == 3 else { return nil }
        return parts
    }
}
