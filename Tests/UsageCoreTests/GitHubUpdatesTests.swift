import CryptoKit
import Foundation
import Testing
@testable import UsageCore

@Test func githubReleaseRequiresANewerStableVersionAndSignedAssets() throws {
    let archiveName = "Clis-Token-Usage-macOS-arm64.zip"
    let hash = "sha256:" + String(repeating: "a", count: 64)
    let data = Data("""
    {"tag_name":"v1.1.0","draft":false,"prerelease":false,"body":"Release","assets":[
      {"name":"\(archiveName)","size":2048,"digest":"\(hash)","state":"uploaded"},
      {"name":"\(archiveName).sig","size":89,"digest":"\(hash)","state":"uploaded"}
    ]}
    """.utf8)
    let parsed = try GitHubUpdates.parseRelease(data, currentVersion: "1.0.0")
    let release = try #require(parsed)
    #expect(release.version == "1.1.0")
    #expect(release.url.absoluteString == "https://github.com/ReFac/All-Token-Usage/releases/tag/v1.1.0")
    #expect(release.canInstallDesktop)
    #expect(try GitHubUpdates.parseRelease(data, currentVersion: "1.1.0") == nil)
    #expect(try GitHubUpdates.parseRelease(data, currentVersion: "1.10.0") == nil)
    let unsigned = AppUpdate(version: "1.1.0", url: release.url, notes: nil)
    #expect(!unsigned.canInstallDesktop)
}

@Test func desktopUpdaterPrefersTheNewArchiveAndAcceptsACompleteLegacyPair() {
    let current = "All-Token-Usage-macOS-arm64.zip"
    let legacy = "Clis-Token-Usage-macOS-arm64.zip"
    let hash = "sha256:" + String(repeating: "a", count: 64)
    let assets = [legacy, legacy + ".sig", current, current + ".sig"].map {
        GitHubUpdates.Asset(name: $0, size: 89, digest: hash, state: "uploaded")
    }
    #expect(GitHubUpdates.signedDesktopPackage(in: assets)?.package.appName == "All Token Usage.app")
    #expect(GitHubUpdates.signedDesktopPackage(in: assets.filter { $0.name != current + ".sig" })?.package.appName == "CLIs Token Usage.app")
    #expect(GitHubUpdates.signedDesktopPackage(in: assets.filter { $0.name.hasSuffix(".zip") }) == nil)
}

@Test func manifestSignaturesEnableCanonicalPackagesAndCoexistWithOlderSidecars() throws {
    let key = Curve25519.Signing.PrivateKey()
    let archive = Data("signed release archive".utf8)
    let encoded = try key.signature(for: archive).base64EncodedString()
    let digest = "sha256:" + SHA256.hash(data: archive).map { String(format: "%02x", $0) }.joined()
    let desktop = "All-Token-Usage-macOS-arm64.zip"
    let terminal = "All-Token-Usage-terminal-macOS-arm64.zip"
    let previous = "Clis-Token-Usage-terminal-macOS-arm64.zip"
    let url = URL(string: "https://github.com/ReFac/All-Token-Usage/releases/tag/v2.0.0")!
    let data = try JSONSerialization.data(withJSONObject: ["version": "2.0.0", "url": url.absoluteString,
                                                            "signatures": [desktop: encoded, terminal: encoded]])
    let catalog = try #require(try GitHubUpdates.parseSignatures(data, version: "2.0.0"))
    let packages = [desktop, terminal, previous, previous + ".sig"].map {
        GitHubUpdates.Asset(name: $0, size: archive.count, digest: digest, state: "uploaded")
    }
    var update = AppUpdate(version: "2.0.0", url: url, notes: nil, githubAssets: packages, githubSignatures: catalog)
    #expect(update.canInstallDesktop)
    let selected = try #require(GitHubUpdates.signedTerminalArchive(in: update))
    #expect(selected.asset.name == terminal)
    guard case .manifest(let signature) = selected.signature else { Issue.record("Expected the manifest signature"); return }
    try GitHubUpdates.verifyDigest(archive, asset: selected.asset)
    try GitHubUpdates.verifySignature(archive, using: Data(signature.utf8), publicKey: key.publicKey.rawRepresentation.base64EncodedString())
    #expect(throws: UsageError.self) {
        try GitHubUpdates.verifyDigest(Data(repeating: 0, count: archive.count), asset: selected.asset)
    }
    update.githubSignatures = [desktop: encoded]
    let fallback = try #require(GitHubUpdates.signedTerminalArchive(in: update))
    #expect(fallback.asset.name == previous)
    guard case .sidecar(let sidecar) = fallback.signature else { Issue.record("Expected the detached legacy signature"); return }
    #expect(sidecar.name == previous + ".sig")
    update.githubSignatures = nil
    #expect(!update.canInstallDesktop)
    update.githubAssets = [packages[1]]
    #expect(GitHubUpdates.signedTerminalArchive(in: update) == nil)
}

@Test func updateManifestChecksItsSizeDigestVersionAndSignatureEncoding() throws {
    let legacy = Data(#"{"version":"2.0.0","url":"https://example.org"}"#.utf8)
    let sha = "sha256:" + SHA256.hash(data: legacy).map { String(format: "%02x", $0) }.joined()
    func asset(_ size: Int, digest: String? = nil) -> GitHubUpdates.Asset {
        GitHubUpdates.Asset(name: "update.json", size: size, digest: digest ?? sha, state: "uploaded")
    }
    #expect(try GitHubUpdates.parseSignatures(legacy, version: "2.0.0") == nil)
    #expect(try GitHubUpdates.manifestAsset(in: []) == nil)
    let manifest = try #require(try GitHubUpdates.manifestAsset(in: [asset(legacy.count)]))
    try GitHubUpdates.verifyDigest(legacy, asset: manifest)
    #expect(throws: UsageError.self) { try GitHubUpdates.manifestAsset(in: [asset(65_537)]) }
    #expect(throws: UsageError.self) { try GitHubUpdates.manifestAsset(in: [asset(2), asset(2)]) }
    #expect(throws: UsageError.self) { try GitHubUpdates.manifestAsset(in: [asset(legacy.count, digest: "unavailable")]) }
    #expect(throws: UsageError.self) { try GitHubUpdates.verifyDigest(legacy, asset: asset(legacy.count + 1)) }
    #expect(throws: UsageError.self) { try GitHubUpdates.parseSignatures(legacy, version: "2.0.1") }
    #expect(throws: UsageError.self) { try GitHubUpdates.parseSignatures(Data(repeating: 32, count: 65_537), version: "2.0.0") }
    for value: Any in [NSNull(), ["archive.zip": "invalid"]] {
        let data = try JSONSerialization.data(withJSONObject: ["version": "2.0.0", "url": "https://example.org", "signatures": value])
        #expect(throws: UsageError.self) { try GitHubUpdates.parseSignatures(data, version: "2.0.0") }
    }
}

@Test @MainActor func legacyDesktopMigratesWithoutClobberingAnExistingDestination() async throws {
    let paths = try makeMigrationFixture()
    defer { try? FileManager.default.removeItem(at: paths.home) }
    let legacy = paths.home.appending(path: "CLIs Token Usage.app", directoryHint: .isDirectory)
    let renamed = paths.home.appending(path: "All Token Usage.app", directoryHint: .isDirectory)
    let unrelated = paths.home.appending(path: "other", directoryHint: .isDirectory)
    try FileManager.default.createSymbolicLink(at: renamed, withDestinationURL: unrelated)
    let blocked = await GitHubUpdates.migrateLegacyDesktop(at: legacy, paths: paths) { _ in
        Issue.record("An existing destination must stop the migration.")
    }
    #expect(!blocked)
    #expect(try FileManager.default.destinationOfSymbolicLink(atPath: renamed.path) == unrelated.path)
    #expect(try GitHubUpdates.desktopVersion(at: legacy) == UpdateFeed.version)

    try FileManager.default.removeItem(at: renamed)
    let moved = await GitHubUpdates.migrateLegacyDesktop(at: legacy, paths: paths) { bundle in
        #expect(bundle.path == renamed.path)
        let version = try GitHubUpdates.desktopVersion(at: bundle)
        #expect(version == UpdateFeed.version)
    }
    #expect(moved)
    #expect(!FileManager.default.fileExists(atPath: legacy.path))
    #expect(try GitHubUpdates.desktopVersion(at: renamed) == UpdateFeed.version)
}

@Test @MainActor func desktopMigrationRestoresTheLegacyNameIfRelaunchFails() async throws {
    let paths = try makeMigrationFixture()
    defer { try? FileManager.default.removeItem(at: paths.home) }
    let legacy = paths.home.appending(path: "CLIs Token Usage.app", directoryHint: .isDirectory)
    let failed = await GitHubUpdates.migrateLegacyDesktop(at: legacy, paths: paths) { renamed in
        #expect(FileManager.default.fileExists(atPath: renamed.path))
        throw CocoaError(.executableNotLoadable)
    }
    #expect(!failed)
    #expect(try GitHubUpdates.desktopVersion(at: legacy) == UpdateFeed.version)
    #expect(!FileManager.default.fileExists(atPath: paths.home.appending(path: "All Token Usage.app").path))
}

private func makeMigrationFixture() throws -> AppPaths {
    let home = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    let contents = home.appending(path: "CLIs Token Usage.app/Contents", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
    let info = [
        "CFBundleIdentifier": "io.github.clis-token-usage", "CFBundlePackageType": "APPL",
        "CFBundleExecutable": "TokenUsage", "CFBundleShortVersionString": UpdateFeed.version,
    ]
    let plist = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
    try plist.write(to: contents.appending(path: "Info.plist"))
    return AppPaths(home: home, dataDirectory: home.appending(path: "usage", directoryHint: .isDirectory))
}

@Test func updateSignatureRejectsModifiedArchives() throws {
    let signingKey = Curve25519.Signing.PrivateKey()
    let publicKey = signingKey.publicKey.rawRepresentation.base64EncodedString()
    let archive = Data("archive".utf8)
    let signature = try signingKey.signature(for: archive).base64EncodedData()
    try GitHubUpdates.verifySignature(archive, using: signature, publicKey: publicKey)
    #expect(throws: UsageError.self) {
        try GitHubUpdates.verifySignature(Data("altered".utf8), using: signature, publicKey: publicKey)
    }
}

@Test func oldSettingsUseNewEnglishAndUpdateDefaultsWithoutLosingOverrides() throws {
    let original = Data("""
    {"language":"simplifiedChinese","showMenuBar":true,"showDock":true,
     "refreshPricesAutomatically":false,"polling":{},"remoteHosts":[]}
    """.utf8)
    let settings = try JSONDecoder().decode(AppSettings.self, from: original)
    #expect(settings.language == .simplifiedChinese)
    #expect(settings.theme == nil)
    #expect(settings.automaticUpdatesEnabled)
    #expect(AppSettings().language == .english)
}
