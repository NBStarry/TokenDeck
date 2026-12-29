import XCTest
import SwiftUI
import Security
@testable import TokenDeck

private func credentials(_ number: Int, token: String = "token") -> CredentialStore.CodexCreds {
    .init(accessToken: token, accountId: "workspace", userId: "user-\(number)")
}

private func usage(_ pct: Double) -> Usage {
    Usage(plan: "Plus", windows: [UsageWindow(label: "5 小时", pct: pct,
                                              resetAt: Date(timeIntervalSince1970: 2_000_000_000))])
}

private actor Requests {
    var active = 0
    var maximum = 0
    var calls = 0
    var delay: UInt64 = 0
    var values: [String: Double] = [:]
    var failures = Set<String>()

    func configure(delay: UInt64 = 0, values: [String: Double] = [:], failures: Set<String> = []) {
        self.delay = delay
        self.values = values
        self.failures = failures
    }

    func fetch(_ cfg: ServiceConfig, _ creds: CredentialStore.CodexCreds?) async -> FetchOutcome {
        active += 1
        calls += 1
        maximum = max(maximum, active)
        let value = values[cfg.id] ?? 10
        let failed = failures.contains(cfg.id)
        if delay > 0 { try? await Task.sleep(nanoseconds: delay) }
        active -= 1
        if failed || (cfg.fetcher == .codexWham && creds == nil) { return .failure("登录已过期，请重新登录后添加／更新") }
        return .success(usage(value))
    }
}

@MainActor
private final class Fixture {
    var current: CredentialStore.CodexCreds?
    var saved: [String: CredentialStore.CodexCreds] = [:]
    var cache: [String: UsageCache.Cached] = [:]
    var notifications: [String] = []
    var persisted: AppConfig?
    var saveCount = 0
    var failSave = false
    let requests = Requests()

    func dependencies() -> UsageDependencies {
        var result = UsageDependencies()
        result.currentCredentials = { self.current.map(CredentialStore.CodexCredResult.ok) ?? .missingFile }
        result.savedCredentials = { self.saved[$0] }
        result.saveCredentials = { self.saved[$0.identity] = $0 }
        result.removeCredentials = { self.saved[$0] = nil }
        result.saveConfig = {
            if self.failSave { throw NSError(domain: "test", code: 1) }
            self.saveCount += 1
            self.persisted = $0
        }
        result.readCache = { self.cache[$0] }
        result.writeCache = { self.cache[$1] = .init(usage: $0, ts: Date()) }
        result.requestNotificationAuthorization = {}
        result.notify = { self.notifications.append($0 + $1) }
        let requests = requests
        result.fetch = { await requests.fetch($0, $1) }
        return result
    }

    func config(count: Int, claude: Bool = false) -> AppConfig {
        var config = AppConfig.default
        config.services = config.services.filter { $0.id == "codex" || (claude && $0.id == "claude") }
        config.alerts.fiveHour.rule = .usageExceedsThresholdOnly
        config.alerts.fiveHour.threshold = 60
        config.codexAccounts = (0..<count).map {
            let creds = credentials($0)
            saved[creds.identity] = creds
            return CodexAccount(id: creds.identity, name: "Account \($0)")
        }
        return config
    }
}

final class AccountTests: XCTestCase {
    func testCodexFreshnessAndCandidateOrdering() throws {
        typealias Creds = CredentialStore.CodexCreds
        func token(_ claims: String, _ refresh: String? = nil) -> Creds {
            var result = credentials(0, token: "h.\(Data(claims.utf8).base64EncodedString()).s")
            result.lastRefresh = refresh
            return result
        }
        let early = "2026-09-21T00:00:00Z", late = "2026-09-21T00:00:00.250Z"
        let a = token(#"{"exp":200.5,"iat":10}"#, early)
        let b = token(#"{"exp":200,"iat":20}"#, late)
        XCTAssertEqual(a.accessTokenExpiresAt, Date(timeIntervalSince1970: 200.5))
        XCTAssertEqual(a.accessTokenIssuedAt, Date(timeIntervalSince1970: 10))
        let start = try XCTUnwrap(a.lastRefreshDate)
        XCTAssertEqual(b.lastRefreshDate?.timeIntervalSince(start), 0.25)
        XCTAssertTrue(a.isNewer(than: b))
        XCTAssertFalse(b.isNewer(than: a))
        XCTAssertTrue(token(#"{"exp":200,"iat":21}"#, early).isNewer(than: b))
        XCTAssertTrue(token("{}", late).isNewer(than: a))
        XCTAssertTrue(a.isNewer(than: token("{}", early)))
        XCTAssertTrue(token("{}", late).isNewer(than: credentials(0)))
        XCTAssertFalse(token(#"{"iat":42}"#).isNewer(than: credentials(0)))
        let invalid = token(#"{"exp":true,"iat":"100"}"#, "invalid")
        XCTAssertNil(invalid.accessTokenExpiresAt)
        XCTAssertNil(invalid.accessTokenIssuedAt)
        XCTAssertNil(invalid.lastRefreshDate)
        XCTAssertEqual(Creds.orderedCandidates(current: b, saved: a), [a, b])
        XCTAssertEqual(Creds.orderedCandidates(current: a, saved: b), [a, b])
        XCTAssertEqual(Creds.orderedCandidates(current: invalid, saved: credentials(0)), [invalid, credentials(0)])
        XCTAssertEqual(Creds.orderedCandidates(current: credentials(1), saved: a), [credentials(1)])
        XCTAssertEqual(Creds.orderedCandidates(current: a, saved: a), [a])
        XCTAssertEqual(Creds.orderedCandidates(current: a, saved: nil), [a])
        XCTAssertEqual(Creds.orderedCandidates(current: nil, saved: a), [a])
        XCTAssertTrue(Creds.orderedCandidates(current: nil, saved: nil).isEmpty)
    }

    @MainActor func testCurrentAccountRefreshPrefersNewerAndRetriesOnlyDistinctExpiredTokens() async {
        actor Probe {
            var tokens: [String] = []
            func fetch(_ token: String?, firstError: String?) -> FetchOutcome {
                tokens.append(token ?? "missing")
                if tokens.count == 1, let firstError { return .failure(firstError) }
                return .success(usage(10))
            }
        }
        var old = credentials(0, token: "old"), fresh = credentials(0, token: "fresh")
        old.lastRefresh = "2026-01-01T00:00:00Z"
        fresh.lastRefresh = "2026-01-02T00:00:00Z"
        var sameToken = fresh
        sameToken.refreshToken = "rotated"
        let expired = CodexFetcher.expiredLoginMessage
        for single in [false, true] {
            for (current, saved, error, expected) in [
                (old, fresh, nil, ["fresh"]), (fresh, old, nil, ["fresh"]),
                (old, fresh, expired, ["fresh", "old"]), (fresh, old, expired, ["fresh", "old"]),
                (fresh, sameToken, expired, ["fresh"]), (old, fresh, "网络错误:offline", ["fresh"]),
                (old, fresh, "接口请求失败 (HTTP 500)", ["fresh"]), (old, nil, expired, ["old"])
            ] as [(CredentialStore.CodexCreds, CredentialStore.CodexCreds?, String?, [String])] {
                let fixture = Fixture(), probe = Probe()
                fixture.current = current
                let config = fixture.config(count: saved == nil ? 0 : 1)
                var deps = fixture.dependencies()
                deps.savedCredentials = { _ in XCTFail("Unexpected synchronous read"); return nil }
                deps.fetch = { _, creds in await probe.fetch(creds?.accessToken, firstError: error) }
                let store = UsageStore(config: config, dependencies: deps, asyncSavedCredentials: { id in
                    XCTAssertNotNil(saved, "Unsaved current account must not read Keychain")
                    XCTAssertEqual(id, current.identity)
                    return saved
                }, syncCurrentCredentials: { _ in XCTFail("Passive refresh must not sync CLI"); return false })
                if single { await store.refreshService(current.identity) } else { await store.refresh() }
                let attempts = await probe.tokens
                XCTAssertEqual(attempts, expected)
                XCTAssertEqual(fixture.cache[current.identity] != nil, error == nil || expected.count == 2)
            }
        }
    }

    @MainActor func testSaveSyncsOnlyCompleteCurrentLoginAfterPersistenceAndToleratesSyncFailure() async {
        let fixture = Fixture()
        fixture.current = credentials(0)
        var fresh = credentials(0, token: "new")
        fresh.name = "New name"
        fresh.idToken = "id"
        fresh.refreshToken = "refresh"
        var calls = 0
        let store = UsageStore(config: fixture.config(count: 2), dependencies: fixture.dependencies(),
                               syncCurrentCredentials: { creds in
            calls += 1
            XCTAssertEqual(fixture.saved[creds.identity], creds)
            XCTAssertEqual(fixture.persisted?.codexAccounts.first?.name, creds.name)
            if calls == 1 { throw CodexAccountSwitcher.SwitchError.changed }
            fixture.current = creds
            return true
        })
        fixture.failSave = true
        let failed = await store.saveAccount(fresh)
        XCTAssertFalse(failed)
        XCTAssertEqual(calls, 0)
        fixture.failSave = false
        let saved = await store.saveAccount(fresh, expectedID: fresh.identity)
        XCTAssertTrue(saved)
        XCTAssertNil(store.accountError)
        XCTAssertEqual(fixture.saved[fresh.identity], fresh)
        XCTAssertEqual(calls, 1)
        let synced = await store.saveAccount(fresh)
        XCTAssertTrue(synced)
        XCTAssertEqual(store.accountName(fresh.identity), "New name")
        var other = fresh
        other.userId = "user-1"
        await store.saveAccount(other)
        await store.saveAccount(credentials(0))
        XCTAssertEqual(calls, 2)
    }

    @MainActor func testCreditsStayInOwnAccountCacheAndClearOnSuccess() async throws {
        let fixture = Fixture()
        fixture.current = credentials(0)
        let a = credentials(0).identity
        let b = credentials(1).identity
        fixture.cache[a] = .init(usage: Usage(windows: usage(25).windows, codexCredits: CodexCredits(balance: 111.25, unlimited: false)), ts: Date())
        fixture.cache[b] = .init(usage: Usage(windows: usage(35).windows, codexCredits: CodexCredits(balance: 222.5, unlimited: false)), ts: Date())
        await fixture.requests.configure(failures: [a, b])
        let store = UsageStore(config: fixture.config(count: 2), dependencies: fixture.dependencies())
        await store.refresh()
        for (id, balance) in [(a, 111.25), (b, 222.5)] {
            guard case .stale(let cached, _, _) = store.states.first(where: { $0.id == id })?.status else { return XCTFail("Expected own stale cache") }
            XCTAssertEqual(cached.codexCredits?.balance, balance)
        }
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: relayPayloadJSON(states: store.states, lastUpdated: nil)) as? [String: Any])
        let services = try XCTUnwrap(json["services"] as? [[String: Any]])
        let status = try XCTUnwrap(services[0]["status"] as? [String: Any])
        let payload = try XCTUnwrap(status["usage"] as? [String: Any])
        XCTAssertEqual((payload["codexCredits"] as? [String: Any])?["balance"] as? Double, 111.25)
        await fixture.requests.configure()
        await store.refresh()
        XCTAssertNil(fixture.cache[a]?.usage.codexCredits)
        XCTAssertNil(fixture.cache[b]?.usage.codexCredits)
    }

    @MainActor func testCardOrderPersistsAcrossRefreshIdentityAndConfigReload() async throws {
        let fixture = Fixture()
        fixture.current = credentials(0)
        let config = fixture.config(count: 2, claude: true)
        let store = UsageStore(config: config, dependencies: fixture.dependencies())
        let a = credentials(0).identity
        let b = credentials(1).identity
        XCTAssertEqual(store.states.map(\.id), [a, "claude", b])
        store.moveCard(a, to: b)
        XCTAssertEqual(store.states.map(\.id), ["claude", b, a])
        let encoded = try JSONEncoder().encode(XCTUnwrap(fixture.persisted))
        let restored = try JSONDecoder().decode(AppConfig.self, from: encoded)
        XCTAssertEqual(restored.cardOrder, ["claude", b, a])
        fixture.current = credentials(1)
        store.synchronizeCurrentAccount()
        XCTAssertEqual(store.states.map(\.id), [b, "claude", a])
        XCTAssertEqual(fixture.persisted?.cardOrder, [b, "claude", a])
        XCTAssertEqual(fixture.persisted?.services.map(\.id), ["codex", "claude"])
        await store.refresh()
        XCTAssertEqual(store.states.map(\.id), [b, "claude", a])
        XCTAssertTrue(store.states[0].isCurrentAccount)
        store.moveCard(b, to: a)
        let saves = fixture.saveCount
        fixture.current = credentials(1, token: "renewed")
        XCTAssertTrue(store.synchronizeCurrentAccount())
        await store.refresh()
        store.synchronizeCurrentAccount()
        XCTAssertEqual(store.states.map(\.id), ["claude", a, b])
        XCTAssertEqual(store.config.services.map(\.id), ["claude", "codex"])
        XCTAssertEqual(fixture.saveCount, saves)
        let reloaded = UsageStore(config: restored, dependencies: fixture.dependencies())
        XCTAssertEqual(reloaded.states.map(\.id), ["claude", b, a])
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: relayPayloadJSON(states: store.states, lastUpdated: nil)) as? [String: Any])
        let services = try XCTUnwrap(json["services"] as? [[String: Any]])
        XCTAssertEqual(services.compactMap { ($0["config"] as? [String: Any])?["id"] as? String }, ["claude", a, b])
    }

    @MainActor func testCardOrderMergesMissingDuplicateNewAndDisabledCards() throws {
        let fixture = Fixture()
        var config = fixture.config(count: 2, claude: true)
        let a = credentials(0).identity
        let b = credentials(1).identity
        config.cardOrder = [b, "missing", b, "claude"]
        var duplicate = config
        duplicate.services.append(config.services[0])
        XCTAssertEqual(UsageStore(config: duplicate, dependencies: fixture.dependencies()).states.map(\.id), [b, "claude", a])
        let store = UsageStore(config: config, dependencies: fixture.dependencies())
        XCTAssertEqual(store.states.map(\.id), [b, "claude", a])
        store.setServiceEnabled("claude", enabled: false)
        XCTAssertEqual(store.states.map(\.id), [b, a])
        store.moveCard(a, to: b)
        store.setServiceEnabled("claude", enabled: true)
        XCTAssertEqual(store.states.map(\.id), [a, b, "claude"])
        var renamed = store.config
        renamed.codexAccounts[0].name = "Renamed"
        XCTAssertEqual(UsageStore(config: renamed, dependencies: fixture.dependencies()).states.first?.id, a)
        store.moveService("codex", by: 1)
        XCTAssertEqual(store.config.cardOrder, ["claude", a, b])
        XCTAssertEqual(store.states.map(\.id), ["claude", a, b])
    }

    @MainActor func testEmptyOrderStartupAlignsCurrentCodexWithoutSaving() {
        let fixture = Fixture()
        fixture.current = credentials(0)
        var config = fixture.config(count: 2, claude: true)
        config.services.insert(ServiceConfig(id: "off", title: "Off", accent: "#AAAAAA", enabled: false), at: 1)
        let store = UsageStore(config: config, dependencies: fixture.dependencies())
        XCTAssertEqual(store.states.map(\.id), [credentials(0).identity, "claude", credentials(1).identity])
        XCTAssertEqual(store.config.services.map(\.id), ["codex", "off", "claude"])
        XCTAssertTrue(store.config.cardOrder.isEmpty)
        XCTAssertEqual(fixture.saveCount, 0)
    }

    @MainActor func testReenabledServiceFollowsExistingCardOrder() {
        let fixture = Fixture()
        var config = fixture.config(count: 2, claude: true)
        config.services[0].enabled = false // Claude 的旧槽位在 Codex 前面。
        let a = credentials(0).identity, b = credentials(1).identity
        config.cardOrder = [b, "claude", a]
        let store = UsageStore(config: config, dependencies: fixture.dependencies())
        XCTAssertEqual(store.states.map(\.id), [b, a])
        store.setServiceEnabled("claude", enabled: true)
        XCTAssertEqual(store.states.map(\.id), config.cardOrder)
        XCTAssertEqual(store.config.services.map(\.id), ["codex", "claude"])
        XCTAssertEqual(fixture.persisted?.cardOrder, config.cardOrder)
        XCTAssertEqual(fixture.saveCount, 1)
    }

    @MainActor func testStartupAndDragAlignEnabledSlotsAndBothRelayLists() throws {
        let fixture = Fixture()
        fixture.current = credentials(0)
        let a = credentials(0).identity, b = credentials(1).identity
        var config = fixture.config(count: 2, claude: true)
        let gemini = AppConfig.antigravityDefaultServices(enabled: true)[0]
        config.services.insert(ServiceConfig(id: "off", title: "Off", accent: "#AAAAAA", enabled: false), at: 1)
        config.services.append(gemini)
        config.cardOrder = [b, "claude", a] // 旧配置尚未包含 Gemini。
        var dependencies = fixture.dependencies()
        dependencies.savedCredentials = { _ in XCTFail("Unexpected keychain read"); return nil }
        let store = UsageStore(config: config, dependencies: dependencies)
        XCTAssertEqual(store.config.services.map(\.id), ["codex", "off", "claude", gemini.id])
        XCTAssertEqual(store.states.map(\.id), [b, "claude", a, gemini.id])
        XCTAssertEqual(fixture.saveCount, 0)

        store.moveCard(gemini.id, to: b)
        let cards = [gemini.id, b, "claude", a]
        XCTAssertEqual(store.states.map(\.id), cards)
        XCTAssertEqual(fixture.persisted?.services.map(\.id), [gemini.id, "off", "codex", "claude"])
        XCTAssertEqual(fixture.saveCount, 1)
        let data = try encodeRelayPayloadJSON(states: store.states, lastUpdated: nil, config: store.config)
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let services = try XCTUnwrap(payload["services"] as? [[String: Any]])
        let settings = try XCTUnwrap(payload["config"] as? [String: Any])
        let rows = try XCTUnwrap(settings["services"] as? [[String: Any]])
        XCTAssertEqual(services.compactMap { ($0["config"] as? [String: Any])?["id"] as? String }, cards)
        XCTAssertEqual(rows.compactMap { $0["id"] as? String }, cards + ["off"])
        XCTAssertEqual(rows.last?["enabled"] as? Bool, false)
    }

    @MainActor func testServiceMovesGroupCodexInCardOrderAndSurviveReload() throws {
        let fixture = Fixture()
        fixture.current = credentials(0)
        let a = credentials(0).identity, b = credentials(1).identity, c = credentials(2).identity
        var config = fixture.config(count: 3, claude: true)
        let gemini = AppConfig.antigravityDefaultServices(enabled: true)[0]
        config.services.append(gemini)
        config.cardOrder = [c, gemini.id, b, "claude", a]
        let store = UsageStore(config: config, dependencies: fixture.dependencies())
        store.moveService(gemini.id, by: -1)
        let expected = [gemini.id, c, b, a, "claude"]
        XCTAssertEqual(store.states.map(\.id), expected)
        XCTAssertEqual(fixture.persisted?.cardOrder, expected)
        let data = try JSONEncoder().encode(XCTUnwrap(fixture.persisted))
        let restored = try JSONDecoder().decode(AppConfig.self, from: data)
        let reloaded = UsageStore(config: restored, dependencies: fixture.dependencies())
        XCTAssertEqual(reloaded.states.map(\.id), expected)
        XCTAssertEqual(reloaded.config.services.map(\.id), [gemini.id, "codex", "claude"])
        XCTAssertEqual(fixture.saveCount, 1)
        reloaded.moveService(gemini.id, by: 1)
        XCTAssertEqual(reloaded.states.map(\.id), [c, b, a, gemini.id, "claude"])
        XCTAssertEqual(fixture.persisted?.services.map(\.id), ["codex", gemini.id, "claude"])
    }

    @MainActor func testServiceMoveIncludesUnsavedCurrentAndPreservesDisabledCodexOrder() {
        let fixture = Fixture()
        fixture.current = credentials(2)
        let a = credentials(0).identity, b = credentials(1).identity, current = credentials(2).identity
        let config = fixture.config(count: 2, claude: true)
        let store = UsageStore(config: config, dependencies: fixture.dependencies())
        store.moveService("codex", by: 1)
        XCTAssertEqual(store.config.cardOrder, ["claude", current, a, b])
        store.moveService("codex", by: -1)
        XCTAssertEqual(store.config.cardOrder, [current, a, b, "claude"])
        store.moveCard(b, to: current)
        store.setServiceEnabled("codex", enabled: false)
        store.moveService("claude", by: -1)
        XCTAssertEqual(store.config.cardOrder, ["claude", b, current, a])
        XCTAssertEqual(store.states.map(\.id), ["claude"])
        store.setServiceEnabled("codex", enabled: true)
        XCTAssertEqual(store.states.map(\.id), ["claude", b, current, a])
    }

    @MainActor func testInvalidOrFailedCardMoveDoesNotSaveOrChangeOrder() {
        let fixture = Fixture()
        let store = UsageStore(config: fixture.config(count: 2), dependencies: fixture.dependencies())
        let before = store.states.map(\.id)
        store.moveCard(before[0], to: before[0])
        store.moveCard("external", to: before[1])
        store.moveCard(before[0], by: -1)
        XCTAssertNil(fixture.persisted)
        fixture.failSave = true
        store.moveCard(before[0], to: before[1])
        XCTAssertEqual(store.states.map(\.id), before)
        XCTAssertTrue(store.config.cardOrder.isEmpty)
        XCTAssertNotNil(store.configSaveError)
    }

    func testOldConfigHasNoManualCardOrder() throws {
        let old = Data("{\"refreshSeconds\":300,\"services\":[]}".utf8)
        XCTAssertTrue(try JSONDecoder().decode(AppConfig.self, from: old).cardOrder.isEmpty)
    }

    @MainActor func testStartupAndAccountNamesDoNotReadKeychain() {
        let fixture = Fixture()
        let config = fixture.config(count: 2)
        var dependencies = fixture.dependencies()
        dependencies.savedCredentials = { _ in
            XCTFail("Rendering and startup must not request stored credentials")
            return nil
        }
        let store = UsageStore(config: config, dependencies: dependencies)
        XCTAssertEqual(store.states.count, 2)
        for account in config.codexAccounts { XCTAssertEqual(store.accountName(account.id), account.name) }
        _ = store.synchronizeCurrentAccount()
    }

    @MainActor func testRotatingAPIKeyDiscardsInflightResultAndRefreshes() async throws {
        let fixture = Fixture()
        var config = fixture.config(count: 0)
        config.services = [ServiceConfig(id: "openrouter", title: "OpenRouter", accent: "#A78BFA", category: .apiUsage, fetcher: .openRouter)]
        var dependencies = fixture.dependencies()
        var savedKey = ""
        dependencies.saveAPIKey = { key, id in
            XCTAssertEqual(id, "openrouter")
            savedKey = key
        }
        let store = UsageStore(config: config, dependencies: dependencies)
        await fixture.requests.configure(delay: 80_000_000, values: ["openrouter": 11])
        let first = Task { await store.refreshService("openrouter") }
        while !store.refreshingServiceIDs.contains("openrouter") { await Task.yield() }
        while await fixture.requests.calls == 0 { await Task.yield() }
        XCTAssertTrue(store.configureOpenRouter(" synthetic "))
        XCTAssertEqual(savedKey, "synthetic")
        await fixture.requests.configure(delay: 80_000_000, values: ["openrouter": 22])
        await first.value
        XCTAssertNil(fixture.cache["openrouter"])
        for _ in 0..<100 {
            if fixture.cache["openrouter"] != nil { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(fixture.cache["openrouter"]?.usage.windows.first?.pct, 22)
        XCTAssertEqual(store.config.services.count, 1)
    }

    @MainActor func testSingleRefreshDeduplicatesAndQueuesGlobalRefresh() async throws {
        let fixture = Fixture()
        let store = UsageStore(config: fixture.config(count: 2), dependencies: fixture.dependencies())
        let id = try XCTUnwrap(store.states.first?.id)
        await fixture.requests.configure(delay: 80_000_000)
        let first = Task { await store.refreshService(id) }
        while !store.refreshingServiceIDs.contains(id) { await Task.yield() }
        await store.refreshService(id)
        XCTAssertFalse(store.canRefreshService(id))
        await first.value
        let calls = await fixture.requests.calls
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(fixture.cache.count, 1)
        let second = Task { await store.refreshService(id) }
        while !store.refreshingServiceIDs.contains(id) { await Task.yield() }
        await store.refresh()
        await second.value
        for _ in 0..<100 {
            if await fixture.requests.calls >= 2 + store.states.count, !store.isRefreshing { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let total = await fixture.requests.calls
        XCTAssertEqual(total, 2 + store.states.count)
        XCTAssertTrue(store.refreshingServiceIDs.isEmpty)
    }

    func testOldConfigDefaultsToEmptyAccountList() throws {
        let config = try JSONDecoder().decode(AppConfig.self, from: Data("{}".utf8))
        XCTAssertTrue(config.codexAccounts.isEmpty)
    }

    func testIdentitySeparatesUsersAndSurvivesTokenRotation() {
        XCTAssertNotEqual(credentials(0).identity, credentials(1).identity)
        XCTAssertEqual(credentials(0).identity, credentials(0, token: "rotated").identity)
        XCTAssertFalse(credentials(0).identity.contains("workspace"))
    }

    func testNestedAndFlatCredentialsAndInvalidPayloads() throws {
        let payload = try JSONSerialization.data(withJSONObject: ["https://api.openai.com/auth": ["chatgpt_user_id": "user"]])
        let token = "header." + payload.base64EncodedString().replacingOccurrences(of: "=", with: "") + ".signature"
        for nested in [true, false] {
            let tokens = ["access_token": token, "account_id": "workspace"]
            let object: [String: Any] = nested ? ["tokens": tokens] : tokens
            let result = CredentialStore.parseCodexCredentials(try JSONSerialization.data(withJSONObject: object))
            guard case .ok(let parsed) = result else { return XCTFail("Valid credentials rejected") }
            XCTAssertEqual(parsed.userId, "user")
        }
        for text in ["{}", "{\"access_token\":\"opaque\",\"account_id\":\"shared\"}", "invalid"] {
            if case .ok = CredentialStore.parseCodexCredentials(Data(text.utf8)) { XCTFail("Ambiguous identity accepted") }
        }
    }

    @MainActor func testImportDirectoryAndFilePreservesCurrentLoginAndDeduplicates() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("auth.json")
        let payload = try JSONSerialization.data(withJSONObject: ["sub": "imported-user"])
        let token = "header." + payload.base64EncodedString() + ".signature"
        let data = try JSONSerialization.data(withJSONObject: ["tokens": ["access_token": token, "account_id": "imported-workspace"]])
        try data.write(to: file)
        let imported = CredentialStore.CodexCreds(accessToken: token, accountId: "imported-workspace", userId: "imported-user")
        let fixture = Fixture()
        fixture.current = credentials(0)
        let store = UsageStore(config: fixture.config(count: 1), dependencies: fixture.dependencies())
        await fixture.requests.configure(values: [imported.identity: 99])
        await store.importAccount(from: directory)
        await store.refresh()
        XCTAssertEqual(store.config.codexAccounts.count, 2)
        XCTAssertEqual(store.currentAccountID, credentials(0).identity)
        XCTAssertEqual(store.states.first?.id, credentials(0).identity)
        XCTAssertEqual(store.activeAlertCount, 0)
        XCTAssertTrue(fixture.notifications.isEmpty)
        XCTAssertEqual(fixture.current, credentials(0))
        XCTAssertEqual(fixture.saved[imported.identity], imported)
        XCTAssertNotNil(store.accountNotice)
        XCTAssertNil(store.accountError)
        await store.importAccount(from: file)
        XCTAssertEqual(store.config.codexAccounts.count, 2)
        XCTAssertEqual(store.config.codexAccounts.last?.name, imported.displayName)
        XCTAssertEqual(try Data(contentsOf: file), data)

        fixture.failSave = true
        let rotatedData = try JSONSerialization.data(withJSONObject: ["tokens": ["access_token": token + "-rotated", "account_id": "imported-workspace"]])
        try rotatedData.write(to: file)
        await store.importAccount(from: file)
        XCTAssertEqual(fixture.saved[imported.identity], imported)
        XCTAssertNotNil(store.accountError)
        XCTAssertNil(store.accountNotice)
        XCTAssertEqual(try Data(contentsOf: file), rotatedData)
    }

    @MainActor func testInvalidImportsDoNotPersistAccountsOrCredentials() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let fixture = Fixture()
        let store = UsageStore(config: fixture.config(count: 0), dependencies: fixture.dependencies())
        await store.importAccount(from: directory)
        XCTAssertNotNil(store.accountError)
        for contents in ["not json", "{}", "{\"OPENAI_API_KEY\":\"synthetic\"}"] {
            try Data(contents.utf8).write(to: directory.appendingPathComponent("auth.json"))
            await store.importAccount(from: directory)
            XCTAssertNotNil(store.accountError)
            XCTAssertNil(store.accountNotice)
            XCTAssertTrue(store.config.codexAccounts.isEmpty)
            XCTAssertTrue(fixture.saved.isEmpty)
            XCTAssertNil(fixture.persisted)
        }
    }

    @MainActor func testZeroOneThreeAndTenAccountsAndCurrentFirst() async {
        for count in [0, 1, 3, 10] {
            let fixture = Fixture()
            let config = fixture.config(count: count)
            if count > 0 { fixture.current = credentials(count - 1) }
            let store = UsageStore(config: config, dependencies: fixture.dependencies())
            await store.refresh()
            XCTAssertEqual(store.states.count, max(1, count))
            XCTAssertEqual(Set(store.states.map(\.id)).count, store.states.count)
            if count > 0 {
                XCTAssertEqual(store.states.first?.id, fixture.current?.identity)
                XCTAssertEqual(store.states.filter(\.isCurrentAccount).count, 1)
            }
        }
    }

    @MainActor func testAddDeduplicatesUpdatesAndPersistsMetadataOnly() async throws {
        let fixture = Fixture()
        fixture.current = credentials(0)
        let store = UsageStore(config: fixture.config(count: 0), dependencies: fixture.dependencies())
        await store.addCurrentAccount()
        fixture.current = credentials(0, token: "SECRET-ROTATED")
        await store.addCurrentAccount()
        XCTAssertEqual(store.config.codexAccounts.count, 1)
        XCTAssertEqual(store.config.codexAccounts.first?.name, credentials(0).displayName)
        XCTAssertEqual(fixture.saved[credentials(0).identity]?.accessToken, "SECRET-ROTATED")
        let encoded = String(decoding: try JSONEncoder().encode(store.config), as: UTF8.self)
        XCTAssertFalse(encoded.contains("SECRET-ROTATED"))
        XCTAssertFalse(encoded.contains("workspace"))
        await store.refresh()
    }

    @MainActor func testCurrentAndClaudeAlertsOnlyAndCooldownIsPerAccount() async {
        let fixture = Fixture()
        fixture.current = credentials(0)
        let config = fixture.config(count: 3, claude: true)
        let a = credentials(0).identity, b = credentials(1).identity, c = credentials(2).identity
        await fixture.requests.configure(values: [a: 10, b: 95, c: 95, "claude": 95])
        let store = UsageStore(config: config, dependencies: fixture.dependencies())
        await store.refresh()
        XCTAssertEqual(store.states.first?.id, a)
        XCTAssertEqual(store.activeAlertCardID, a)
        XCTAssertEqual(store.activeAlertCount, 0)
        XCTAssertTrue(fixture.notifications.isEmpty)
        fixture.current = credentials(1)
        store.synchronizeCurrentAccount()
        XCTAssertEqual(store.activeAlertCardID, b)
        XCTAssertEqual(store.activeAlertCount, 1)
        XCTAssertEqual(store.highestActiveSeverity, .critical)
        XCTAssertTrue(fixture.notifications.isEmpty)
        await store.refresh()
        XCTAssertEqual(fixture.notifications.count, 1)
        await store.refresh()
        XCTAssertEqual(fixture.notifications.count, 1)
        store.moveCard("claude", to: b)
        XCTAssertEqual(store.activeAlertCardID, "claude")
        XCTAssertEqual(store.activeAlertCount, 1)
        XCTAssertEqual(fixture.notifications.count, 1)
        await store.refresh()
        XCTAssertEqual(fixture.notifications.count, 2)
        // A non-current Codex card dragged to the top owns the alert.
        store.moveCard(c, to: "claude")
        XCTAssertEqual(store.activeAlertCardID, c)
        XCTAssertFalse(store.states[0].isCurrentAccount)
        XCTAssertEqual(store.activeAlertCount, 1)
        XCTAssertEqual(fixture.notifications.count, 2)
        await store.refresh()
        XCTAssertEqual(fixture.notifications.count, 3)
        XCTAssertTrue(fixture.notifications.last?.contains("Account 2") == true)
        store.moveCard(a, to: c)
        XCTAssertEqual(store.activeAlertCount, 0)
        XCTAssertNil(store.highestActiveSeverity)
        store.setAlertsEnabled(false)
        store.moveCard(b, to: a)
        XCTAssertEqual(store.activeAlertCount, 0)
        XCTAssertEqual(fixture.notifications.count, 3)
    }

    @MainActor func testCachedAndNonFinitePercentNeverNotify() async {
        let fixture = Fixture()
        fixture.current = credentials(0)
        let a = credentials(0).identity, b = credentials(1).identity
        fixture.cache[a] = .init(usage: usage(95), ts: Date())
        fixture.cache[b] = .init(usage: usage(95), ts: Date())
        let store = UsageStore(config: fixture.config(count: 2), dependencies: fixture.dependencies())
        XCTAssertEqual(store.activeAlertCount, 1)
        await fixture.requests.configure(failures: [a, b])
        await store.refresh()
        guard case .stale = store.states.first?.status else { return XCTFail("Expected cached first card") }
        XCTAssertEqual(store.activeAlertCount, 1)
        store.moveCard(b, to: a)
        XCTAssertEqual(store.activeAlertCardID, b)
        XCTAssertTrue(fixture.notifications.isEmpty)
        await fixture.requests.configure(values: [a: .nan, b: .infinity])
        await store.refresh()
        XCTAssertEqual(store.activeAlertCount, 0)
        XCTAssertTrue(fixture.notifications.isEmpty)
    }

    @MainActor func testEmptyCardListPublishesNoAlert() {
        let fixture = Fixture()
        var config = fixture.config(count: 0)
        config.services = []
        let store = UsageStore(config: config, dependencies: fixture.dependencies())
        XCTAssertTrue(store.states.isEmpty)
        XCTAssertNil(store.activeAlertCardID)
        XCTAssertEqual(store.activeAlertCount, 0)
    }

    @MainActor func testIdentityChangePromotesOnceAndKeepsManualOrder() async {
        let fixture = Fixture()
        let a = credentials(0).identity, b = credentials(1).identity, c = credentials(2).identity
        var config = fixture.config(count: 3, claude: true)
        config.cardOrder = ["claude", a, b, c]
        fixture.current = credentials(0)
        let store = UsageStore(config: config, dependencies: fixture.dependencies())
        XCTAssertEqual(store.states.map(\.id), ["claude", a, b, c])
        XCTAssertEqual(fixture.saveCount, 0)
        // Unreadable credentials never guess a target.
        fixture.current = nil
        store.synchronizeCurrentAccount()
        XCTAssertNil(store.currentAccountID)
        XCTAssertEqual(store.states.first?.id, "claude")
        fixture.current = credentials(1)
        store.synchronizeCurrentAccount()
        XCTAssertEqual(store.states.map(\.id), ["claude", a, b, c])
        XCTAssertEqual(fixture.saveCount, 0)
        fixture.current = credentials(2)
        store.synchronizeCurrentAccount()
        XCTAssertEqual(store.currentAccountID, c)
        XCTAssertEqual(store.states.map(\.id), [c, "claude", a, b])
        XCTAssertEqual(fixture.persisted?.cardOrder, [c, "claude", a, b])
        XCTAssertEqual(fixture.saveCount, 1)
        XCTAssertFalse(store.synchronizeCurrentAccount())
        await store.refresh()
        XCTAssertEqual(fixture.saveCount, 1)
    }

    @MainActor func testPromotionSaveFailureKeepsIdentityAndReportsUnsavedOrder() {
        let a = credentials(0).identity, b = credentials(1).identity
        for explicit in [true, false] {
            let fixture = Fixture()
            var config = fixture.config(count: 2, claude: true)
            if explicit { config.cardOrder = ["claude", a, b] }
            fixture.current = credentials(0)
            let store = UsageStore(config: config, dependencies: fixture.dependencies())
            fixture.failSave = true
            fixture.current = credentials(1)
            store.synchronizeCurrentAccount()
            XCTAssertEqual(store.currentAccountID, b)
            XCTAssertTrue(store.states.first(where: { $0.id == b })?.isCurrentAccount == true)
            XCTAssertTrue(store.accountNotice?.contains("未保存") == true)
            XCTAssertNil(fixture.persisted)
            if explicit {
                XCTAssertEqual(store.config.cardOrder, ["claude", a, b])
                XCTAssertEqual(store.states.map(\.id), ["claude", a, b])
            } else {
                XCTAssertTrue(store.config.cardOrder.isEmpty)
                XCTAssertEqual(store.states.first?.id, b)
            }
        }
    }

    @MainActor func testDisabledCodexIsNotEnabledOnIdentityChange() {
        let fixture = Fixture()
        var config = fixture.config(count: 2, claude: true)
        config.services = config.services.map { var s = $0; if s.fetcher == .codexWham { s.enabled = false }; return s }
        fixture.current = credentials(0)
        let store = UsageStore(config: config, dependencies: fixture.dependencies())
        fixture.current = credentials(1)
        store.synchronizeCurrentAccount()
        XCTAssertEqual(store.currentAccountID, credentials(1).identity)
        XCTAssertEqual(store.states.map(\.id), ["claude"])
        XCTAssertFalse(store.config.services.first(where: { $0.fetcher == .codexWham })!.enabled)
        XCTAssertTrue(store.accountNotice?.contains("未展示") == true)
        XCTAssertNil(fixture.persisted)
    }

    @MainActor func testFailureUsesOnlyOwnCacheAndIgnoresLegacyCache() async {
        let fixture = Fixture()
        fixture.current = credentials(1)
        fixture.cache["codex"] = .init(usage: usage(99), ts: Date())
        fixture.cache[credentials(0).identity] = .init(usage: usage(25), ts: Date())
        await fixture.requests.configure(failures: [credentials(0).identity, credentials(1).identity])
        let store = UsageStore(config: fixture.config(count: 2), dependencies: fixture.dependencies())
        await store.refresh()
        guard case .error = store.states.first?.status else { return XCTFail("Used another account's cache") }
        guard case .stale(let cached, _, let error) = store.states.last?.status else { return XCTFail("Lost own cache") }
        XCTAssertEqual(cached.windows.first?.pct, 25)
        XCTAssertTrue(error.contains("重新登录"))
    }

    @MainActor func testConcurrencyBoundAndAllAccountsRefreshed() async {
        let fixture = Fixture()
        let config = fixture.config(count: 10)
        await fixture.requests.configure(delay: 20_000_000)
        let store = UsageStore(config: config, dependencies: fixture.dependencies())
        await store.refresh()
        let maximum = await fixture.requests.maximum
        let calls = await fixture.requests.calls
        XCTAssertEqual(maximum, 4)
        XCTAssertEqual(calls, 10)
        XCTAssertEqual(fixture.cache.count, 10)
    }

    func testCodexRemovalFallbackUsesScopedArgumentsAndKeepsOriginalError() {
        let id = "synthetic account"
        let status = errSecInteractionNotAllowed
        for code: Int32 in [0, 44] {
            var calls = 0
            XCTAssertNoThrow(try CredentialStore.finishCodexRemoval(id, status: status, packaged: true) { url, args, input, timeout in
                calls += 1
                XCTAssertEqual(url.path, "/usr/bin/security")
                XCTAssertEqual(args, ["delete-generic-password", "-s", "app.tokenusagedashboard.codex", "-a", id])
                XCTAssertTrue(input.isEmpty)
                XCTAssertEqual(timeout, 5)
                return .init(terminationStatus: code, output: Data(), timedOut: false)
            })
            XCTAssertEqual(calls, 1)
        }
        let failures: [KeychainBridge.HelperRunResult?] = [
            .init(terminationStatus: 1, output: Data(), timedOut: false),
            .init(terminationStatus: 0, output: Data(), timedOut: true), nil
        ]
        for result in failures {
            XCTAssertThrowsError(try CredentialStore.finishCodexRemoval(id, status: status, packaged: true) { _, _, _, _ in result }) {
                XCTAssertEqual(($0 as NSError).domain, NSOSStatusErrorDomain)
                XCTAssertEqual(($0 as NSError).code, Int(status))
            }
        }
    }

    func testCodexRemovalSkipsUnneededOrUnsafeFallback() {
        func unexpectedRun(_: URL, _: [String], _: Data, _: TimeInterval) -> KeychainBridge.HelperRunResult? {
            XCTFail("Unexpected security invocation")
            return nil
        }
        for status in [errSecSuccess, errSecItemNotFound] {
            XCTAssertNoThrow(try CredentialStore.finishCodexRemoval("id", status: status, packaged: true, run: unexpectedRun))
        }
        for (id, packaged) in [("id", false), ("", true), ("-a", true), ("id\0suffix", true)] {
            XCTAssertThrowsError(try CredentialStore.finishCodexRemoval(id, status: errSecAuthFailed, packaged: packaged, run: unexpectedRun))
        }
    }

    @MainActor func testRemovalCommitsOnceEvenWhenCredentialCleanupFails() async {
        let a = credentials(0).identity, b = credentials(1).identity
        for cleanupFails in [false, true] {
            let fixture = Fixture()
            var config = fixture.config(count: 2, claude: true)
            config.cardOrder = [a, "claude", a, b]
            fixture.cache[a] = .init(usage: usage(95), ts: Date())
            var dependencies = fixture.dependencies()
            dependencies.removeCredentials = { id in
                XCTAssertEqual(id, a)
                XCTAssertEqual(fixture.persisted?.codexAccounts.map(\.id), [b])
                XCTAssertEqual(fixture.persisted?.cardOrder, ["claude", b])
                if cleanupFails { throw NSError(domain: "test", code: 1, userInfo: [NSLocalizedDescriptionKey: "拒绝访问"]) }
                fixture.saved[id] = nil
            }
            let store = UsageStore(config: config, dependencies: dependencies)
            XCTAssertEqual(store.activeAlertCount, 1)
            XCTAssertEqual(store.routingSnapshot?.pools.codex.primary?.serviceId, a)
            await store.removeAccount(a)
            XCTAssertEqual(fixture.saveCount, 1)
            XCTAssertEqual(fixture.persisted?.codexAccounts.map(\.id), [b])
            XCTAssertEqual(fixture.persisted?.cardOrder, ["claude", b])
            XCTAssertEqual(store.config.codexAccounts.map(\.id), [b])
            XCTAssertEqual(store.config.cardOrder, ["claude", b])
            XCTAssertEqual(store.config.services.map(\.id), ["claude", "codex"])
            XCTAssertEqual(store.states.map(\.id), ["claude", b])
            XCTAssertEqual(store.activeAlertCardID, "claude")
            XCTAssertEqual(store.activeAlertCount, 0)
            XCTAssertNil(store.routingSnapshot?.pools.codex.primary)
            XCTAssertEqual(fixture.saved[a] != nil, cleanupFails)
            XCTAssertEqual(store.accountError, cleanupFails ? "账号已移除，但钥匙串旧副本清理失败（拒绝访问）" : nil)
            XCTAssertEqual(store.accountNotice, cleanupFails ? nil : "账号已移除")
        }
    }

    @MainActor func testRemovalPublishesBeforeCleanupAndRejectsConcurrentSave() async {
        let fixture = Fixture()
        let removed = credentials(0), other = credentials(1)
        let config = fixture.config(count: 2)
        var dependencies = fixture.dependencies()
        weak var activeStore: UsageStore?
        dependencies.removeCredentials = { id in
            let store = try XCTUnwrap(activeStore)
            XCTAssertTrue(store.isSwitchingAccount)
            XCTAssertEqual(store.config.codexAccounts.map(\.id), [other.identity])
            let saved = await store.saveAccount(removed)
            XCTAssertFalse(saved)
            store.setRefreshSeconds(600)
            fixture.saved[id] = nil
        }
        let store = UsageStore(config: config, dependencies: dependencies)
        activeStore = store
        await store.removeAccount(removed.identity)
        XCTAssertFalse(store.isSwitchingAccount)
        XCTAssertEqual(store.config.refreshSeconds, 600)
        XCTAssertEqual(fixture.persisted?.codexAccounts.map(\.id), [other.identity])
        let staleLogin = await store.saveAccount(removed, expectedID: removed.identity)
        XCTAssertFalse(staleLogin)
        XCTAssertNil(fixture.saved[removed.identity])
    }

    @MainActor func testRemovalDuringRefreshCannotRestoreAccountOrWriteCache() async {
        let fixture = Fixture()
        let config = fixture.config(count: 3)
        await fixture.requests.configure(delay: 80_000_000)
        let store = UsageStore(config: config, dependencies: fixture.dependencies())
        let task = Task { await store.refresh() }
        while await fixture.requests.calls == 0 { await Task.yield() }
        let id = credentials(1).identity
        await store.removeAccount(id)
        await task.value
        XCTAssertFalse(store.states.contains { $0.id == id })
        XCTAssertNil(fixture.saved[id])
        XCTAssertNil(fixture.cache[id])
    }

    @MainActor func testSwitchDuringRefreshDoesNotLeakOldAlertOrData() async {
        let fixture = Fixture()
        fixture.current = credentials(0)
        await fixture.requests.configure(delay: 40_000_000, values: [credentials(0).identity: 95, credentials(1).identity: 5])
        let store = UsageStore(config: fixture.config(count: 0), dependencies: fixture.dependencies())
        let task = Task { await store.refresh() }
        while await fixture.requests.calls == 0 { await Task.yield() }
        fixture.current = credentials(1)
        await task.value
        XCTAssertEqual(store.states.first?.id, credentials(1).identity)
        XCTAssertEqual(store.activeAlertCount, 0)
        XCTAssertTrue(fixture.notifications.isEmpty)
        XCTAssertNil(fixture.cache[credentials(0).identity])
        XCTAssertEqual(fixture.cache[credentials(1).identity]?.usage.windows.first?.pct, 5)
    }

    @MainActor func testIdentityChangeDuringRefreshPromotesAndKeepsDataPerAccount() async {
        let fixture = Fixture()
        let a = credentials(0).identity, b = credentials(1).identity
        var config = fixture.config(count: 2, claude: true)
        config.cardOrder = ["claude", a, b]
        fixture.current = credentials(0)
        await fixture.requests.configure(delay: 40_000_000, values: [a: 95, b: 5, "claude": 10])
        let store = UsageStore(config: config, dependencies: fixture.dependencies())
        let task = Task { await store.refresh() }
        while await fixture.requests.calls == 0 { await Task.yield() }
        fixture.current = credentials(1)
        await task.value
        XCTAssertEqual(store.states.map(\.id), [b, "claude", a])
        XCTAssertEqual(fixture.persisted?.cardOrder, [b, "claude", a])
        XCTAssertEqual(fixture.saveCount, 1)
        XCTAssertTrue(store.states[0].isCurrentAccount)
        XCTAssertEqual(fixture.cache[a]?.usage.windows.first?.pct, 95)
        XCTAssertEqual(fixture.cache[b]?.usage.windows.first?.pct, 5)
        XCTAssertEqual(store.activeAlertCardID, b)
        XCTAssertEqual(store.activeAlertCount, 0)
        XCTAssertTrue(fixture.notifications.isEmpty)
    }

    @MainActor func testReloginRejectsDifferentIdentityWithoutPersisting() async {
        let fixture = Fixture()
        fixture.current = credentials(0)
        let store = UsageStore(config: fixture.config(count: 1), dependencies: fixture.dependencies())
        let saved = await store.saveAccount(credentials(1), expectedID: credentials(0).identity)
        XCTAssertFalse(saved)
        XCTAssertNil(fixture.persisted)
        XCTAssertNil(fixture.saved[credentials(1).identity])
        XCTAssertEqual(store.currentAccountID, credentials(0).identity)
        XCTAssertNotNil(store.accountError)
    }

    @MainActor func testFailedConfigSavePreservesPublishedConfiguration() async {
        let fixture = Fixture()
        let store = UsageStore(config: fixture.config(count: 1), dependencies: fixture.dependencies())
        fixture.failSave = true
        let saved = await store.saveAccount(credentials(0))
        XCTAssertFalse(saved)
        XCTAssertEqual(store.config.codexAccounts.first?.name, "Account 0")
        XCTAssertNotNil(store.configSaveError)
    }

    @MainActor func testFailedSaveDoesNotEraseOrRetainUnregisteredCredentials() async {
        let fixture = Fixture()
        var config = fixture.config(count: 1)
        config.cardOrder = [credentials(0).identity]
        let store = UsageStore(config: config, dependencies: fixture.dependencies())
        fixture.failSave = true
        await store.removeAccount(credentials(0).identity)
        XCTAssertNotNil(fixture.saved[credentials(0).identity])
        XCTAssertEqual(store.config.codexAccounts.count, 1)
        XCTAssertEqual(store.config.cardOrder, config.cardOrder)
        XCTAssertEqual(store.states.map(\.id), config.cardOrder)
        XCTAssertNil(fixture.persisted)
        XCTAssertNil(store.accountNotice)
        XCTAssertNotNil(store.accountError)
        fixture.current = credentials(1)
        await store.addCurrentAccount()
        XCTAssertNil(fixture.saved[credentials(1).identity])
        XCTAssertEqual(store.config.codexAccounts.count, 1)
    }

    @MainActor func testLogoutClearsCodexAlertAndRemovingCurrentKeepsTransientCard() async {
        let fixture = Fixture()
        fixture.current = credentials(0)
        await fixture.requests.configure(values: [credentials(0).identity: 95])
        let store = UsageStore(config: fixture.config(count: 1), dependencies: fixture.dependencies())
        await store.refresh()
        XCTAssertEqual(store.activeAlertCount, 1)
        await store.removeAccount(credentials(0).identity)
        XCTAssertTrue(store.config.codexAccounts.isEmpty)
        XCTAssertTrue(store.states.first?.isCurrentAccount == true)
        XCTAssertTrue(store.states.first?.config.title.contains("未保存") == true)
        fixture.current = nil
        store.synchronizeCurrentAccount()
        XCTAssertEqual(store.activeAlertCount, 0)
        XCTAssertNil(store.currentAccountID)
    }

    @MainActor func testSmallScreenViewsRenderWithinHeight() async throws {
        _ = NSApplication.shared
        let fixture = Fixture()
        fixture.current = credentials(2)
        let store = UsageStore(config: fixture.config(count: 10), dependencies: fixture.dependencies())
        await store.refresh()
        for settings in [false, true] {
            let view = PopoverRootView(availableHeight: 480, showsRelayPanel: false, initiallyShowingSettings: settings)
                .environmentObject(store)
                .background(Color(white: 0.12))
            let host = NSHostingView(rootView: view)
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 360, height: 480),
                                  styleMask: [.borderless], backing: .buffered, defer: false)
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            XCTAssertEqual(host.fittingSize.width, 360)
            XCTAssertEqual(host.fittingSize.height, 480)
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
            let directory = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
                .appendingPathComponent(".build/multi-account-validation")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try data.write(to: directory.appendingPathComponent(settings ? "settings-preview.png" : "dashboard-preview.png"))
        }
    }

    @MainActor func testRelayKeepsUniqueIDsWithoutCredentials() throws {
        let fixture = Fixture()
        fixture.current = credentials(1)
        let store = UsageStore(config: fixture.config(count: 3), dependencies: fixture.dependencies())
        let data = relayPayloadJSON(states: store.states, lastUpdated: nil)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let services = try XCTUnwrap(json["services"] as? [[String: Any]])
        XCTAssertEqual(services.count, 3)
        XCTAssertEqual(services.first?["isCurrentAccount"] as? Bool, true)
        XCTAssertEqual(services.filter { $0["isCurrentAccount"] as? Bool == true }.count, 1)
        let text = String(decoding: data, as: UTF8.self)
        XCTAssertFalse(text.contains("accessToken"))
        XCTAssertFalse(text.contains("workspace"))
        XCTAssertFalse(text.contains("credentialFile"))
    }
}
