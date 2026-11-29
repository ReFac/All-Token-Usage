import AppKit
import CoreServices
import CryptoKit
import Darwin
import Foundation

public enum GitHubUpdates {
    private static let repository = "ReFac/All-Token-Usage"
    public static let releasesURL = URL(string: "https://github.com/\(repository)/releases")!
    static let signingPublicKey = "DSSB65hsVNP2FnR26cKjM1pV00EjOKNM0/6hhMoUFzM="
    private static let metadataURL = URL(string: "https://api.github.com/repos/\(repository)/releases/latest")!
    private static let bundleIdentifier = "io.github.clis-token-usage"
    private static let terminalAssets = ["All-Token-Usage-terminal-macOS-arm64.zip", "Clis-Token-Usage-terminal-macOS-arm64.zip"]
    private static let manifestLimit = 64 * 1024

    enum DesktopPackage: CaseIterable {
        case current, legacy

        var appName: String {
            switch self {
            case .current: "All Token Usage.app"
            case .legacy: "CLIs Token Usage.app"
            }
        }

        var assetName: String {
            switch self {
            case .current: "All-Token-Usage-macOS-arm64.zip"
            case .legacy: "Clis-Token-Usage-macOS-arm64.zip"
            }
        }
    }

    struct Asset: Codable, Sendable {
        let name: String
        let size: Int
        let digest: String?
        let state: String
    }

    enum ArchiveSignature: Sendable {
        case manifest(String)
        case sidecar(Asset)
    }

    struct SignedArchive: Sendable {
        let asset: Asset
        let signature: ArchiveSignature
    }

    public enum Installation: String, Sendable { case desktop, terminal }

    public static func check(currentVersion: String = UpdateFeed.version) async throws -> AppUpdate? {
        var request = URLRequest(url: metadataURL, timeoutInterval: 18)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        let (data, response) = try await URLSession.shared.data(for: request, delegate: ReleaseRedirects())
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              http.url?.host == "api.github.com", data.count <= 1_000_000 else {
            throw UsageError.operation("The GitHub release could not be checked.")
        }
        guard var release = try parseRelease(data, currentVersion: currentVersion) else { return nil }
        if let assets = release.githubAssets, let manifest = try manifestAsset(in: assets) {
            let data = try await download(manifest, version: release.version, bounded: true)
            release.githubSignatures = try parseSignatures(data, version: release.version)
        }
        return release
    }

    static func parseRelease(_ data: Data, currentVersion: String) throws -> AppUpdate? {
        struct Release: Decodable {
            let tag_name: String
            let draft: Bool
            let prerelease: Bool
            let body: String?
            let assets: [Asset]
        }
        let release = try JSONDecoder().decode(Release.self, from: data)
        guard !release.draft, !release.prerelease, release.tag_name.hasPrefix("v") else { return nil }
        let version = String(release.tag_name.dropFirst())
        guard let newer = UpdateFeed.isNewer(version, than: currentVersion) else {
            throw UsageError.invalidData("The GitHub release has an invalid version.")
        }
        guard newer else { return nil }
        return AppUpdate(
            version: version, url: releasesURL.appending(path: "tag/\(release.tag_name)"),
            notes: release.body, githubAssets: release.assets
        )
    }

    static func manifestAsset(in assets: [Asset]) throws -> Asset? {
        guard assets.contains(where: { $0.name == "update.json" }) else { return nil }
        guard let manifest = asset(named: "update.json", max: manifestLimit, in: assets) else {
            throw UsageError.invalidData("The GitHub update manifest is incomplete or invalid.")
        }
        return manifest
    }

    static func parseSignatures(_ data: Data, version: String) throws -> [String: String]? {
        guard data.count <= manifestLimit, let manifest = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              manifest["version"] as? String == version, let address = manifest["url"] as? String,
              URL(string: address)?.isHTTPS == true else {
            throw UsageError.invalidData("The update manifest does not match the GitHub release.")
        }
        guard let values = manifest["signatures"] else { return nil }
        guard let signatures = values as? [String: String], signatures.values.allSatisfy({ encoded in
            guard encoded.utf8.count == 88, let decoded = Data(base64Encoded: encoded) else { return false }
            return decoded.count == 64 && decoded.base64EncodedString() == encoded
        }) else {
            throw UsageError.invalidData("The update manifest contains invalid release signatures.")
        }
        return signatures
    }

    public static func installedDesktop(in paths: AppPaths = AppPaths()) -> URL? {
        let locations = [
            URL(filePath: "/Applications", directoryHint: .isDirectory),
            paths.home.appending(path: "Applications", directoryHint: .isDirectory),
        ]
        return DesktopPackage.allCases.flatMap { package in
            locations.map { $0.appending(path: package.appName, directoryHint: .isDirectory) }
        }
            .first { (try? desktopVersion(at: $0)) != nil }
    }

    public static func desktopVersion(at url: URL) throws -> String {
        let values = try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard url.pathExtension == "app", values.isDirectory == true, values.isSymbolicLink != true,
              let info = try PropertyListSerialization.propertyList(
                from: Data(contentsOf: url.appending(path: "Contents/Info.plist")), format: nil
              ) as? [String: Any],
              info["CFBundleIdentifier"] as? String == bundleIdentifier,
              info["CFBundlePackageType"] as? String == "APPL",
              info["CFBundleExecutable"] as? String == "TokenUsage",
              let version = info["CFBundleShortVersionString"] as? String,
              UpdateFeed.isNewer(version, than: version) == false else {
            throw UsageError.invalidData("The application bundle could not be verified.")
        }
        return version
    }

    @MainActor
    public static func installDesktop(
        _ update: AppUpdate, at destination: URL, paths: AppPaths = AppPaths(),
        activate: Bool = true
    ) async throws {
        let original = try desktopVersion(at: destination)
        guard UpdateFeed.isNewer(update.version, than: original) == true else {
            throw UsageError.operation("This update is already installed.")
        }

        guard let (package, archive) = signedDesktopPackage(in: update.githubAssets, signatures: update.githubSignatures) else {
            throw UsageError.invalidData("This release does not include a signed update for this edition.")
        }
        let staging = try await stage(archive, version: update.version, beside: destination)
        var discardStaging = true
        defer { if discardStaging { try? FileManager.default.removeItem(at: staging) } }
        let replacement = staging.appending(path: package.appName, directoryHint: .isDirectory)
        guard try desktopVersion(at: replacement) == update.version else {
            throw UsageError.invalidData("The signed application version does not match the release.")
        }
        try await verifyMachO(replacement.appending(path: "Contents/MacOS/TokenUsage"))
        try await verifyMachO(replacement.appending(path: "Contents/Resources/token-usage"))
        try await runTool("/usr/bin/codesign", ["--verify", "--deep", "--strict", replacement.path])

        let lock = try acquireLock(paths)
        defer { close(lock) }
        guard try desktopVersion(at: destination) == original else {
            throw UsageError.operation("Another process updated the application.")
        }
        let formerInstances = runningInstances(at: destination)
        try exchange(destination, replacement)
        do {
            try await relaunchDesktop(at: destination, replacing: formerInstances, activate: activate)
        } catch {
            do { try exchange(destination, replacement) }
            catch {
                discardStaging = false
                throw UsageError.operation("The previous app could not be restored automatically. It is saved at \(replacement.path).")
            }
            throw UsageError.operation("The new app did not relaunch. The previous version was restored.")
        }
    }

    @MainActor
    public static func migrateLegacyDesktop(
        at destination: URL, paths: AppPaths = AppPaths(), activate: Bool = true
    ) async -> Bool {
        await migrateLegacyDesktop(at: destination, paths: paths) { renamed in
            try await relaunchDesktop(at: renamed, replacing: runningInstances(at: destination), activate: activate)
        }
    }

    @MainActor
    static func migrateLegacyDesktop(
        at destination: URL, paths: AppPaths, launch: (URL) async throws -> Void
    ) async -> Bool {
        guard destination.lastPathComponent == DesktopPackage.legacy.appName,
              (try? desktopVersion(at: destination)) == UpdateFeed.version else { return false }
        let renamed = destination.deletingLastPathComponent()
            .appending(path: DesktopPackage.current.appName, directoryHint: .isDirectory)
        guard let lock = await awaitMigrationLock(paths) else { return false }
        defer { close(lock) }
        guard (try? desktopVersion(at: destination)) == UpdateFeed.version,
              renamex_np(destination.path, renamed.path, UInt32(RENAME_EXCL)) == 0 else { return false }
        do {
            try await launch(renamed)
            return true
        } catch {
            _ = renamex_np(renamed.path, destination.path, UInt32(RENAME_EXCL))
            return false
        }
    }

    @MainActor
    private static func runningInstances(at destination: URL) -> [NSRunningApplication] {
        NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier)
            .filter { $0.bundleURL?.standardizedFileURL.path == destination.standardizedFileURL.path }
    }

    @MainActor
    private static func relaunchDesktop(
        at destination: URL, replacing formerInstances: [NSRunningApplication], activate: Bool
    ) async throws {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        configuration.addsToRecentItems = false
        configuration.activates = activate
        let environment = ProcessInfo.processInfo.environment
        configuration.environment = environment.filter { $0.key == "HOME" || $0.key == "CFFIXED_USER_HOME" }
        let launched = try await NSWorkspace.shared.openApplication(at: destination, configuration: configuration)
        try? await Task.sleep(for: .milliseconds(500))
        let currentProcess = ProcessInfo.processInfo.processIdentifier
        guard !launched.isTerminated, launched.processIdentifier != currentProcess,
              !formerInstances.contains(where: { $0.processIdentifier == launched.processIdentifier }) else {
            throw UsageError.operation("The new application instance did not start.")
        }
        for former in formerInstances where former.processIdentifier != currentProcess { _ = former.terminate() }
        // Refresh this installed bundle after an atomic swap or rename, even if its directory timestamp is unchanged.
        _ = await Task.detached(priority: .utility) { LSRegisterURL(destination as CFURL, true) }.value
    }

    public static func installTerminal(_ update: AppUpdate, paths: AppPaths = AppPaths(), current: URL) async throws {
        let destination = paths.terminalExecutable
        guard current.standardizedFileURL.path == destination.standardizedFileURL.path else {
            throw UsageError.operation("Run the installed command at ~/.local/bin/token-usage to update it.")
        }
        let original = try Data(contentsOf: destination)
        guard let archive = signedTerminalArchive(in: update) else {
            throw UsageError.invalidData("This release does not include a signed update for this edition.")
        }
        let staging = try await stage(archive, version: update.version, beside: destination)
        defer { try? FileManager.default.removeItem(at: staging) }
        let executable = staging.appending(path: "token-usage")
        try await verifyMachO(executable)
        try await runTool("/usr/bin/codesign", ["--verify", "--strict", executable.path])
        let actual = try await ProcessCapture.run(executable, arguments: ["--version"], timeout: 10)
        guard actual.status == 0,
              String(decoding: actual.output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                == "token-usage " + update.version else {
            throw UsageError.invalidData("The signed Terminal version does not match the release.")
        }
        let lock = try acquireLock(paths)
        defer { close(lock) }
        guard try Data(contentsOf: destination) == original else {
            throw UsageError.operation("Another process updated the Terminal command.")
        }
        _ = try TerminalInstaller.install(bundled: executable, paths: paths, replacingExecutable: current)
    }

    static func signedDesktopPackage(in assets: [Asset]?, signatures: [String: String]? = nil) -> (package: DesktopPackage, archive: SignedArchive)? {
        for package in DesktopPackage.allCases {
            if let archive = signedArchive(named: package.assetName, in: assets, signatures: signatures) {
                return (package, archive)
            }
        }
        return nil
    }

    static func signedTerminalArchive(in update: AppUpdate) -> SignedArchive? {
        terminalAssets.lazy.compactMap {
            signedArchive(named: $0, in: update.githubAssets, signatures: update.githubSignatures)
        }.first
    }

    private static func signedArchive(named name: String, in assets: [Asset]?, signatures: [String: String]?) -> SignedArchive? {
        guard let assets, let archive = asset(named: name, max: 100_000_000, in: assets) else { return nil }
        if let embedded = signatures?[name] {
            return SignedArchive(asset: archive, signature: .manifest(embedded))
        }
        return asset(named: name + ".sig", max: 512, in: assets).map { SignedArchive(asset: archive, signature: .sidecar($0)) }
    }

    static func verifySignature(_ payload: Data, using signature: Data, publicKey rawKey: String = signingPublicKey) throws {
        guard let publicKey = Data(base64Encoded: rawKey),
              let signatureText = String(data: signature, encoding: .utf8),
              let decoded = Data(base64Encoded: signatureText.trimmingCharacters(in: .whitespacesAndNewlines)),
              let key = try? Curve25519.Signing.PublicKey(rawRepresentation: publicKey),
              key.isValidSignature(decoded, for: payload) else {
            throw UsageError.invalidData("The release archive signature is invalid.")
        }
    }

    private static func stage(_ archive: SignedArchive, version: String, beside destination: URL) async throws -> URL {
        async let payload = download(archive.asset, version: version)
        let signed: Data
        switch archive.signature {
        case .manifest(let value): signed = Data(value.utf8)
        case .sidecar(let asset): signed = try await download(asset, version: version, bounded: true)
        }
        let contents = try await payload
        try verifySignature(contents, using: signed)

        let staging = destination.deletingLastPathComponent().appending(path: ".clis-update-" + UUID().uuidString)
        let manager = FileManager.default
        try manager.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        do {
            let zip = staging.appending(path: ".payload.zip")
            try contents.write(to: zip, options: .withoutOverwriting)
            try await runTool("/usr/bin/ditto", ["-x", "-k", zip.path, staging.path])
            try manager.removeItem(at: zip)
            return staging
        } catch {
            try? manager.removeItem(at: staging)
            throw error
        }
    }

    private static func asset(named name: String, max: Int, in assets: [Asset]) -> Asset? {
        let matches = assets.filter { $0.name == name && $0.state == "uploaded" }
        guard matches.count == 1, let asset = matches.first, (1...max).contains(asset.size),
              asset.digest?.range(of: #"^sha256:[a-f0-9]{64}$"#, options: .regularExpression) != nil else { return nil }
        return asset
    }

    private static func download(_ asset: Asset, version: String, bounded: Bool = false) async throws -> Data {
        let address = releasesURL.appending(path: "download/v\(version)/\(asset.name)")
        var request = URLRequest(url: address, timeoutInterval: 75)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        let data: Data
        if bounded {
            let (bytes, response) = try await URLSession.shared.bytes(for: request, delegate: ReleaseRedirects())
            defer { bytes.task.cancel() }
            try checkDownloadResponse(response)
            var buffer = Data(capacity: asset.size)
            for try await byte in bytes {
                guard buffer.count < asset.size else { throw UsageError.invalidData("The GitHub release asset exceeds its published size.") }
                buffer.append(byte)
            }
            data = buffer
        } else {
            let (file, response) = try await URLSession.shared.download(for: request, delegate: ReleaseRedirects())
            defer { try? FileManager.default.removeItem(at: file) }
            try checkDownloadResponse(response)
            guard try file.resourceValues(forKeys: [.fileSizeKey]).fileSize == asset.size else {
                throw UsageError.invalidData("The GitHub release asset size does not match.")
            }
            data = try Data(contentsOf: file, options: .mappedIfSafe)
        }
        try verifyDigest(data, asset: asset)
        return data
    }

    private static func checkDownloadResponse(_ response: URLResponse) throws {
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              let actualURL = http.url, ReleaseRedirects.allowed(actualURL) else {
            throw UsageError.operation("The GitHub release asset could not be downloaded.")
        }
    }

    static func verifyDigest(_ data: Data, asset: Asset) throws {
        guard data.count == asset.size else {
            throw UsageError.invalidData("The GitHub release asset size does not match.")
        }
        let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        guard "sha256:" + hash == asset.digest else {
            throw UsageError.invalidData("The GitHub release asset checksum does not match.")
        }
    }

    private static func verifyMachO(_ binary: URL) async throws {
        let values = try binary.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true else {
            throw UsageError.invalidData("The update executable is missing.")
        }
        let result = try await ProcessCapture.run(
            URL(filePath: "/usr/bin/lipo"), arguments: ["-archs", binary.path], timeout: 10
        )
        guard result.status == 0,
              String(decoding: result.output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) == "arm64" else {
            throw UsageError.invalidData("The release executable is not for Apple silicon.")
        }
    }

    private static func runTool(_ executable: String, _ arguments: [String]) async throws {
        let result = try await ProcessCapture.run(URL(filePath: executable), arguments: arguments, timeout: 45)
        guard result.status == 0 else { throw UsageError.operation("The staged update could not be verified or extracted.") }
    }

    private static func exchange(_ installed: URL, _ staged: URL) throws {
        guard renamex_np(installed.path, staged.path, UInt32(RENAME_SWAP)) == 0 else {
            throw UsageError.operation("The installed application could not be replaced.")
        }
    }

    private static func acquireLock(_ paths: AppPaths) throws -> Int32 {
        guard let descriptor = try availableLock(paths) else {
            throw UsageError.operation("Another update is in progress.")
        }
        return descriptor
    }

    private static func awaitMigrationLock(_ paths: AppPaths) async -> Int32? {
        do {
            // The previous updater holds this lock while it waits for the app to start.
            for _ in 0..<12 {
                if let descriptor = try availableLock(paths) { return descriptor }
                try await Task.sleep(for: .milliseconds(250))
            }
        } catch {
            return nil
        }
        return nil
    }

    private static func availableLock(_ paths: AppPaths) throws -> Int32? {
        try FileManager.default.createDirectory(
            at: paths.dataDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
        )
        let descriptor = open(paths.dataDirectory.appending(path: ".update.lock").path,
                              O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
        guard descriptor >= 0 else { throw UsageError.operation("The update lock could not be opened.") }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            let error = errno
            close(descriptor)
            if error == EWOULDBLOCK { return nil }
            throw UsageError.operation("The update lock could not be acquired.")
        }
        return descriptor
    }
}

private final class ReleaseRedirects: NSObject, URLSessionTaskDelegate {
    static func allowed(_ url: URL) -> Bool {
        url.isHTTPS && ["api.github.com", "github.com", "release-assets.githubusercontent.com",
                        "objects.githubusercontent.com"].contains(url.host?.lowercased())
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(request.url.map(Self.allowed) == true ? request : nil)
    }
}
