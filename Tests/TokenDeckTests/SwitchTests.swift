import XCTest
@testable import TokenDeck

final class SwitchTests: XCTestCase {
    private func creds(_ user: String, refresh: String = "refresh") -> CredentialStore.CodexCreds {
        let payload = Data("{\"sub\":\"\(user)\"}".utf8).base64EncodedString()
        return .init(accessToken: "h.\(payload).s", accountId: "workspace", userId: user,
                     idToken: "h.\(payload).s", refreshToken: refresh, lastRefresh: "2026-09-21T00:00:00Z")
    }
    private func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        return url
    }
    func testRoundTripSavesLatestRefreshAndRestrictsPermissions() throws {
        let home = try directory()
        defer { try? FileManager.default.removeItem(at: home) }
        let file = home.appendingPathComponent("auth.json")
        let a = creds("a", refresh: "latest"), b = creds("b")
        try a.cliAuthData().write(to: file)
        var saved: [String: CredentialStore.CodexCreds] = [:]
        let switcher = CodexAccountSwitcher(home: home)
        try switcher.switchAccount(to: b, savePrevious: { saved[$0.identity] = $0 })
        XCTAssertEqual(saved[a.identity]?.refreshToken, "latest")
        guard case .ok(let current) = CredentialStore.codexCreds(at: home) else { return XCTFail() }
        XCTAssertEqual(current.identity, b.identity)
        try switcher.switchAccount(to: XCTUnwrap(saved[a.identity]), savePrevious: { saved[$0.identity] = $0 })
        guard case .ok(let restored) = CredentialStore.codexCreds(at: home) else { return XCTFail() }
        XCTAssertEqual(restored.refreshToken, "latest")
        let attrs = try FileManager.default.attributesOfItem(atPath: file.path)
        XCTAssertEqual((attrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: home.path), ["auth.json"])
    }
    func testExternalUpdateAndSaveFailureNeverOverwriteCurrentLogin() throws {
        let home = try directory()
        defer { try? FileManager.default.removeItem(at: home) }
        let file = home.appendingPathComponent("auth.json")
        let original = try creds("a").cliAuthData(), external = try creds("c").cliAuthData()
        try original.write(to: file)
        let switcher = CodexAccountSwitcher(home: home)
        XCTAssertThrowsError(try switcher.switchAccount(to: creds("b"), savePrevious: { _ in throw CodexAccountSwitcher.SwitchError.writeFailed }))
        XCTAssertEqual(try Data(contentsOf: file), original)
        XCTAssertThrowsError(try switcher.switchAccount(to: creds("b"), savePrevious: { _ in }, beforeCommit: { try external.write(to: file, options: .atomic) }))
        XCTAssertEqual(try Data(contentsOf: file), external)
    }
    @MainActor private final class Harness {
        var current: CredentialStore.CodexCreds?
        var saved: [String: CredentialStore.CodexCreds] = [:]
        var persisted: [AppConfig] = []
        var notifications = 0
        var failSave = false
        var switchResult: (CredentialStore.CodexCreds) throws -> CredentialStore.CodexCreds? = { $0 }

        func store(_ config: AppConfig) -> UsageStore {
            var dependencies = UsageDependencies()
            dependencies.currentCredentials = { self.current.map(CredentialStore.CodexCredResult.ok) ?? .missingFile }
            dependencies.savedCredentials = { self.saved[$0] }
            dependencies.saveCredentials = { self.saved[$0.identity] = $0 }
            dependencies.removeCredentials = { self.saved[$0] = nil }
            dependencies.switchCredentials = { self.current = try self.switchResult($0) }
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
        XCTAssertTrue(store.switchCLIAccount(target.identity))
        XCTAssertEqual(store.currentAccountID, target.identity)
        XCTAssertEqual(store.states.first?.id, target.identity)
        XCTAssertEqual(harness.persisted.last?.cardOrder.first, target.identity)
        XCTAssertEqual(store.activeAlertCount, 0)
        XCTAssertEqual(harness.notifications, 1)
        XCTAssertNotNil(store.accountNotice)
        XCTAssertFalse(store.accountNotice!.contains("未保存"))
    }

    @MainActor func testSwitchPromotesOverExplicitOrderAndKeepsUnsavedNotice() throws {
        let a = creds("a"), b = creds("b")
        for failSave in [false, true] {
            let harness = Harness()
            harness.current = a
            harness.saved = [a.identity: a, b.identity: b]
            var cfg = config([a, b], claude: true)
            cfg.cardOrder = ["claude", a.identity, b.identity]
            let store = harness.store(cfg)
            harness.failSave = failSave
            XCTAssertTrue(store.switchCLIAccount(b.identity))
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

    @MainActor func testFailedOrRedirectedSwitchFollowsReadBackIdentity() throws {
        let a = creds("a"), b = creds("b"), c = creds("c")
        let harness = Harness()
        harness.current = a
        harness.saved = [a.identity: a, b.identity: b, c.identity: c]
        var cfg = config([a, b, c], claude: true)
        cfg.cardOrder = ["claude", a.identity, b.identity, c.identity]
        let store = harness.store(cfg)
        harness.switchResult = { _ in throw CodexAccountSwitcher.SwitchError.writeFailed }
        XCTAssertFalse(store.switchCLIAccount(b.identity))
        XCTAssertEqual(store.currentAccountID, a.identity)
        XCTAssertEqual(store.states.map(\.id), ["claude", a.identity, b.identity, c.identity])
        XCTAssertTrue(harness.persisted.isEmpty)
        XCTAssertNotNil(store.accountError)
        // Unreadable credentials after the write: no guessed target, no reorder.
        harness.switchResult = { _ in nil }
        XCTAssertFalse(store.switchCLIAccount(b.identity))
        XCTAssertNil(store.currentAccountID)
        XCTAssertTrue(harness.persisted.isEmpty)
        harness.current = a
        store.synchronizeCurrentAccount()
        // An external CLI change to a third account is synchronized and promoted as observed.
        harness.switchResult = { _ in c }
        XCTAssertFalse(store.switchCLIAccount(b.identity))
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
