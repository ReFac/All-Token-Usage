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
    #expect(GitHubUpdates.signedDesktopPackage(in: assets)?.appName == "All Token Usage.app")
    #expect(GitHubUpdates.signedDesktopPackage(in: assets.filter { $0.name != current + ".sig" })?.appName == "CLIs Token Usage.app")
    #expect(GitHubUpdates.signedDesktopPackage(in: assets.filter { $0.name.hasSuffix(".zip") }) == nil)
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
