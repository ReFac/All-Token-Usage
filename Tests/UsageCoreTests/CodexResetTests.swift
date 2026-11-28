import Foundation
import Testing
@testable import UsageCore

@Test func codexQuotaAccountsScopeReadsAndRequireTwoStepResetForSameIdentity() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: "codex-reset-fixture-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let binary = root.appending(path: "bin/codex")
    let manager = FileManager.default
    try manager.createDirectory(at: binary.deletingLastPathComponent(), withIntermediateDirectories: true)
    let script = #"""
        #!/bin/sh
        if [ "$CODEX_HOME" = "$FIXTURE_ROOT/system" ]; then account=default; credits=1; else account=named; credits=3; fi
        if [ -f "$CODEX_HOME/change-fixture-account" ]; then account=changed; fi
        while IFS= read -r line; do
          case "$line" in
            *'"id":1'*) printf '%s\n' '{"id":1,"result":{}}' ;;
            *'"id":2'*) printf '{"id":2,"result":{"accountId":"%s","ordinaryUsageAllowed":true,"rateLimitResetCredits":{"availableCount":%s,"credits":[{"status":"available","grantedAt":1800000000,"expiresAt":1800000900},{"status":"available","expiresAt":null}]},"rateLimits":{"primary":{"usedPercent":30,"windowDurationMins":300}}}}\n' "$account" "$credits" ;;
            *'"id":3'*) printf '{"id":3,"result":{"userId":"test-user","account":{"type":"chatgpt","chatgptAccountId":"%s","email":"fixture-private@example.invalid","planType":"plus"}}}\n' "$account" ;;
            *rateLimitResetCredit*consume*) printf '%s\n' "$line" >> "$FIXTURE_ROOT/consume-received"; printf '%s\n' '{"id":4,"result":{"outcome":"reset"}}' ;;
          esac
        done
        """#
    try Data((script + "\n").utf8).write(to: binary)
    try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
    let paths = AppPaths(home: root, dataDirectory: root.appending(path: "state"))
    let profile = try AccountProfiles.add(.codex, name: "Fixture work", paths: paths)
    try AccountProfiles.select(profile.id, provider: .codex, paths: paths)
    let base = ["PATH": binary.deletingLastPathComponent().path + ":/usr/bin:/bin",
                "CODEX_HOME": root.appending(path: "system").path, "FIXTURE_ROOT": root.path]
    let engine = UsageEngine(paths: paths, environment: base)
    _ = try await engine.updateSettings { try $0.setCodexAccountAlias("Fixture renamed", profileID: profile.id) }
    let snapshot = try await engine.tick(force: true, provider: .codex, fetch: .quota, checkPricing: false)
    #expect(snapshot.codexAccounts.map(\.availableCredits) == [1, 3])
    #expect(snapshot.codexAccounts.map(\.label) == ["f•••@•••", "Fixture renamed"])
    #expect(snapshot.accountTitle(for: .codex, profileID: nil, settings: snapshot.settings, language: .english) == "fixture-private")
    #expect(snapshot.accountTitle(for: .codex, profileID: profile.id, settings: snapshot.settings, language: .english) == "Fixture renamed")
    #expect(snapshot.codexAccounts.map(\.isSelected) == [false, true])
    #expect(snapshot.codexAccounts.last?.nextCreditExpiry?.timeIntervalSince1970 == 1_800_000_900)
    #expect(snapshot.codexAccounts.last?.resetCredits?.last?.expiryReported == true)

    let receipt = root.appending(path: "consume-received")
    let review = try await engine.prepareCodexReset(profileID: profile.id)
    await #expect(throws: UsageError.self) { try await engine.redeemCodexReset(reviewID: review.id) }
    #expect(!manager.fileExists(atPath: receipt.path))
    try await engine.confirmCodexReset(reviewID: review.id)
    let named = try AccountProfiles.environment(for: profile, paths: paths, base: base)
    let changed = URL(filePath: try #require(named["CODEX_HOME"])).appending(path: "change-fixture-account")
    try Data().write(to: changed)
    await #expect(throws: UsageError.self) { try await engine.redeemCodexReset(reviewID: review.id) }
    #expect(!manager.fileExists(atPath: receipt.path))
    try manager.removeItem(at: changed)

    let confirmed = try await engine.prepareCodexReset(profileID: profile.id)
    try await engine.confirmCodexReset(reviewID: confirmed.id)
    #expect(try await engine.redeemCodexReset(reviewID: confirmed.id) == .reset)
    let sent = try String(contentsOf: receipt, encoding: .utf8)
    #expect(sent.contains(confirmed.id.uuidString.lowercased()))
    #expect(!sent.contains("fixture-private"))
}
