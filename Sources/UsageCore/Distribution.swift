import CryptoKit
import Foundation

public enum TerminalInstaller {
    public static func install(bundled: URL, paths: AppPaths = AppPaths()) throws -> URL {
        try install(bundled: bundled, paths: paths, replacingExecutable: nil)
    }

    static func install(bundled: URL, paths: AppPaths, replacingExecutable: URL?) throws -> URL {
        let destination = paths.terminalExecutable
        let marker = destination.deletingLastPathComponent().appending(path: ".token-usage-installed")
        let manager = FileManager.default
        let contents = try Data(contentsOf: bundled)
        let newDigest = digest(contents)
        try manager.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let file = try? manager.attributesOfItem(atPath: destination.path) {
            guard file[.type] as? FileAttributeType == .typeRegular else {
                throw UsageError.operation("A different file already exists at ~/.local/bin/token-usage.")
            }
            let oldDigest = try digest(Data(contentsOf: destination))
            if oldDigest == newDigest {
                if (try? String(contentsOf: marker, encoding: .utf8)) != newDigest {
                    try Data(newDigest.utf8).write(to: marker, options: .atomic)
                }
                try syncRemotePayload(from: bundled, paths: paths)
                return destination
            }
            guard (try? String(contentsOf: marker, encoding: .utf8)) == oldDigest
                || replacingExecutable?.standardizedFileURL.path == destination.standardizedFileURL.path else {
                throw UsageError.operation("An unmanaged token-usage executable already exists at ~/.local/bin.")
            }
        }
        let staged = destination.deletingLastPathComponent().appending(path: ".token-usage-" + UUID().uuidString)
        defer { try? manager.removeItem(at: staged) }
        try contents.write(to: staged)
        try manager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: staged.path)
        try syncRemotePayload(from: bundled, paths: paths)
        guard rename(staged.path, destination.path) == 0 else {
            throw UsageError.operation("Could not install the Terminal edition.")
        }
        try Data(newDigest.utf8).write(to: marker, options: .atomic)
        return destination
    }

    private static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func syncRemotePayload(from executable: URL, paths: AppPaths) throws {
        let source = executable.deletingLastPathComponent().appending(path: "RemoteAgent", directoryHint: .isDirectory)
        let manager = FileManager.default
        guard manager.fileExists(atPath: source.path) else { return }
        let destination = paths.dataDirectory.appending(path: "RemoteAgent", directoryHint: .isDirectory)
        let files = ["token_usage.py", "token_usage_agent.py", "portable_accounts.py", "portable_profiles.py", "extended_scan.py", "extended_logs.py", "extended_sqlite.py", "extended_hooks.py", "lmstudio_reader.py", "token-usage-scan", "token-usage-native"]
            .filter { manager.fileExists(atPath: source.appending(path: $0).path) }
        if files.allSatisfy({
            manager.contentsEqual(atPath: source.appending(path: $0).path, andPath: destination.appending(path: $0).path)
        }) { return }

        try manager.createDirectory(at: paths.dataDirectory, withIntermediateDirectories: true,
                                    attributes: [.posixPermissions: 0o700])
        let staging = paths.dataDirectory.appending(path: ".RemoteAgent-" + UUID().uuidString)
        try manager.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? manager.removeItem(at: staging) }
        for name in files {
            try manager.copyItem(at: source.appending(path: name), to: staging.appending(path: name))
        }
        if renamex_np(staging.path, destination.path, UInt32(RENAME_EXCL)) == 0 { return }
        let info = try destination.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard info.isDirectory == true, info.isSymbolicLink != true,
              renamex_np(staging.path, destination.path, UInt32(RENAME_SWAP)) == 0 else {
            throw UsageError.operation("Could not install the bundled remote Terminal collector.")
        }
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
    public static let version = "1.6.8"

    public static func check(_ url: URL) async throws -> AppUpdate? {
        guard url.isHTTPS else { throw UsageError.operation("The update feed must use HTTPS.") }
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              http.url?.isHTTPS == true, data.count < 64_000 else {
            throw UsageError.operation("The update feed could not be read.")
        }
        let release = try JSONDecoder().decode(AppUpdate.self, from: data)
        guard release.url.isHTTPS, let newer = isNewer(release.version, than: version) else {
            throw UsageError.invalidData("Invalid version or download URL in the update feed.")
        }
        return newer ? AppUpdate(version: release.version, url: release.url, notes: release.notes) : nil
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
