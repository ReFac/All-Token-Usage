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
    #expect(release.url.absoluteString == "https://github.com/ReFac/Clis-Token-Usage/releases/tag/v1.1.0")
    #expect(release.canInstallDesktop)
    #expect(try GitHubUpdates.parseRelease(data, currentVersion: "1.1.0") == nil)
    #expect(try GitHubUpdates.parseRelease(data, currentVersion: "1.10.0") == nil)
    let unsigned = AppUpdate(version: "1.1.0", url: release.url, notes: nil)
    #expect(!unsigned.canInstallDesktop)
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
