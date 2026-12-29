import XCTest
@testable import TokenDeck

final class SwitchTests: XCTestCase {
    private func creds(_ user: String, refresh: String = "refresh", exp: Int = 100) -> CredentialStore.CodexCreds {
        let payload = Data("{\"sub\":\"\(user)\",\"exp\":\(exp)}".utf8).base64EncodedString()
        return .init(accessToken: "h.\(payload).s", accountId: "workspace", userId: user,
                     idToken: "h.\(payload).s", refreshToken: refresh, lastRefresh: "2026-09-21T00:00:00Z")
    }
    private func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        return url
    }
    func testCurrentLoginRefreshAtomicallyReplacesOnlyOlderMatchingFile() throws {
        let home = try directory()
        defer { try? FileManager.default.removeItem(at: home) }
        let file = home.appendingPathComponent("auth.json")
        let switcher = CodexAccountSwitcher(home: home)
        let old = creds("a"), fresh = creds("a", refresh: "new", exp: 200)
        XCTAssertFalse(try switcher.refreshCurrentAccountIfMatching(fresh))
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        try old.cliAuthData().write(to: file)
        let original = CredentialStore.codexAuthFingerprint(at: file)
        XCTAssertTrue(try switcher.refreshCurrentAccountIfMatching(fresh) {
            XCTAssertEqual(try Data(contentsOf: file), try old.cliAuthData())
        })
        let updated = CredentialStore.codexAuthFingerprint(at: file)
        XCTAssertNotEqual(original.inode, updated.inode)
        let attrs = try FileManager.default.attributesOfItem(atPath: file.path)
        XCTAssertEqual((attrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        for target in [fresh, old, creds("b", exp: 300)] {
            XCTAssertFalse(try switcher.refreshCurrentAccountIfMatching(target))
            XCTAssertEqual(CredentialStore.codexAuthFingerprint(at: file), updated)
            XCTAssertEqual(try Data(contentsOf: file), try fresh.cliAuthData())
        }
    }

    func testCurrentLoginRefreshRefusesUnsupportedAuthAndConcurrentChanges() throws {
        let home = try directory()
        defer { try? FileManager.default.removeItem(at: home) }
        let file = home.appendingPathComponent("auth.json"), config = home.appendingPathComponent("config.toml")
        let switcher = CodexAccountSwitcher(home: home)
        let original = try creds("a").cliAuthData(), target = creds("a", exp: 200)
        let external = try creds("b").cliAuthData()
        try original.write(to: file)
        XCTAssertThrowsError(try switcher.refreshCurrentAccountIfMatching(target) { try external.write(to: file, options: .atomic) })
        XCTAssertEqual(try Data(contentsOf: file), external)
        try original.write(to: file)
        XCTAssertThrowsError(try switcher.refreshCurrentAccountIfMatching(target) {
            try Data("cli_auth_credentials_store = \"keyring\"".utf8).write(to: config)
        })
        XCTAssertFalse(try switcher.refreshCurrentAccountIfMatching(target))
        XCTAssertEqual(try Data(contentsOf: file), original)
        try Data().write(to: config)
        var auth = try XCTUnwrap(JSONSerialization.jsonObject(with: original) as? [String: Any])
        auth["OPENAI_API_KEY"] = "synthetic"
        let unsupported = try JSONSerialization.data(withJSONObject: auth)
        try unsupported.write(to: file)
        XCTAssertFalse(try switcher.refreshCurrentAccountIfMatching(target))
        XCTAssertEqual(try Data(contentsOf: file), unsupported)
        try original.write(to: file)
        try Data().write(to: home.appendingPathComponent("requirements.toml"))
        XCTAssertFalse(try switcher.refreshCurrentAccountIfMatching(target))
        XCTAssertEqual(try Data(contentsOf: file), original)
    }

    func testCurrentLoginRefreshNeverReplacesSymlink() throws {
        let home = try directory()
        defer { try? FileManager.default.removeItem(at: home) }
        let file = home.appendingPathComponent("auth.json"), destination = home.appendingPathComponent("other")
        let original = try creds("a").cliAuthData()
        try original.write(to: destination)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: destination)
        XCTAssertFalse(try CodexAccountSwitcher(home: home).refreshCurrentAccountIfMatching(creds("a", exp: 200)))
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: file.path), destination.path)
        XCTAssertEqual(try Data(contentsOf: destination), original)
    }

    func testSwitchDoesNotBackUpStaleCLIOverNewerSavedLogin() throws {
        let home = try directory()
        defer { try? FileManager.default.removeItem(at: home) }
        let file = home.appendingPathComponent("auth.json")
        let old = creds("a"), fresh = creds("a", exp: 200), target = creds("b")
        try old.cliAuthData().write(to: file)
        try CodexAccountSwitcher(home: home).switchAccount(to: target, savedAccountIDs: [old.identity],
            savePrevious: { _ in XCTFail("Must preserve newer saved credentials") },
            loadPrevious: { id in XCTAssertEqual(id, old.identity); return fresh })
        XCTAssertEqual(try Data(contentsOf: file), try target.cliAuthData())
    }

    func testRoundTripSavesLatestRefreshAndRestrictsPermissions() throws {
        let home = try directory()
        defer { try? FileManager.default.removeItem(at: home) }
        let file = home.appendingPathComponent("auth.json")
        let a = creds("a", refresh: "latest"), b = creds("b")
        try a.cliAuthData().write(to: file)
        var saved: [String: CredentialStore.CodexCreds] = [:]
        let switcher = CodexAccountSwitcher(home: home)
        let ids = Set([a.identity, b.identity])
        try switcher.switchAccount(to: b, savedAccountIDs: ids, savePrevious: { saved[$0.identity] = $0 })
        XCTAssertEqual(saved[a.identity]?.refreshToken, "latest")
        guard case .ok(let current) = CredentialStore.codexCreds(at: home) else { return XCTFail() }
        XCTAssertEqual(current.identity, b.identity)
        try switcher.switchAccount(to: XCTUnwrap(saved[a.identity]), savedAccountIDs: ids, savePrevious: { saved[$0.identity] = $0 })
        guard case .ok(let restored) = CredentialStore.codexCreds(at: home) else { return XCTFail() }
        XCTAssertEqual(restored.refreshToken, "latest")
        let attrs = try FileManager.default.attributesOfItem(atPath: file.path)
        XCTAssertEqual((attrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: home.path), ["auth.json"])
    }
    func testMissingHomeIsCreatedAndUnsavedPreviousLoginIsNotBackedUp() throws {
        let directory = try directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let home = directory.appendingPathComponent(".codex")
        let switcher = CodexAccountSwitcher(home: home)
        let a = creds("a"), b = creds("b")
        try switcher.switchAccount(to: a, savedAccountIDs: [a.identity], savePrevious: { _ in XCTFail() })
        guard case .ok(let initial) = CredentialStore.codexCreds(at: home) else { return XCTFail() }
        XCTAssertEqual(initial.identity, a.identity)
        try switcher.switchAccount(to: b, savedAccountIDs: [b.identity], savePrevious: { _ in XCTFail("Removed login persisted") })
        guard case .ok(let current) = CredentialStore.codexCreds(at: home) else { return XCTFail() }
        XCTAssertEqual(current.identity, b.identity)
    }

    func testHelperTrustOnlyCachesSuccessfulValidationOfTheSameFile() throws {
        let home = try directory()
        defer { try? FileManager.default.removeItem(at: home) }
        let file = home.appendingPathComponent("helper")
        let cache = KeychainBridge.HelperTrustCache()
        XCTAssertFalse(cache.check(file) { XCTFail(); return true })
        try Data([1]).write(to: file)
        XCTAssertFalse(cache.check(file) { false })
        XCTAssertTrue(cache.check(file) { true })
        XCTAssertTrue(cache.check(file) { XCTFail("Unexpected revalidation"); return false })
        try Data([2]).write(to: file, options: .atomic)
        XCTAssertFalse(cache.check(file) { false })
        XCTAssertFalse(cache.check(file) {
            try? Data([3]).write(to: file, options: .atomic)
            return true
        })
    }

    func testExternalUpdateAndSaveFailureNeverOverwriteCurrentLogin() throws {
        let home = try directory()
        defer { try? FileManager.default.removeItem(at: home) }
        let file = home.appendingPathComponent("auth.json")
        let original = try creds("a").cliAuthData(), external = try creds("c").cliAuthData()
        try original.write(to: file)
        let switcher = CodexAccountSwitcher(home: home)
        let ids = Set([creds("a").identity, creds("b").identity])
        XCTAssertThrowsError(try switcher.switchAccount(to: creds("b"), savedAccountIDs: ids, savePrevious: { _ in throw CodexAccountSwitcher.SwitchError.writeFailed }))
        XCTAssertEqual(try Data(contentsOf: file), original)
        XCTAssertThrowsError(try switcher.switchAccount(to: creds("b"), savedAccountIDs: ids, savePrevious: { _ in }, beforeCommit: { try external.write(to: file, options: .atomic) }))
        XCTAssertEqual(try Data(contentsOf: file), external)
    }
    @MainActor private final class Harness {
        var current: CredentialStore.CodexCreds?
        var saved: [String: CredentialStore.CodexCreds] = [:]
        var persisted: [AppConfig] = []
        var notifications = 0
        var targetReads = 0
        var savedIDsAtSwitch = Set<String>()
        var failSave = false
        var switchResult: (CredentialStore.CodexCreds) throws -> CredentialStore.CodexCreds? = { $0 }

        func store(_ config: AppConfig) -> UsageStore {
            var dependencies = UsageDependencies()
            dependencies.currentCredentials = { self.current.map(CredentialStore.CodexCredResult.ok) ?? .missingFile }
            dependencies.savedCredentials = { self.targetReads += 1; return self.saved[$0] }
            dependencies.saveCredentials = { self.saved[$0.identity] = $0 }
            dependencies.removeCredentials = { self.saved[$0] = nil }
            dependencies.switchCredentials = { target, ids in
                self.savedIDsAtSwitch = ids
                self.current = try self.switchResult(target)
            }
            dependencies.saveConfig = {
                if self.failSave { throw NSError(domain: "test", code: 1) }
                self.persisted.append($0)
            }
            dependencies.readCache = { _ in nil }
            dependencies.writeCache = { _, _ in }
            dependencies.requestNotificationAuthorization = {}
            dependencies.notify = { _, _ in self.notifications += 1 }
            dependencies.fetch = { _, credentials in
                .success(Usage(windows: [UsageWindow(label: "5 小时", pct: credentials?.userId == "a" ? 95 : 5, resetAt: Date().addingTimeInterval(3600))]))
            }
            return UsageStore(config: config, dependencies: dependencies)
        }
    }

    @MainActor private func config(_ accounts: [CredentialStore.CodexCreds], claude: Bool = false) -> AppConfig {
        var config = AppConfig.default
        config.services = config.services.filter { $0.id == "codex" || (claude && $0.id == "claude") }
        config.codexAccounts = accounts.map { CodexAccount(id: $0.identity, name: $0.userId) }
        config.alerts.enabled = true
        config.alerts.fiveHour.rule = .usageExceedsThresholdOnly
        return config
    }

    @MainActor func testStoreSwitchUpdatesCurrentOrderAndAlerts() async throws {
        let a = creds("a"), target = creds("b")
        let harness = Harness()
        harness.current = a
        harness.saved = [a.identity: a, target.identity: target]
        let store = harness.store(config([a, target]))
        await store.refresh()
        XCTAssertGreaterThan(store.activeAlertCount, 0)
        XCTAssertEqual(harness.notifications, 1)
        let switched = await store.switchCLIAccount(target.identity)
        XCTAssertTrue(switched)
        XCTAssertEqual(store.currentAccountID, target.identity)
        XCTAssertEqual(store.states.first?.id, target.identity)
        XCTAssertEqual(harness.persisted.last?.cardOrder.first, target.identity)
        XCTAssertEqual(store.activeAlertCount, 0)
        XCTAssertEqual(harness.notifications, 1)
        XCTAssertNotNil(store.accountNotice)
        XCTAssertFalse(store.accountNotice!.contains("未保存"))
    }

    @MainActor func testRemovalThenSwitchExcludesCurrentLoginAndLoadsTargetOnlyOnce() async {
        let a = creds("a"), b = creds("b")
        let harness = Harness()
        harness.current = a
        harness.saved = [a.identity: a, b.identity: b]
        let store = harness.store(config([a, b]))
        await store.removeAccount(a.identity)
        let switched = await store.switchCLIAccount(b.identity)
        XCTAssertTrue(switched)
        XCTAssertEqual(harness.savedIDsAtSwitch, [b.identity])
        XCTAssertEqual(harness.targetReads, 1)
    }

    @MainActor func testAccountSynchronizationChecksFingerprintUnlessForced() {
        let a = creds("a"), b = creds("b")
        var dependencies = UsageDependencies()
        var current = a, reads = 0
        var inode: UInt64 = 1
        dependencies.currentCredentials = { reads += 1; return .ok(current) }
        dependencies.readCache = { _ in nil }
        dependencies.saveConfig = { _ in }
        let store = UsageStore(config: config([a, b]), dependencies: dependencies, codexAuthFingerprint: {
            FileFingerprint(exists: true, mtimeSec: 1, mtimeNsec: 0, size: 1, inode: inode)
        })
        XCTAssertEqual(reads, 1)
        current = b
        XCTAssertFalse(store.synchronizeCurrentAccount())
        XCTAssertFalse(store.pollCurrentAccountIfChanged())
        XCTAssertEqual(reads, 1)
        XCTAssertTrue(store.synchronizeCurrentAccount(force: true))
        XCTAssertEqual(store.currentAccountID, b.identity)
        inode += 1
        XCTAssertFalse(store.synchronizeCurrentAccount())
        XCTAssertEqual(reads, 3)
    }

    @MainActor func testSwitchPromotesOverExplicitOrderAndKeepsUnsavedNotice() async throws {
        let a = creds("a"), b = creds("b")
        for failSave in [false, true] {
            let harness = Harness()
            harness.current = a
            harness.saved = [a.identity: a, b.identity: b]
            var cfg = config([a, b], claude: true)
            cfg.cardOrder = ["claude", a.identity, b.identity]
            let store = harness.store(cfg)
            harness.failSave = failSave
            let switched = await store.switchCLIAccount(b.identity)
            XCTAssertTrue(switched)
            XCTAssertEqual(store.currentAccountID, b.identity)
            XCTAssertNil(store.accountError)
            if failSave {
                XCTAssertTrue(harness.persisted.isEmpty)
                XCTAssertEqual(store.states.map(\.id), ["claude", a.identity, b.identity])
                XCTAssertEqual(store.config.services.map(\.id), ["claude", "codex"])
                XCTAssertTrue(store.accountNotice?.contains("已切换") == true)
                XCTAssertTrue(store.accountNotice?.contains("未保存") == true)
            } else {
                XCTAssertEqual(store.states.map(\.id), [b.identity, "claude", a.identity])
                XCTAssertEqual(harness.persisted.last?.services.map(\.id), ["codex", "claude"])
                XCTAssertEqual(harness.persisted.count, 1)
            }
        }
    }

    @MainActor func testFailedOrRedirectedSwitchFollowsReadBackIdentity() async throws {
        let a = creds("a"), b = creds("b"), c = creds("c")
        let harness = Harness()
        harness.current = a
        harness.saved = [a.identity: a, b.identity: b, c.identity: c]
        var cfg = config([a, b, c], claude: true)
        cfg.cardOrder = ["claude", a.identity, b.identity, c.identity]
        let store = harness.store(cfg)
        harness.switchResult = { _ in throw CodexAccountSwitcher.SwitchError.writeFailed }
        let failed = await store.switchCLIAccount(b.identity)
        XCTAssertFalse(failed)
        XCTAssertEqual(store.currentAccountID, a.identity)
        XCTAssertEqual(store.states.map(\.id), ["claude", a.identity, b.identity, c.identity])
        XCTAssertTrue(harness.persisted.isEmpty)
        XCTAssertNotNil(store.accountError)
        // Unreadable credentials after the write: no guessed target, no reorder.
        harness.switchResult = { _ in nil }
        let unreadable = await store.switchCLIAccount(b.identity)
        XCTAssertFalse(unreadable)
        XCTAssertNil(store.currentAccountID)
        XCTAssertTrue(harness.persisted.isEmpty)
        harness.current = a
        store.synchronizeCurrentAccount()
        // An external CLI change to a third account is synchronized and promoted as observed.
        harness.switchResult = { _ in c }
        let redirected = await store.switchCLIAccount(b.identity)
        XCTAssertFalse(redirected)
        XCTAssertEqual(store.currentAccountID, c.identity)
        XCTAssertEqual(store.states.first?.id, c.identity)
        XCTAssertEqual(harness.persisted.last?.cardOrder.first, c.identity)
        XCTAssertNotNil(store.accountError)
    }

    func testLegacyAndUnsupportedStorageRejected() throws {
        let legacy = CredentialStore.CodexCreds(accessToken: "old", accountId: "workspace", userId: "a")
        XCTAssertFalse(legacy.canLoginToCLI)
        XCTAssertThrowsError(try legacy.cliAuthData())
        XCTAssertTrue(CodexAccountSwitcher.supportsFileAuthentication(nil))
        XCTAssertTrue(CodexAccountSwitcher.supportsFileAuthentication(Data("cli_auth_credentials_store = \"file\"".utf8)))
        for value in ["keyring", "auto", "ephemeral"] {
            XCTAssertFalse(CodexAccountSwitcher.supportsFileAuthentication(Data("cli_auth_credentials_store = \"\(value)\"".utf8)))
        }
        XCTAssertFalse(CodexAccountSwitcher.supportsFileAuthentication(Data("forced_chatgpt_workspace_id = \"other\"".utf8)))
    }
}
