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

    func testParsesLatestObservedRecordStripsEmailAndDetectsUnstarted5h() throws {
        let dir = try makeTempDir("agy-parse")
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("quota-snapshots.json")

        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let oldObsMs = Int((now.timeIntervalSince1970 - 3600) * 1000)
        let newObsMs = Int((now.timeIntervalSince1970 - 120) * 1000)
        let reset5hMs = Int((now.timeIntervalSince1970 + 1800) * 1000)
        let resetWkMs = Int((now.timeIntervalSince1970 + 5 * 86400) * 1000)

        let payload: [String: Any] = [
            "older-secret-user@example.invalid": [
                "email": "older-secret-user@example.invalid",
                "observedAt": oldObsMs,
                "buckets": [
                    ["groupKey": "gemini", "window": "5h", "remainingPercent": 10.0, "resetTimeMs": reset5hMs],
                ],
            ],
            "newer-secret-user@example.invalid": [
                "email": "newer-secret-user@example.invalid",
                "observedAt": newObsMs,
                "buckets": [
                    ["groupKey": "gemini", "window": "5h", "remainingPercent": 79.9, "resetTimeMs": reset5hMs],
                    ["groupKey": "gemini", "window": "weekly", "remainingFraction": 0.9226, "resetTimeMs": resetWkMs],
                    ["groupKey": "claude", "window": "5h", "remainingPercent": 100.0, "resetTimeMs": NSNull()],
                    ["groupKey": "claude", "window": "weekly", "remainingPercent": 98.9, "resetTimeMs": resetWkMs],
                ],
            ],
        ]
        try JSONSerialization.data(withJSONObject: payload).write(to: file)

        let geminiFetcher = AntigravityQuotaFetcher(serviceID: AntigravityQuotaFetcher.geminiServiceID, snapshotURL: file, now: { now })
        guard case .success(let gemUsage) = geminiFetcher.fetchSync() else {
            return XCTFail("Expected Gemini snapshot to succeed")
        }
        XCTAssertEqual(gemUsage.plan, "AGY · Neon/Carbon")
        XCTAssertNil(gemUsage.staleMessage)
        XCTAssertNil(gemUsage.neutralNotice)
        XCTAssertEqual(gemUsage.windows.count, 2)
        XCTAssertEqual(gemUsage.windows[0].kind, .fiveHour)
        XCTAssertEqual(gemUsage.windows[0].pct, 20.1, accuracy: 0.05)
        XCTAssertFalse(gemUsage.windows[0].isUnstartedFiveHour)
        XCTAssertEqual(gemUsage.windows[1].kind, .weekly)
        XCTAssertEqual(gemUsage.windows[1].pct, 7.7, accuracy: 0.05)

        let claudeFetcher = AntigravityQuotaFetcher(serviceID: AntigravityQuotaFetcher.claudeServiceID, snapshotURL: file, now: { now })
        guard case .success(let claUsage) = claudeFetcher.fetchSync() else {
            return XCTFail("Expected Claude snapshot to succeed")
        }
        XCTAssertEqual(claUsage.plan, "Opus 5.5 独立池")
        XCTAssertEqual(claUsage.windows.count, 2)
        XCTAssertEqual(claUsage.windows[0].kind, .fiveHour)
        XCTAssertEqual(claUsage.windows[0].pct, 0)
        XCTAssertNil(claUsage.windows[0].resetAt)
        XCTAssertTrue(claUsage.windows[0].isUnstartedFiveHour)
        XCTAssertEqual(claUsage.windows[1].pct, 1.1, accuracy: 0.05)

        // 验证输出与 Relay JSON 均不含任何 email / 顶层账号 key
        let states = [
            ServiceRuntime(
                config: ServiceConfig(id: "antigravity-gemini", title: "Gemini", accent: "#669DF6",
                                      category: .subscription, fetcher: .antigravityLocal),
                status: .ok(gemUsage, fetchedAt: now)
            ),
            ServiceRuntime(
                config: ServiceConfig(id: "antigravity-claude", title: "AGY Claude", accent: "#E88B6B",
                                      category: .subscription, fetcher: .antigravityLocal),
                status: .ok(claUsage, fetchedAt: now)
            ),
        ]
        let relayData = try encodeRelayPayloadJSON(states: states, lastUpdated: now)
        let relayStr = String(decoding: relayData, as: UTF8.self)
        XCTAssertFalse(relayStr.contains("example.invalid"))
        XCTAssertFalse(relayStr.contains("secret-user"))

        // 验证 .antigravityLocal 在中转中映射为 fetcher: "unsupported"
        let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: relayData) as? [String: Any])
        let services = try XCTUnwrap(obj["services"] as? [[String: Any]])
        for svc in services {
            let cfg = try XCTUnwrap(svc["config"] as? [String: Any])
            XCTAssertEqual(cfg["fetcher"] as? String, "unsupported")
        }
    }

    @MainActor func testStaleSnapshotOverTwoHoursMarksServiceStatusStale() async throws {
        let dir = try makeTempDir("agy-stale")
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("quota-snapshots.json")

        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let staleObs = now.addingTimeInterval(-(2 * 3600 + 600)) // 2h10m ago
        let payload: [String: Any] = [
            "acct": [
                "observedAt": Int(staleObs.timeIntervalSince1970 * 1000),
                "buckets": [
                    ["groupKey": "gemini", "window": "5h", "remainingPercent": 65.0,
                     "resetTimeMs": Int((now.timeIntervalSince1970 + 1800) * 1000)],
                ],
            ],
        ]
        try JSONSerialization.data(withJSONObject: payload).write(to: file)

        var deps = UsageDependencies()
        deps.currentCredentials = { .missingFile }
        deps.readCache = { _ in nil }
        deps.writeCache = { _, _ in }
        deps.saveConfig = { _ in }
        deps.notify = { _, _ in }
        deps.fetch = { cfg, _ in
            await AntigravityQuotaFetcher(serviceID: cfg.id, snapshotURL: file, now: { now }).fetch()
        }
        let cfg = AppConfig(refreshSeconds: 300, services: [
            ServiceConfig(id: "antigravity-gemini", title: "Gemini", accent: "#669DF6",
                          enabled: true, category: .subscription, fetcher: .antigravityLocal),
        ])
        let store = UsageStore(config: cfg, dependencies: deps, antigravitySnapshotURL: file, now: { now })
        await store.refresh()

        guard case .stale(let usage, let cachedAt, let err) = store.states.first?.status else {
            return XCTFail("Expected .stale status for >2h snapshot")
        }
        XCTAssertEqual(usage.windows.first?.pct, 35.0)
        XCTAssertEqual(Int(cachedAt?.timeIntervalSince1970 ?? 0), Int(staleObs.timeIntervalSince1970))
        XCTAssertTrue(err.contains("2 小时"))
    }

    @MainActor func testMissingFileRegistrationDefaultsDisabledAndManualEnableShowsNeutralNotice() async throws {
        let dir = try makeTempDir("agy-missing")
        defer { try? FileManager.default.removeItem(at: dir) }
        let configURL = dir.appendingPathComponent("config.json")
        let missingSnapshotURL = dir.appendingPathComponent("missing-quota-snapshots.json")

        // 1. 快照缺失时首次加载：两张卡默认 enabled = false
        let loaded = AppConfigStore.load(configURL: configURL, antigravitySnapshotURL: missingSnapshotURL)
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

        // 2. 快照存在且旧配置缺少两张卡：自动补全 enabled = true，保留原有顺序
        let presentSnapshotURL = dir.appendingPathComponent("present.json")
        try Data("{}".utf8).write(to: presentSnapshotURL)
        let legacyConfigURL = dir.appendingPathComponent("legacy-config.json")
        let legacyJSON = """
        {"refreshSeconds":180,"services":[{"id":"codex","title":"Codex","enabled":true},{"id":"claude","title":"Claude","enabled":false}]}
        """
        try Data(legacyJSON.utf8).write(to: legacyConfigURL)
        let migrated = AppConfigStore.load(configURL: legacyConfigURL, antigravitySnapshotURL: presentSnapshotURL)
        XCTAssertEqual(migrated.services.map(\.id), ["codex", "claude", "phanthy-code", "antigravity-gemini", "antigravity-claude"])
        XCTAssertEqual(migrated.services[0].enabled, true)
        XCTAssertEqual(migrated.services[1].enabled, false)
        XCTAssertEqual(migrated.services[2].enabled, true)
        XCTAssertEqual(migrated.services[3].enabled, true)
        XCTAssertEqual(migrated.services[4].enabled, true)

        // 3. 用户手动关闭某卡后再次加载，保持用户开关与顺序
        var custom = migrated
        custom.services[3].enabled = false
        custom.display.showRoutingCard = false
        custom.routingCardCollapsed = true
        try AppConfigStore.save(custom, to: legacyConfigURL)
        let reloaded = AppConfigStore.load(configURL: legacyConfigURL, antigravitySnapshotURL: presentSnapshotURL)
        XCTAssertFalse(reloaded.services[3].enabled)
        XCTAssertFalse(reloaded.display.showRoutingCard)
        XCTAssertTrue(reloaded.routingCardCollapsed)

        // 4. 缺文件且用户手动开启卡片：显示中性提示（.ok + neutralNotice），非红错 .error
        var deps = UsageDependencies()
        deps.currentCredentials = { .missingFile }
        deps.readCache = { _ in nil }
        deps.writeCache = { _, _ in }
        deps.saveConfig = { _ in }
        deps.notify = { _, _ in }
        deps.fetch = { cfg, _ in
            await AntigravityQuotaFetcher(serviceID: cfg.id, snapshotURL: missingSnapshotURL).fetch()
        }
        let manualCfg = AppConfig(refreshSeconds: 300, services: [
            ServiceConfig(id: "antigravity-gemini", title: "Gemini", accent: "#669DF6",
                          enabled: true, category: .subscription, fetcher: .antigravityLocal),
        ])
        let store = UsageStore(config: manualCfg, dependencies: deps, antigravitySnapshotURL: missingSnapshotURL)
        await store.refresh()
        guard case .ok(let usage, _) = store.states.first?.status else {
            return XCTFail("Missing Antigravity file should produce neutral .ok notice, not red .error")
        }
        XCTAssertTrue(usage.windows.isEmpty)
        XCTAssertNotNil(usage.neutralNotice)
        XCTAssertEqual(usage.plan, "AGY · Neon/Carbon")
    }

    func testCorruptedConfigCreatesBackupAndDoesNotOverwriteOriginal() throws {
        let dir = try makeTempDir("cfg-corrupt")
        defer { try? FileManager.default.removeItem(at: dir) }
        let configURL = dir.appendingPathComponent("config.json")
        let corruptBytes = Data("{ invalid json !!! keep me".utf8)
        try corruptBytes.write(to: configURL)

        let loaded = AppConfigStore.load(
            configURL: configURL,
            antigravitySnapshotURL: dir.appendingPathComponent("absent.json")
        )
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
        let fragResponse = try sendTCPChunks(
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
        let overResp = String(decoding: try sendTCPChunks(port: port, chunks: [oversized], delayBetweenChunks: 0), as: UTF8.self)
        XCTAssertTrue(overResp.hasPrefix("HTTP/1.1 413 Payload Too Large\r\n"), "Got: \(overResp)")

        // 未发送 \r\n\r\n 触发超时返 408
        let timeoutResp = String(decoding: try sendTCPChunks(port: port, chunks: [Data("GET /usage HTTP/1.1\r\n".utf8)], delayBetweenChunks: 0), as: UTF8.self)
        XCTAssertTrue(timeoutResp.hasPrefix("HTTP/1.1 408 Request Timeout\r\n"), "Got: \(timeoutResp)")
    }

    private func sendTCPChunks(port: UInt16, chunks: [Data], delayBetweenChunks: TimeInterval) throws -> Data {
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

        _ = doneSem.wait(timeout: .now() + 3.0)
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
