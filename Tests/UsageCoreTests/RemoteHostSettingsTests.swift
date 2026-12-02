import Foundation
import Testing
@testable import UsageCore

private func allowance(_ provider: Provider, _ used: Double) -> AccountStatus {
    AccountStatus(provider: provider, executablePath: nil, windows: [
        QuotaWindow(name: "Weekly", usedPercent: used, resetsAt: nil),
    ], checkedAt: nil, message: nil)
}

@Test func antigravityMatchesFreshConsumerIdentityAndHostSwitchesStayIndependent() throws {
    let log = "I1202 09:39:18.173941       1 server_oauth.go:221] applyAuthResult: email=Sample@Example.test, authMethod=consumer, quotaProject="
    let identity = try #require(AccountProbe.antigravityIdentity(in: log))
    #expect(identity == HostAccountIdentity.digest("sample@example.test"))
    #expect(AccountProbe.antigravityIdentity(in: log.replacingOccurrences(of: "consumer", with: "cloud")) == nil)
    #expect(AccountProbe.antigravityIdentity(in: log + "\nI1202] applyAuthResult: email=other@example.test, authMethod=cloud, quotaProject=my-project") == nil)
    var snapshot = UsageSnapshot()
    let server = try RemoteHost(destination: "remote")
    snapshot.settings.remoteHosts = [server]
    let local = AccountStatus(provider: .antigravity, executablePath: nil, windows: allowance(.antigravity, 10).windows,
                              checkedAt: nil, message: nil, hostIdentityKey: identity)
    snapshot.accounts = [local]
    snapshot.remoteHostSettings[server.destination] = RemoteHostSettings(sources: [:], polling: [:], accounts: [
        RemoteAccountReading(status: allowance(.antigravity, 30), identityKey: identity, isSelected: true),
    ], checkedAt: nil)
    let remote = UsageOrigin.remote(server.destination)
    let merged = try #require(QuotaMenuData.trackedGroups(snapshot: snapshot, settings: snapshot.settings, origin: .all).first?.preferred)
    #expect(merged.host == .local)
    #expect(merged.availableHosts == [.local, remote])

    var preferences = snapshot.settings
    preferences.setPreferredHost(remote, for: try #require(merged.identityKey))
    preferences.setCLISwitch(.antigravity, on: remote, quota: false)
    let visible = QuotaMenuData.trackedGroups(snapshot: snapshot, settings: preferences, origin: .all)
    #expect(visible.first?.preferred?.host == .local)
    #expect(UsageSourceExclusions(snapshot: snapshot, settings: preferences).includes(.antigravity, origin: server.destination))

    preferences.setCLISwitch(.antigravity, on: .local, usage: false)
    let persisted = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(preferences))
    #expect(!UsageSourceExclusions(snapshot: snapshot, settings: persisted).includes(.antigravity, origin: nil))
    #expect(persisted.showsCLIQuota(.antigravity, on: .local))
    #expect(persisted.tracksCLIUsage(.antigravity, on: remote))
    #expect(!persisted.showsCLIQuota(.antigravity, on: remote))
}

@Test func sharedAccountKeepsLocalByDefaultAndRestoresPreferredRemoteHost() throws {
    let digest = try #require(HostAccountIdentity.digest(" Name@Example.test "))
    let quotaDigest = try #require(HostAccountIdentity.codexQuotaDigest(digest))
    #expect(digest == HostAccountIdentity.digest("name@example.test"))
    #expect(HostAccountIdentity.digest("Account alias") == nil)
    let local = allowance(.codex, 10)
    let remote = allowance(.codex, 80)
    let server = try RemoteHost(destination: "buildbox")
    var snapshot = UsageSnapshot()
    snapshot.settings.remoteHosts = [server]
    snapshot.accounts = [local]
    snapshot.codexAccounts = [CodexAccountQuota(profileID: nil, label: "Personal", status: local, isSelected: true,
                                              accountFingerprint: digest, authenticated: true)]
    snapshot.remoteHostSettings[server.destination] = RemoteHostSettings(
        sources: [:], polling: [:], accounts: [
            RemoteAccountReading(status: remote, identityKey: quotaDigest, label: "My account", isSelected: true),
        ], checkedAt: nil
    )
    let host = UsageOrigin.remote(server.destination)
    func preferred(_ settings: AppSettings, _ origin: UsageOrigin) throws -> QuotaMenuAccount {
        let groups = QuotaMenuData.groups(snapshot: snapshot, settings: settings, now: Date(), origin: origin)
        #expect(groups.count == 1)
        let group = try #require(groups.first)
        #expect(group.rows.count == 1)
        return try #require(group.preferred)
    }

    let first = try preferred(snapshot.settings, .all)
    #expect(first.host == .local)
    #expect(first.availableHosts == [.local, host])
    #expect(first.status.windows.first?.usedPercent == 10)
    #expect(first.label == nil)
    #expect(try preferred(snapshot.settings, host).status.windows.first?.usedPercent == 80)
    #expect(try preferred(snapshot.settings, .local).availableHosts == [.local])

    snapshot.settings.setPreferredHost(host, for: try #require(first.identityKey))
    snapshot.settings.hostViewOrigins = ["settings": .all, "menuPlans": host]
    let saved = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(snapshot.settings))
    #expect(saved.hostViewOrigin(for: "settings") == .all)
    #expect(saved.hostViewOrigin(for: "menuPlans") == host)
    #expect(saved.hostViewOrigin(for: "unused") == .local)
    let selected = try preferred(saved, .all)
    #expect(selected.host == host)
    #expect(selected.status.windows.first?.usedPercent == 80)
    #expect(selected.availableHosts == [.local, host])
    #expect(selected.codex == nil)
    #expect(snapshot.hostAccounts(for: .all, settings: saved).map(\.host) == [host])
}

@Test func unknownRemoteAccountsAndSourceOptionsRemainSeparatePerHost() throws {
    let a = try RemoteHost(destination: "a")
    let b = try RemoteHost(destination: "b")
    let source = SourceStatus(provider: .cursor, files: 1, failures: 0, events: 1, note: nil, detected: true)
    let windows = allowance(.cursor, 25)
    let sameLabelButNoIdentity = RemoteAccountReading(status: windows, label: "same")
    var snapshot = UsageSnapshot()
    snapshot.settings.remoteHosts = [b, a]
    snapshot.settings.setPollingInterval(3600, kind: .usage, for: .cursor)
    try snapshot.settings.setSource(.cursor, mode: .removed)
    snapshot.remoteHostSettings[a.destination] = RemoteHostSettings(
        sources: ["cursor": HostedSourceReading(status: source, preference: SourcePreference())],
        polling: ["cursor": PollingSettings(usageSeconds: 15, quotaSeconds: nil)], accounts: [sameLabelButNoIdentity], checkedAt: nil
    )
    snapshot.remoteHostSettings[b.destination] = RemoteHostSettings(
        sources: ["cursor": HostedSourceReading(status: source, preference: SourcePreference())],
        polling: ["cursor": PollingSettings(usageSeconds: nil, quotaSeconds: 900)], accounts: [sameLabelButNoIdentity], checkedAt: nil
    )
    #expect(snapshot.isSourceRemoved(.cursor, origin: nil))
    #expect(!snapshot.isSourceRemoved(.cursor, origin: a.destination))
    #expect(snapshot.polling(for: .cursor, on: .local).usageSeconds == 3600)
    #expect(snapshot.polling(for: .cursor, on: .remote(a.destination)).usageSeconds == 15)
    #expect(snapshot.polling(for: .cursor, on: .remote(b.destination)).usageSeconds == nil)
    #expect(snapshot.hostSources(for: .remote(a.destination)).map(\.host) == [.remote("a")])
    #expect(snapshot.hostAccounts(for: .all, settings: snapshot.settings).map(\.host) == [.remote("a"), .remote("b")])
    let enabled = QuotaMenuData.trackedGroups(snapshot: snapshot, settings: snapshot.settings, origin: .all)
    #expect(enabled.first?.rows.map(\.host) == [.remote("b")])

    snapshot.remoteHostSettings[b.destination] = RemoteHostSettings(
        sources: ["cursor": HostedSourceReading(status: source, preference: SourcePreference())],
        polling: [:], accounts: [], checkedAt: nil
    )
    let noDetails = try #require(snapshot.hostAccounts(for: .remote("b"), settings: snapshot.settings).first)
    #expect(noDetails.host == .remote("b"))
    #expect(noDetails.status.windows.isEmpty)
    #expect(noDetails.status.message == "Account details are unavailable on this host.")
}

@Test func swiftReadsThePortableMetadataWireAndHandlesAnOlderCollector() async throws {
    let runner = RemoteCommand(prefix: ["token-usage-agent"])
    let wire = Data("""
        {"sources":{"claude":{"provider":"claude","files":0,"failures":0,"events":0,"detected":true,
        "preference":{"mode":"added"}}},"polling":{"claude":{"usageSeconds":null,"quotaSeconds":300}},
        "accounts":[{"provider":"claude","label":"Signed in","status":{"provider":"claude","windows":[
        {"name":"Five hours","usedPercent":0,"durationMinutes":300,"resetsAt":50}
        ],"checkedAt":20}}],"checkedAt":25}
        """.utf8)
    let answer = await RemoteUsage.fetchMetadata(runner: runner) { command in
        #expect(command == ["token-usage-agent", "metadata", "--refresh"])
        return ProcessCapture.Result(status: 0, output: wire)
    }
    guard case .reading(let parsed) = answer else { Issue.record("Expected metadata."); return }
    #expect(parsed.sources["claude"]?.preference.mode == .added)
    #expect(parsed.polling["claude"]?.usageSeconds == nil)
    #expect(parsed.polling["claude"]?.quotaSeconds == 300)
    #expect(parsed.accounts.first?.status.windows.first?.usedPercent == 0)
    #expect(parsed.accounts.first?.status.checkedAt == Date(timeIntervalSinceReferenceDate: 20))
    #expect(parsed.checkedAt == Date(timeIntervalSinceReferenceDate: 25))

    let older = await RemoteUsage.fetchMetadata(runner: runner) { _ in
        ProcessCapture.Result(status: 2, output: Data())
    }
    guard case .unavailable = older else { Issue.record("Expected an unavailable host status."); return }
}
