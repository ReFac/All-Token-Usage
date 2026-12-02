import Foundation
import Testing
@testable import UsageCore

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
    let encoded = Data(repeating: 1, count: 64).base64EncodedString()
    let digest = "sha256:" + String(repeating: "0", count: 64)
    let desktop = "All-Token-Usage-macOS-arm64.zip"
    let terminal = "All-Token-Usage-terminal-macOS-arm64.zip"
    let previous = "Clis-Token-Usage-terminal-macOS-arm64.zip"
    let url = URL(string: "https://github.com/ReFac/All-Token-Usage/releases/tag/v2.0.0")!
    let catalog = [desktop: encoded, terminal: encoded]
    let packages = [desktop, terminal, previous, previous + ".sig"].map {
        GitHubUpdates.Asset(name: $0, size: 42, digest: digest, state: "uploaded")
    }
    var update = AppUpdate(version: "2.0.0", url: url, notes: nil, githubAssets: packages, githubSignatures: catalog)
    #expect(update.canInstallDesktop)
    let selected = try #require(GitHubUpdates.signedTerminalArchive(in: update))
    #expect(selected.asset.name == terminal)
    guard case .manifest(let signature) = selected.signature else { Issue.record("Expected the manifest signature"); return }
    #expect(signature == encoded)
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
