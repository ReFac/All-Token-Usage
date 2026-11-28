import CryptoKit
import Foundation

public enum TerminalInstaller {
    public static func install(bundled: URL, paths: AppPaths = AppPaths()) throws -> URL {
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
                return destination
            }
            guard (try? String(contentsOf: marker, encoding: .utf8)) == oldDigest else {
                throw UsageError.operation("An unmanaged token-usage executable already exists at ~/.local/bin.")
            }
        }
        let staged = destination.deletingLastPathComponent().appending(path: ".token-usage-" + UUID().uuidString)
        defer { try? manager.removeItem(at: staged) }
        try contents.write(to: staged)
        try manager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: staged.path)
        guard rename(staged.path, destination.path) == 0 else {
            throw UsageError.operation("Could not install the Terminal edition.")
        }
        try Data(newDigest.utf8).write(to: marker, options: .atomic)
        return destination
    }

    private static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

public struct AppUpdate: Codable, Sendable {
    public let version: String
    public let url: URL
    public let notes: String?
}

public enum UpdateFeed {
    public static let version = "1.0.0"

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
        guard release.url.isHTTPS, let incoming = parts(release.version), let current = parts(version) else {
            throw UsageError.invalidData("Invalid version or download URL in the update feed.")
        }
        return current.lexicographicallyPrecedes(incoming) ? release : nil
    }

    private static func parts(_ version: String) -> [Int]? {
        let parts = version.split(separator: ".", omittingEmptySubsequences: false).compactMap { Int($0) }
        guard parts.count == 3, parts.allSatisfy({ $0 >= 0 }) else { return nil }
        return parts
    }
}
