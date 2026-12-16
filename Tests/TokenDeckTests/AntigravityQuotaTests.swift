import XCTest
import Network
@testable import TokenDeck

private final class MockURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        do {
            let (response, data) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

final class AntigravityQuotaTests: XCTestCase {
    private func makeTempDir(_ prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private static let usageJSON = #"""
    {"status":"SUCCESS","command":{"data":{"email":"secret-user@example.invalid","groups":[
      {"name":"Gemini Models","buckets":[
        {"id":"gemini-weekly","window":"weekly","remaining_fraction":0.8307,"reset_time":"2026-12-19T22:32:51Z"},
        {"id":"gemini-5h","window":"5h","remaining_fraction":0.799,"reset_time":"2026-12-15T11:01:02.345Z"}]},
      {"name":"Claude and GPT models","buckets":[
        {"id":"3p-weekly","window":"weekly","remaining_fraction":0.767,"reset_time":"2026-12-17T17:08:39Z"},
        {"id":"3p-5h","window":"5h","remaining_fraction":0.995,"reset_time":null,"token":"private-marker"}]}
    ]}}}
    """#

    private func executable(in directory: URL, body: String) throws -> URL {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("agy")
        try ("#!/bin/sh\n" + body + "\n").write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        return url
    }

    func testOfficialUsageParsesBothPoolsWithoutPIIAndKeepsRelayCompatible() throws {
        let now = try XCTUnwrap(QuotaRouter.parseISO("2026-12-15T07:00:00Z"))
        let result = AntigravityQuotaFetcher.parseSnapshot(data: Data(Self.usageJSON.utf8), now: now)
        guard case .loaded(let snapshot) = result,
              case .success(let gemUsage) = AntigravityQuotaFetcher.outcome(for: "antigravity-gemini", from: result),
              case .success(let claUsage) = AntigravityQuotaFetcher.outcome(for: "antigravity-claude", from: result) else {
            return XCTFail("Expected two usable quota pools")
        }
        XCTAssertEqual(snapshot.observedAt, now)
        XCTAssertEqual(try XCTUnwrap(snapshot.gemini?.weekly?.remainingPercent), 83.07, accuracy: 0.0001)
        XCTAssertNil(gemUsage.plan)
        XCTAssertNil(gemUsage.staleMessage)
        XCTAssertNil(gemUsage.neutralNotice)
        XCTAssertEqual(gemUsage.windows.map(\.kind), [.fiveHour, .weekly])
        XCTAssertEqual(gemUsage.windows.map(\.pct), [20, 17])
        XCTAssertFalse(gemUsage.windows[0].isUnstartedFiveHour)
        XCTAssertEqual(gemUsage.windows[0].resetAt, try XCTUnwrap(QuotaRouter.parseISO("2026-12-15T11:01:02.345Z")))
        XCTAssertEqual(QuotaRouter.formatISO(gemUsage.windows[1].resetAt), "2026-12-19T22:32:51Z")
        XCTAssertNil(claUsage.plan)
        XCTAssertEqual(claUsage.windows.map(\.kind), [.fiveHour, .weekly])
        XCTAssertEqual(claUsage.windows.map(\.pct), [0, 23])
        XCTAssertNil(claUsage.windows[0].resetAt)
        XCTAssertTrue(claUsage.windows[0].isUnstartedFiveHour)
        XCTAssertEqual(QuotaRouter.formatISO(claUsage.windows[1].resetAt), "2026-12-17T17:08:39Z")

        let cfg = AppConfig(refreshSeconds: 300, services: AppConfig.antigravityDefaultServices(enabled: true))
        let states = zip(cfg.services, [gemUsage, claUsage]).map { ServiceRuntime(config: $0, status: .ok($1, fetchedAt: now)) }
        let routing = QuotaRouter.evaluate(antigravity: .init(snapshot: snapshot), codexAccounts: [], currentAccountID: nil, now: now)
        let relayData = try encodeRelayPayloadJSON(states: states, lastUpdated: now, config: cfg, routing: routing)
        let relayStr = String(decoding: relayData, as: UTF8.self)
        XCTAssertFalse(relayStr.contains("example.invalid"))
        XCTAssertFalse(relayStr.contains("secret-user"))
        XCTAssertFalse(relayStr.contains("private-marker"))

        let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: relayData) as? [String: Any])
        let services = try XCTUnwrap(obj["services"] as? [[String: Any]])
        let config = try XCTUnwrap(obj["config"] as? [String: Any])
        let rows = try XCTUnwrap(config["services"] as? [[String: Any]])
        for list in [services.compactMap { $0["config"] as? [String: Any] }, rows] {
            XCTAssertEqual(list.compactMap { $0["fetcher"] as? String }, ["unsupported", "unsupported"])
            XCTAssertEqual(list.compactMap { $0["id"] as? String }, ["antigravity-gemini", "antigravity-claude"])
        }
        for service in cfg.services {
            XCTAssertEqual((makeFetcher(for: service.id) as? AntigravityQuotaFetcher)?.serviceID, service.id)
            XCTAssertEqual((makeFetcher(for: service) as? AntigravityQuotaFetcher)?.serviceID, service.id)
        }
    }

    func testBucketPrecedenceFallbacksClampingAndInvalidNumbers() throws {
        let json = #"""
        {"status":"SUCCESS","command":{"data":{"groups":[
          {"name":"gEMINI Models","buckets":[
            {"window":"weekly","remaining_percent":123},
            {"id":"claude-5h","remaining_fraction":-1},
            {"id":"gemini-5h","remaining_fraction":0.8051,"remaining_percent":2},
            {"id":"gemini-5h","remaining_fraction":true},
            {"id":"gemini-5h","remaining_fraction":"NaN","remaining_percent":"Infinity"},
            {"id":"gemini-5h","remaining_fraction":null},
            {"id":"gemini-monthly","remaining_fraction":0.01}]},
          {"name":"CLAUDE and GPT models","buckets":[
            {"window":"weekly","remaining_percent":42.5,"reset_time":"invalid"}]}
        ]}}}
        """#
        let result = AntigravityQuotaFetcher.parseSnapshot(data: Data(json.utf8))
        guard case .success(let gemini) = AntigravityQuotaFetcher.outcome(for: "antigravity-gemini", from: result),
              case .success(let claude) = AntigravityQuotaFetcher.outcome(for: "antigravity-claude", from: result) else {
            return XCTFail("Valid buckets should survive malformed siblings")
        }
        XCTAssertEqual(gemini.windows.map(\.pct), [19, 0])
        XCTAssertEqual(claude.windows.map(\.pct), [100, 58])
        XCTAssertNil(claude.windows.last?.resetAt)
    }

    func testMalformedAndFailedResponsesNeverReturnRawErrors() {
        for data in ["not json", "{}", #"{"status":"SUCCESS"}"#,
                     #"{"status":"SUCCESS","command":{"data":{"groups":[{"buckets":[{"id":"3p-5h","remaining_fraction":false}]}]}}}"#,
                     Self.usageJSON.replacingOccurrences(of: "SUCCESS", with: "FAILED")] {
            guard case .failure(let message) = AntigravityQuotaFetcher.parseSnapshot(data: Data(data.utf8)) else {
                return XCTFail("Malformed/failed response was treated as a quota")
            }
            XCTAssertFalse(message.contains("private-marker"))
            XCTAssertFalse(message.contains("@"))
        }
        let auth = Data(#"{"status":"ERROR","message":"UNAUTHENTICATED private-marker"}"#.utf8)
        XCTAssertEqual(AntigravityQuotaFetcher.parseSnapshot(data: auth), .failure("Antigravity 未登录，请先运行 agy login"))
        XCTAssertEqual(AntigravityQuotaFetcher.parseSnapshot(data: Data(#"{"status":"SUCCESS"}"#.utf8),
            stderr: Data("run agy login".utf8)), .failure("Antigravity 未登录，请先运行 agy login"))
        XCTAssertEqual(AntigravityQuotaFetcher.parseSnapshot(data: Data(Self.usageJSON.utf8),
            stderr: Data("private-marker".utf8), exitCode: 2), .failure("agy usage 请求失败，请稍后重试"))
    }

    func testExecutableOrderArgumentsPipeDrainAndLoginError() async throws {
        let dir = try makeTempDir("agy-path")
        defer { try? FileManager.default.removeItem(at: dir) }
        let local = try executable(in: dir.appendingPathComponent(".local/bin"), body: """
        echo 'not logged in: private-marker@example.invalid' >&2
        exit 7
        """)
        let path = dir.appendingPathComponent("with spaces")
        let preferred = try executable(in: path, body: """
        [ "$#" = 2 ] && [ "$1" = usage ] && [ "$2" = --json ] || exit 11
        printf '%200000s' ' ' >&2
        printf '%200000s' ' '
        printf '%s' '\(Self.usageJSON)'
        """)
        XCTAssertEqual(AntigravityQuotaFetcher.findExecutable(path: path.path, home: dir), preferred)
        XCTAssertEqual(AntigravityQuotaFetcher.findExecutable(path: "", home: dir), local)
        guard case .loaded = await AntigravityQuotaFetcher.run(executableURL: preferred, timeout: 3) else {
            return XCTFail("Both pipes must drain concurrently")
        }
        let failure = await AntigravityQuotaFetcher.run(executableURL: local)
        XCTAssertEqual(failure, .failure("Antigravity 未登录，请先运行 agy login"))
    }

    func testConcurrentFetchersShareOneProcessAndCacheOnlySuccess() async throws {
        let dir = try makeTempDir("agy-flight")
        defer { try? FileManager.default.removeItem(at: dir) }
        let agy = try executable(in: dir, body: """
        echo run >> "$0.calls"
        /bin/sleep 0.1
        printf '%s' '\(Self.usageJSON)'
        """)
        func calls() throws -> Int {
            try String(contentsOf: agy.appendingPathExtension("calls"), encoding: .utf8).split(separator: "\n").count
        }
        let client = AntigravityQuotaClient { await AntigravityQuotaFetcher.run(executableURL: agy) }
        async let first = AntigravityQuotaFetcher(serviceID: "antigravity-gemini", client: client).fetch()
        async let second = AntigravityQuotaFetcher(serviceID: "antigravity-claude", client: client).fetch()
        guard case .success(let gemini) = await first, case .success(let claude) = await second else {
            return XCTFail("Both concurrent consumers should succeed")
        }
        XCTAssertEqual(gemini.observedAt, claude.observedAt)
        _ = await client.load()
        XCTAssertEqual(try calls(), 1)
        _ = try executable(in: dir, body: "echo run >> \"$0.calls\"; exit 1")
        guard case .failure = await client.load(forceRefresh: true), case .failure = await client.load() else {
            return XCTFail("Failed forced refresh must invalidate cached success and allow retries")
        }
        XCTAssertEqual(try calls(), 3)
    }

    func testExpiredCacheReloadsAndMissingPoolDoesNotFabricateWindows() async {
        actor Sample {
            var calls = 0
            func next() -> AntigravityLoadResult {
                calls += 1
                let payload = #"{"status":"SUCCESS","command":{"data":{"groups":[{"buckets":[{"id":"3p-weekly","remaining_fraction":0}]}]}}}"#
                return AntigravityQuotaFetcher.parseSnapshot(data: Data(payload.utf8))
            }
        }
        let sample = Sample()
        let client = AntigravityQuotaClient(ttl: .zero) { await sample.next() }
        let gemini = await AntigravityQuotaFetcher(serviceID: "antigravity-gemini", client: client).fetch()
        let claude = await AntigravityQuotaFetcher(serviceID: "antigravity-claude", client: client).fetch()
        let calls = await sample.calls
        XCTAssertEqual(calls, 2)
        guard case .success(let empty) = gemini, case .success(let weekly) = claude else { return XCTFail("Missing pool") }
        XCTAssertTrue(empty.windows.isEmpty)
        XCTAssertNotNil(empty.neutralNotice)
        XCTAssertEqual(weekly.windows.map(\.kind), [.weekly])
        XCTAssertEqual(weekly.windows.first?.pct, 100)
    }

    func testTimeoutAndCancellationTerminateTheCLI() async throws {
        let dir = try makeTempDir("agy-stop")
        defer { try? FileManager.default.removeItem(at: dir) }
        let agy = try executable(in: dir, body: "trap '' TERM; /bin/sleep 6; exit 0")
        let started = ContinuousClock.now
        let timeout = await AntigravityQuotaFetcher.run(executableURL: agy, timeout: 0.15)
        XCTAssertEqual(timeout, .failure("agy usage 请求超时，请稍后重试"))
        XCTAssertLessThan(started.duration(to: .now), .seconds(3))

        let cancellable = try executable(in: dir, body: "echo $$ > \"$0.pid\"; exec /bin/sleep 12")
        let client = AntigravityQuotaClient { await AntigravityQuotaFetcher.run(executableURL: cancellable) }
        let task = Task { await client.load() }
        defer { task.cancel() }
        let pidFile = cancellable.appendingPathExtension("pid")
        let deadline = ContinuousClock.now + .seconds(2)
        while !FileManager.default.fileExists(atPath: pidFile.path), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let pid = try XCTUnwrap(Int32(String(contentsOf: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
        task.cancel()
        let result = await task.value
        XCTAssertEqual(result, .cancelled)
        XCTAssertLessThan(started.duration(to: .now), .seconds(5))
        XCTAssertEqual(kill(pid, 0), -1, "CLI must have exited before the last cancelled request returns")
    }

    @MainActor private func offlineDependencies() -> UsageDependencies {
        var deps = UsageDependencies()
        deps.currentCredentials = { .missingFile }
        var cache: [String: UsageCache.Cached] = [:]
        deps.readCache = { cache[$0] }
        deps.writeCache = { cache[$1] = .init(usage: $0, ts: $0.observedAt) }
        deps.saveConfig = { _ in }
        deps.notify = { _, _ in }
        deps.fetch = { _, _ in XCTFail("Antigravity must not use the per-card network fetcher"); return .failure("unused") }
        return deps
    }

    @MainActor func testFullRefreshLoadsOnceForceRefreshUpdatesSiblingAndRoutingAndErrorsRetry() async throws {
        actor Loader {
            var requests: [Bool] = []
            func load(force: Bool, at now: Date) -> AntigravityLoadResult {
                requests.append(force)
                if requests.count == 3 { return .failure("agy usage 请求超时，请稍后重试") }
                let json = requests.count == 1 ? AntigravityQuotaTests.usageJSON : AntigravityQuotaTests.usageJSON
                    .replacingOccurrences(of: "0.8307", with: "0.6756")
                    .replacingOccurrences(of: "0.767", with: "0.42")
                return AntigravityQuotaFetcher.parseSnapshot(data: Data(json.utf8), now: now)
            }
        }
        let loader = Loader()
        let now = try XCTUnwrap(QuotaRouter.parseISO("2026-12-15T07:00:00Z"))
        let cfg = AppConfig(refreshSeconds: 300, services: AppConfig.antigravityDefaultServices(enabled: true))
        let store = UsageStore(config: cfg, dependencies: offlineDependencies(), antigravityLoader: { force in
            await loader.load(force: force, at: now)
        }, now: { now })
        await store.refresh()
        XCTAssertEqual(store.routingSnapshot?.pools.gemini.remWk, 83.1)
        await store.refreshOnPopoverOpen()
        await store.refreshService("antigravity-gemini")
        guard case .ok(let gemini, _) = store.states[0].status, case .ok(let claude, _) = store.states[1].status else {
            return XCTFail("A forced query must update both cards")
        }
        XCTAssertEqual(gemini.windows.last?.pct, 32)
        XCTAssertEqual(claude.windows.last?.pct, 58)
        XCTAssertEqual(store.routingSnapshot?.pools.gemini.remWk, 67.6)
        XCTAssertEqual(store.routingSnapshot?.pools.claude.remWk, 42)
        await store.refreshService("antigravity-claude")
        guard case .stale(let cached, let at, let error) = store.states[1].status else { return XCTFail("Expected stale usage") }
        XCTAssertEqual(cached.windows.last?.pct, 58)
        XCTAssertEqual(at, now)
        XCTAssertEqual(error, "agy usage 请求超时，请稍后重试")
        XCTAssertEqual(store.routingSnapshot?.pools.claude.stale, true)
        await store.refreshOnPopoverOpen()
        let requests = await loader.requests
        XCTAssertEqual(requests, [false, true, true, false])
        XCTAssertEqual(store.routingSnapshot?.pools.claude.stale, false)
        XCTAssertTrue(store.refreshingServiceIDs.isEmpty)
    }

    @MainActor func testCLIDefaultsMigrationAndMissingCLIShowsNeutralNotice() async throws {
        let dir = try makeTempDir("agy-missing")
        defer { try? FileManager.default.removeItem(at: dir) }
        let configURL = dir.appendingPathComponent("config.json")

        let loaded = AppConfigStore.load(configURL: configURL, agyAvailable: false)
        let gem = try XCTUnwrap(loaded.services.first(where: { $0.id == "antigravity-gemini" }))
        let cla = try XCTUnwrap(loaded.services.first(where: { $0.id == "antigravity-claude" }))
        XCTAssertFalse(gem.enabled)
        XCTAssertFalse(cla.enabled)
        XCTAssertEqual(gem.fetcher, .antigravityLocal)
        XCTAssertEqual(cla.fetcher, .antigravityLocal)
        XCTAssertEqual(gem.accent, "#669DF6")
        XCTAssertEqual(cla.accent, "#E88B6B")
        XCTAssertTrue(loaded.display.showRoutingCard)
        XCTAssertFalse(loaded.routingCardCollapsed)

        // 已安装 CLI，旧配置缺少两张卡：补全并保留原有顺序。
        let legacyConfigURL = dir.appendingPathComponent("legacy-config.json")
        let legacyJSON = """
        {"refreshSeconds":180,"services":[{"id":"codex","title":"Codex","enabled":true},{"id":"claude","title":"Claude","enabled":false}]}
        """
        try Data(legacyJSON.utf8).write(to: legacyConfigURL)
        let migrated = AppConfigStore.load(configURL: legacyConfigURL, agyAvailable: true)
        XCTAssertEqual(migrated.services.map(\.id), ["codex", "claude", "phanthy-code", "antigravity-gemini", "antigravity-claude"])
        XCTAssertEqual(migrated.services[0].enabled, true)
        XCTAssertEqual(migrated.services[1].enabled, false)
        XCTAssertEqual(migrated.services[2].enabled, true)
        XCTAssertEqual(migrated.services[3].enabled, true)
        XCTAssertEqual(migrated.services[4].enabled, true)

        // CLI 可用性变化不覆盖既有开关。
        var custom = migrated
        custom.services[3].enabled = false
        custom.display.showRoutingCard = false
        custom.routingCardCollapsed = true
        try AppConfigStore.save(custom, to: legacyConfigURL)
        let reloaded = AppConfigStore.load(configURL: legacyConfigURL, agyAvailable: true)
        XCTAssertFalse(reloaded.services[3].enabled)
        XCTAssertTrue(AppConfigStore.load(configURL: legacyConfigURL, agyAvailable: false).services[4].enabled)
        XCTAssertFalse(reloaded.display.showRoutingCard)
        XCTAssertTrue(reloaded.routingCardCollapsed)

        let missing = await AntigravityQuotaFetcher.run(executableURL: nil)
        XCTAssertEqual(missing, .missingCLI)
        let manualCfg = AppConfig(refreshSeconds: 300, services: AppConfig.antigravityDefaultServices(enabled: true))
        // 自定义依赖未注入 loader 时不能回退到真实 CLI。
        let store = UsageStore(config: manualCfg, dependencies: offlineDependencies())
        await store.refresh()
        await store.refreshService("antigravity-gemini")
        guard case .ok(let usage, _) = store.states.first?.status else {
            return XCTFail("Missing CLI must give a neutral notice")
        }
        XCTAssertTrue(usage.windows.isEmpty)
        XCTAssertEqual(usage.neutralNotice, "未检测到 agy CLI（安装并登录 Antigravity CLI 后自动获取）")
        XCTAssertNil(usage.plan)
    }

    func testCorruptedConfigCreatesBackupAndDoesNotOverwriteOriginal() throws {
        let dir = try makeTempDir("cfg-corrupt")
        defer { try? FileManager.default.removeItem(at: dir) }
        let configURL = dir.appendingPathComponent("config.json")
        let corruptBytes = Data("{ invalid json !!! keep me".utf8)
        try corruptBytes.write(to: configURL)

        let loaded = AppConfigStore.load(configURL: configURL, agyAvailable: false)
        XCTAssertEqual(loaded.refreshSeconds, 300)
        // 原文件不被静默覆写
        XCTAssertEqual(try Data(contentsOf: configURL), corruptBytes)
        // 备份文件 .bak 存在且完整保留原内容
        let bakURL = AppConfigStore.backupURL(for: configURL)
        XCTAssertEqual(try Data(contentsOf: bakURL), corruptBytes)
    }

    func testRelaySanitizesNonFiniteAndLazyCacheEncodesOnDemand() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let dirtyUsage = Usage(
            plan: "Pro",
            windows: [UsageWindow(label: "5 小时", pct: .nan, resetAt: now)],
            balance: BalanceInfo(balance: .infinity, used: -.infinity, currency: "$", requestCount: 1, models: []),
            apiInfo: APIInfo(
                balances: [APIBalance(currency: "USD", total: .nan, toppedUp: .infinity, granted: 0)],
                isAvailable: true,
                models: nil,
                openRouter: OpenRouterInfo(scope: .key, used: .nan, remaining: .infinity, limit: -.infinity, reset: nil)
            )
        )
        let rt = ServiceRuntime(
            config: ServiceConfig(id: "claude", title: "Claude", accent: "#D97757", category: .subscription, fetcher: .claudeOAuth),
            status: .ok(dirtyUsage, fetchedAt: now)
        )

        let data = try encodeRelayPayloadJSON(states: [rt], lastUpdated: now)
        let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(obj["ts"] as? String, "2027-01-15T08:00:00Z")
        let services = try XCTUnwrap(obj["services"] as? [[String: Any]])
        XCTAssertEqual(services.count, 1)

        // 懒序列化：多次 update 且无人拉取时 encodeCount == 0
        let cache = RelaySnapshotCache(initial: .init(states: [rt], lastUpdated: now, routing: nil))
        cache.update(states: [rt], lastUpdated: now.addingTimeInterval(10), routing: nil)
        cache.update(states: [rt], lastUpdated: now.addingTimeInterval(20), routing: nil)
        XCTAssertEqual(cache.encodeCount, 0)

        let first = cache.data()
        XCTAssertNotNil(first)
        XCTAssertEqual(cache.encodeCount, 1)
        // 同版本二次拉取命中缓存，不重编码
        XCTAssertEqual(cache.data(), first)
        XCTAssertEqual(cache.encodeCount, 1)
        // 变更后拉取触发重编码
        cache.update(states: [rt], lastUpdated: now.addingTimeInterval(30), routing: nil)
        XCTAssertNotNil(cache.data())
        XCTAssertEqual(cache.encodeCount, 2)

        // 编码失败返回 nil（触发 RelayServer HTTP 500）
        let failingCache = RelaySnapshotCache(
            initial: .init(states: [], lastUpdated: nil, routing: nil),
            encoder: { _ in throw NSError(domain: "encode", code: 1) }
        )
        XCTAssertNil(failingCache.data())
    }

    @MainActor func testRelayCreatedOnMainActorServesUpdatedSnapshotsOverTCP() async throws {
        let initial = Date(timeIntervalSince1970: 1_800_000_000)
        var service = ServiceRuntime(
            config: ServiceConfig(id: "test", title: "Test", accent: "#669DF6", category: .subscription, fetcher: .antigravityLocal),
            status: .loading
        )
        let cache = RelaySnapshotCache(initial: .init(states: [service], lastUpdated: initial))
        let server = RelayServer(
            settings: RelaySettings(port: 0, secret: "snapshot-test"),
            snapshotProvider: { [weak cache] in cache?.data() }
        )
        server.start()
        defer { server.stop() }

        let deadline = ContinuousClock.now + .seconds(3)
        while server.boundPort == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        let port = try XCTUnwrap(server.boundPort, "RelayServer did not become ready")
        let request = Data("GET /usage HTTP/1.1\r\nHost: localhost\r\nAuthorization: Bearer snapshot-test\r\n\r\n".utf8)
        func assertSnapshot(timestamp: String, kind: String) async throws {
            let response = try await Task.detached {
                try Self.sendTCPChunks(port: port, chunks: [request], delayBetweenChunks: 0)
            }.value
            XCTAssertTrue(response.starts(with: "HTTP/1.1 200 OK\r\n".utf8))
            let separator = try XCTUnwrap(response.range(of: Data("\r\n\r\n".utf8)))
            let json = try JSONSerialization.jsonObject(with: response[separator.upperBound...]) as? [String: Any]
            XCTAssertEqual(json?["ts"] as? String, timestamp)
            let services = try XCTUnwrap(json?["services"] as? [[String: Any]])
            let status = try XCTUnwrap(services.first?["status"] as? [String: Any])
            XCTAssertEqual(status["kind"] as? String, kind)
        }

        try await assertSnapshot(timestamp: "2027-01-15T08:00:00Z", kind: "loading")
        let updated = initial.addingTimeInterval(60)
        service.status = .ok(Usage(), fetchedAt: updated)
        cache.update(states: [service], lastUpdated: updated, routing: nil)
        try await assertSnapshot(timestamp: "2027-01-15T08:01:00Z", kind: "ok")
        XCTAssertEqual(cache.encodeCount, 2)
    }

    func testRelayServerQueryStripHttp500AndFragmentedTCP() throws {
        // 1. 纯路由测试：query 忽略、401、404、nil/空数据返 500
        let okServer = RelayServer(settings: RelaySettings(port: 0, secret: "sec-123")) {
            Data("{\"services\":[]}".utf8)
        }
        let respWithQuery = String(decoding: okServer.route("GET /usage?ts=12345&v=2 HTTP/1.1\r\nAuthorization: Bearer sec-123\r\n\r\n"), as: UTF8.self)
        XCTAssertTrue(respWithQuery.hasPrefix("HTTP/1.1 200 OK\r\n"))

        let respUnauth = String(decoding: okServer.route("GET /usage HTTP/1.1\r\nAuthorization: Bearer wrong\r\n\r\n"), as: UTF8.self)
        XCTAssertTrue(respUnauth.hasPrefix("HTTP/1.1 401 Unauthorized\r\n"))

        let resp404 = String(decoding: okServer.route("GET /other HTTP/1.1\r\nAuthorization: Bearer sec-123\r\n\r\n"), as: UTF8.self)
        XCTAssertTrue(resp404.hasPrefix("HTTP/1.1 404 Not Found\r\n"))

        let failNilServer = RelayServer(settings: RelaySettings(port: 0, secret: "sec-123")) { nil }
        let resp500Nil = String(decoding: failNilServer.route("GET /usage HTTP/1.1\r\nAuthorization: Bearer sec-123\r\n\r\n"), as: UTF8.self)
        XCTAssertTrue(resp500Nil.hasPrefix("HTTP/1.1 500 Internal Server Error\r\n"))

        let failEmptyServer = RelayServer(settings: RelaySettings(port: 0, secret: "sec-123")) { Data() }
        let resp500Empty = String(decoding: failEmptyServer.route("GET /usage HTTP/1.1\r\nAuthorization: Bearer sec-123\r\n\r\n"), as: UTF8.self)
        XCTAssertTrue(resp500Empty.hasPrefix("HTTP/1.1 500 Internal Server Error\r\n"))

        // 2. 真实 TCP 分片读取测试（分 3 个片段到达，直至 \r\n\r\n）
        let server = RelayServer(
            settings: RelaySettings(port: 0, secret: "frag-secret"),
            maxRequestBytes: 4096,
            requestTimeout: 0.4
        ) {
            Data("{\"ok\":true,\"services\":[]}".utf8)
        }
        server.start()
        defer { server.stop() }

        let deadline = Date().addingTimeInterval(3.0)
        while server.boundPort == nil && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.02)
        }
        let port = try XCTUnwrap(server.boundPort, "RelayServer did not become ready")

        // 分片正常请求
        let fragResponse = try Self.sendTCPChunks(
            port: port,
            chunks: [
                Data("GET /usage?foo=bar ".utf8),
                Data("HTTP/1.1\r\nHost: localhost\r\nAuthorization: Bearer ".utf8),
                Data("frag-secret\r\n\r\n".utf8),
            ],
            delayBetweenChunks: 0.03
        )
        let fragText = String(decoding: fragResponse, as: UTF8.self)
        XCTAssertTrue(fragText.hasPrefix("HTTP/1.1 200 OK\r\n"), "Got: \(fragText)")
        XCTAssertTrue(fragText.contains("{\"ok\":true,\"services\":[]}"))

        // 超长头部（> maxRequestBytes）返 413
        let oversized = Data(("GET /usage HTTP/1.1\r\nX-Pad: " + String(repeating: "a", count: 5000) + "\r\n\r\n").utf8)
        let overResp = String(decoding: try Self.sendTCPChunks(port: port, chunks: [oversized], delayBetweenChunks: 0), as: UTF8.self)
        XCTAssertTrue(overResp.hasPrefix("HTTP/1.1 413 Payload Too Large\r\n"), "Got: \(overResp)")

        // 未发送 \r\n\r\n 触发超时返 408
        let timeoutResp = String(decoding: try Self.sendTCPChunks(port: port, chunks: [Data("GET /usage HTTP/1.1\r\n".utf8)], delayBetweenChunks: 0), as: UTF8.self)
        XCTAssertTrue(timeoutResp.hasPrefix("HTTP/1.1 408 Request Timeout\r\n"), "Got: \(timeoutResp)")
    }

    private static func sendTCPChunks(port: UInt16, chunks: [Data], delayBetweenChunks: TimeInterval) throws -> Data {
        let queue = DispatchQueue(label: "test.tcp.client")
        let conn = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
        let readySem = DispatchSemaphore(value: 0)
        let doneSem = DispatchSemaphore(value: 0)
        final class Box: @unchecked Sendable {
            var data = Data()
            var ready = false
        }
        let box = Box()

        conn.stateUpdateHandler = { state in
            if case .ready = state, !box.ready {
                box.ready = true
                readySem.signal()
            }
        }
        conn.start(queue: queue)
        guard readySem.wait(timeout: .now() + 2.0) == .success else {
            conn.cancel()
            throw NSError(domain: "TCPTest", code: 1)
        }

        for (i, chunk) in chunks.enumerated() {
            let sent = DispatchSemaphore(value: 0)
            conn.send(content: chunk, completion: .contentProcessed { _ in sent.signal() })
            _ = sent.wait(timeout: .now() + 1.0)
            if i + 1 < chunks.count && delayBetweenChunks > 0 {
                Thread.sleep(forTimeInterval: delayBetweenChunks)
            }
        }

        @Sendable func readLoop() {
            conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, isComplete, error in
                if let data { box.data.append(data) }
                if isComplete || error != nil {
                    doneSem.signal()
                } else {
                    readLoop()
                }
            }
        }
        readLoop()

        guard doneSem.wait(timeout: .now() + 3.0) == .success else {
            conn.cancel()
            throw NSError(domain: "TCPTest", code: 2)
        }
        conn.cancel()
        return box.data
    }

    func testRelayConfigStoreAtomic0600AndUsageCachePathSafety() throws {
        let dir = try makeTempDir("relay-cfg")
        defer { try? FileManager.default.removeItem(at: dir) }

        let relayURL = dir.appendingPathComponent("relay.json")
        let settings = RelayConfigStore.loadOrCreate(at: relayURL)
        XCTAssertEqual(settings.port, 8787)
        XCTAssertFalse(settings.secret.isEmpty)
        let attrs = try FileManager.default.attributesOfItem(atPath: relayURL.path)
        XCTAssertEqual((attrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        // 二次加载保持同一 secret
        XCTAssertEqual(RelayConfigStore.loadOrCreate(at: relayURL), settings)

        // UsageCache 目录隔离、路径穿越拦截、NaN 清洗与 0o600 权限
        let cacheDir = dir.appendingPathComponent("cache", isDirectory: true)
        UsageCache.write(Usage(plan: "Pro", windows: [UsageWindow(label: "5 小时", pct: .nan, resetAt: nil)]),
                         service: "../escape", directory: cacheDir)
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent("escape.json").path))

        UsageCache.write(Usage(plan: "Pro", windows: [UsageWindow(label: "5 小时", pct: .nan, resetAt: nil)]),
                         service: "safe-service", directory: cacheDir)
        let cached = try XCTUnwrap(UsageCache.read("safe-service", directory: cacheDir))
        XCTAssertEqual(cached.usage.windows.first?.pct, 0)
        let cacheAttrs = try FileManager.default.attributesOfItem(
            atPath: cacheDir.appendingPathComponent("safe-service.json").path
        )
        XCTAssertEqual((cacheAttrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)
    }

    func testHttpEphemeralSessionAndNon2xxPreservesStatusCode() async throws {
        XCTAssertNil(Http.session.configuration.urlCache)
        XCTAssertNil(Http.session.configuration.httpCookieStorage)
        XCTAssertFalse(Http.session.configuration.httpShouldSetCookies)

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockURLProtocol.self]
        let mockSession = URLSession(configuration: config)

        // 502 返回 HTML 时应保留 status == 502 而非抛 badPayload
        MockURLProtocol.handler = { req in
            let resp = HTTPURLResponse(url: req.url!, statusCode: 502, httpVersion: nil, headerFields: nil)!
            return (resp, Data("<html>502 Bad Gateway</html>".utf8))
        }
        let (_, status502) = try await Http.getJSON("https://example.invalid/api", headers: [:], session: mockSession)
        XCTAssertEqual(status502, 502)

        // 401 返回空 body 时保留 status == 401
        MockURLProtocol.handler = { req in
            let resp = HTTPURLResponse(url: req.url!, statusCode: 401, httpVersion: nil, headerFields: nil)!
            return (resp, Data())
        }
        let (_, status401) = try await Http.getJSON("https://example.invalid/api", headers: [:], session: mockSession)
        XCTAssertEqual(status401, 401)

        // 200 返回非法 JSON 仍应抛出 badPayload
        MockURLProtocol.handler = { req in
            let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (resp, Data("not-json".utf8))
        }
        do {
            _ = try await Http.getJSON("https://example.invalid/api", headers: [:], session: mockSession)
            XCTFail("Expected badPayload for 200 invalid JSON")
        } catch Http.HttpError.badPayload {
            // expected
        }
    }
}
