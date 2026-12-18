import XCTest
@testable import TokenDeck

private func checkIsMainThread() -> Bool { Thread.isMainThread }

private final class MutableClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date
    init(_ date: Date) { self.current = date }
    func now() -> Date {
        lock.lock()
        defer { lock.unlock() }
        return current
    }
    func advance(by seconds: TimeInterval) {
        lock.lock()
        current = current.addingTimeInterval(seconds)
        lock.unlock()
    }
}

final class QuotaRouterTests: XCTestCase {
    private func makeTempDir(_ prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeCreds(_ number: Int) -> CredentialStore.CodexCreds {
        let payload = Data("{\"sub\":\"user-\(number)\"}".utf8).base64EncodedString()
        return CredentialStore.CodexCreds(
            accessToken: "h.\(payload).s",
            accountId: "ws",
            userId: "user-\(number)",
            idToken: "h.\(payload).s",
            refreshToken: "ref-\(number)"
        )
    }

    func testWeeklyPaceAndTierHysteresisAndWeekResetGuard() {
        // 1. Pace calculation
        let (elapsed, pace) = QuotaRouter.computeWeeklyPace(remWk: 37.0, tLeftWkH: 5.6 * 24.0)
        XCTAssertEqual(try! XCTUnwrap(elapsed), 20.0, accuracy: 0.2)
        XCTAssertEqual(try! XCTUnwrap(pace), 3.15, accuracy: 0.05)

        // 2. CRITICAL enter / hysteresis hold / recover
        XCTAssertEqual(QuotaRouter.classifyTier(rem5h: 9.9, remWk: 80, tLeftWkH: 100, elapsedWkPct: 40, paceRatio: 0.5, prevTier: nil), .critical)
        XCTAssertEqual(QuotaRouter.classifyTier(rem5h: 20, remWk: 80, tLeftWkH: 100, elapsedWkPct: 40, paceRatio: 0.5, prevTier: .critical), .critical)
        XCTAssertEqual(QuotaRouter.classifyTier(rem5h: 26, remWk: 21, tLeftWkH: 100, elapsedWkPct: 40, paceRatio: 1.0, prevTier: .critical), .throttled)
        XCTAssertEqual(QuotaRouter.classifyTier(rem5h: 50, remWk: 50, tLeftWkH: 100, elapsedWkPct: 40, paceRatio: 1.0, prevTier: .critical), .normal)

        // 3. THROTTLED enter via pace requires usedWk >= 20%
        XCTAssertEqual(QuotaRouter.classifyTier(rem5h: 85, remWk: 85, tLeftWkH: 160, elapsedWkPct: 4.8, paceRatio: 3.0, prevTier: nil), .normal)
        XCTAssertEqual(QuotaRouter.classifyTier(rem5h: 85, remWk: 75, tLeftWkH: 140, elapsedWkPct: 16.7, paceRatio: 1.5, prevTier: nil), .throttled)
        // Hysteresis hold in THROTTLED at rem5h=35, remWk=38, pace=1.0
        XCTAssertEqual(QuotaRouter.classifyTier(rem5h: 35, remWk: 38, tLeftWkH: 100, elapsedWkPct: 40, paceRatio: 1.0, prevTier: .throttled), .throttled)
        XCTAssertEqual(QuotaRouter.classifyTier(rem5h: 45, remWk: 40, tLeftWkH: 100, elapsedWkPct: 40, paceRatio: 1.1, prevTier: .throttled), .normal)

        // 4. SURPLUS enter & keep
        XCTAssertEqual(QuotaRouter.classifyTier(rem5h: 100, remWk: 99, tLeftWkH: 60, elapsedWkPct: 64.3, paceRatio: 0.02, prevTier: nil), .surplus)
        XCTAssertEqual(QuotaRouter.classifyTier(rem5h: 70, remWk: 80, tLeftWkH: 120, elapsedWkPct: 28.6, paceRatio: 0.5, prevTier: nil), .surplus)
        // Keep SURPLUS while tLeftWkH < 84
        XCTAssertEqual(QuotaRouter.classifyTier(rem5h: 50, remWk: 55, tLeftWkH: 80, elapsedWkPct: 52.4, paceRatio: 0.85, prevTier: .surplus), .surplus)

        // 5. keep_surplus 周重置防卡死守卫：新一周刚开始（tLeftWkH=167 >= 84 且 elapsedWkPct=0.6 < 20）必须退出 SURPLUS！
        XCTAssertEqual(
            QuotaRouter.classifyTier(rem5h: 100, remWk: 100, tLeftWkH: 167, elapsedWkPct: 0.6, paceRatio: 0.0, prevTier: .surplus),
            .normal
        )
    }

    func testExpiredWindowGuardPreventsFalseDowngrade() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let observedAt = now.addingTimeInterval(-3600) // 1h ago
        let expired5hReset = now.addingTimeInterval(-600) // reset 10m ago (observedAt < reset <= now)
        let validWkReset = now.addingTimeInterval(5.5 * 86400) // elapsed ~21.4% < 25%, tLeft 132h >= 72h -> NORMAL

        let agInput = QuotaRouter.AntigravityInput(
            observedAt: observedAt,
            isStale: false,
            gemini: AntigravityPoolSnapshot(
                groupKey: "gemini",
                fiveHour: AntigravityPoolBucket(remainingPercent: 2.0, resetAt: expired5hReset),
                weekly: AntigravityPoolBucket(remainingPercent: 75.0, resetAt: validWkReset)
            ),
            claude: AntigravityPoolSnapshot(
                groupKey: "claude",
                fiveHour: AntigravityPoolBucket(remainingPercent: 1.0, resetAt: expired5hReset),
                weekly: nil
            )
        )

        let snap = QuotaRouter.evaluate(
            antigravity: agInput,
            codexAccounts: [],
            currentAccountID: nil,
            previous: nil,
            now: now
        )
        // 过期 5h(剩 2%) 不得触发 CRITICAL/THROTTLED
        XCTAssertNotEqual(snap.pools.gemini.tier, .critical)
        XCTAssertNotEqual(snap.pools.gemini.tier, .throttled)
        XCTAssertEqual(snap.pools.gemini.tier, .normal)
        // 仅有一个已过期 5h 窗口时归 .unknown，不报假熔断
        XCTAssertEqual(snap.pools.claude.tier, .unknown)
    }

    func testCodexHysteresisAppliesOnlyToTheSamePrimaryAccount() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        func account(_ id: String, remaining: Double) -> QuotaRouter.CodexAccountInput {
            .init(serviceId: id, orderIndex: 0, plan: nil, rem5h: remaining, reset5hAt: nil,
                  remWk: nil, resetWkAt: nil, syncedAt: now, isStale: false, isHealthy: true,
                  resetCreditsApplicable: 0, earliestCreditExpiresAt: nil)
        }

        let initial = QuotaRouter.evaluate(antigravity: nil, codexAccounts: [account("codex-a", remaining: 8)],
                                           currentAccountID: "codex-a", now: now)
        XCTAssertEqual(initial.pools.codex.tier, .critical)
        let previous = QuotaRouter.PreviousState(snapshot: initial)
        let accounts = [account("codex-a", remaining: 22), account("codex-b", remaining: 22)]
        let later = now.addingTimeInterval(60)
        let same = QuotaRouter.evaluate(antigravity: nil, codexAccounts: accounts,
                                        currentAccountID: "codex-a", previous: previous, now: later)
        XCTAssertEqual(same.pools.codex.tier, .critical)
        XCTAssertEqual(same.pools.codex.tierChangedAt, initial.pools.codex.tierChangedAt)
        let switched = QuotaRouter.evaluate(antigravity: nil, codexAccounts: accounts,
                                            currentAccountID: "codex-b", previous: previous, now: later)
        XCTAssertEqual(switched.pools.codex.tier, .throttled)
        XCTAssertNil(switched.pools.codex.prevTier)
        XCTAssertEqual(switched.pools.codex.tierChangedAt, QuotaRouter.formatISO(later))
    }

    func testCodexExactCurrentLockHealthyBackupFilterAndSchema() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let reset5h = now.addingTimeInterval(3600)
        let resetWk = now.addingTimeInterval(5.5 * 86400)
        let creditExp = Date(timeIntervalSince1970: 1_810_000_000)

        let currentID = "codex-syn1aaaaaaaaaaaaaaaa"
        let brokenID = "codex-bad1bbbbbbbbbbbbbbbb"
        let low5hBackupID = "codex-low5cccccccccccccccc"
        let healthyBackupID = "codex-syn2dddddddddddddddd"

        let states: [ServiceRuntime] = [
            ServiceRuntime(
                config: ServiceConfig(id: currentID, title: "Codex A", accent: "#10A37F", category: .subscription, fetcher: .codexWham),
                status: .ok(Usage(
                    plan: "Plus",
                    windows: [
                        UsageWindow(label: "5 小时", pct: 40, resetAt: reset5h),
                        UsageWindow(label: "周", pct: 65, resetAt: resetWk),
                    ],
                    resetCredits: ResetCredits(
                        availableCount: 2,
                        applicableCount: 1,
                        credits: [
                            ResetCredit(expiresAt: creditExp.addingTimeInterval(86400), applicable: false),
                            ResetCredit(expiresAt: creditExp, applicable: true),
                        ]
                    )
                ), fetchedAt: now),
                isCurrentAccount: true
            ),
            // 鉴权过期 .stale：尽管周剩 99%，绝对不可作为 bestBackup 或计入 healthyAccountCount
            ServiceRuntime(
                config: ServiceConfig(id: brokenID, title: "Codex Expired", accent: "#10A37F", category: .subscription, fetcher: .codexWham),
                status: .stale(Usage(
                    plan: "Plus",
                    windows: [
                        UsageWindow(label: "5 小时", pct: 0, resetAt: reset5h),
                        UsageWindow(label: "周", pct: 1, resetAt: resetWk),
                    ]
                ), cachedAt: now.addingTimeInterval(-600), error: "Codex 登录已过期，请登录该账号后在设置中添加／更新")
            ),
            // 健康但 5h 剩 30% (<40%)，不可作为 bestBackup
            ServiceRuntime(
                config: ServiceConfig(id: low5hBackupID, title: "Codex Low5h", accent: "#10A37F", category: .subscription, fetcher: .codexWham),
                status: .ok(Usage(
                    plan: "Plus",
                    windows: [
                        UsageWindow(label: "5 小时", pct: 70, resetAt: reset5h),
                        UsageWindow(label: "周", pct: 2, resetAt: resetWk),
                    ]
                ), fetchedAt: now)
            ),
            // 健康且 remWk=98%, rem5h=95%，应成为 bestBackup
            ServiceRuntime(
                config: ServiceConfig(id: healthyBackupID, title: "Codex Healthy", accent: "#10A37F", category: .subscription, fetcher: .codexWham),
                status: .ok(Usage(
                    plan: "Pro",
                    windows: [
                        UsageWindow(label: "5 小时", pct: 5, resetAt: reset5h),
                        UsageWindow(label: "周", pct: 2, resetAt: resetWk),
                    ]
                ), fetchedAt: now)
            ),
            // .error 账号不计入健康账号
            ServiceRuntime(
                config: ServiceConfig(id: "codex-err0eeeeeeeeeeeeeeee", title: "Codex Err", accent: "#10A37F", category: .subscription, fetcher: .codexWham),
                status: .error("网络错误")
            ),
        ]

        let codexInputs = QuotaRouter.extractCodexInputs(from: states, now: now)
        let agInput = QuotaRouter.AntigravityInput(
            observedAt: now.addingTimeInterval(-60),
            isStale: false,
            gemini: AntigravityPoolSnapshot(
                groupKey: "gemini",
                fiveHour: AntigravityPoolBucket(remainingPercent: 80, resetAt: reset5h),
                weekly: AntigravityPoolBucket(remainingPercent: 92, resetAt: resetWk)
            ),
            claude: AntigravityPoolSnapshot(
                groupKey: "claude",
                fiveHour: AntigravityPoolBucket(remainingPercent: 100, resetAt: nil),
                weekly: AntigravityPoolBucket(remainingPercent: 99, resetAt: now.addingTimeInterval(2.5 * 86400))
            )
        )

        let snap = QuotaRouter.evaluate(
            antigravity: agInput,
            codexAccounts: codexInputs,
            currentAccountID: currentID,
            previous: nil,
            now: now
        )

        XCTAssertEqual(snap.schemaVersion, 1)
        XCTAssertEqual(snap.producer, "tokendeck-macos")
        XCTAssertEqual(snap.staleAfterSeconds, 900)
        XCTAssertTrue(snap.sources.codexActiveDetected)
        XCTAssertNotNil(snap.sources.antigravityObservedAt)
        XCTAssertNotNil(snap.sources.codexSyncedAt)

        XCTAssertEqual(snap.pools.gemini.tier, .normal)
        XCTAssertEqual(snap.pools.claude.tier, .surplus)
        XCTAssertTrue(snap.pools.claude.unstarted5h)

        XCTAssertEqual(snap.pools.codex.tier, .throttled)
        XCTAssertEqual(snap.pools.codex.primary?.shortId, "syn1")
        XCTAssertEqual(snap.pools.codex.primary?.serviceId, currentID)
        XCTAssertEqual(snap.pools.codex.primary?.isExactCurrent, true)
        XCTAssertEqual(snap.pools.codex.primary?.resetCreditsApplicable, 1)
        XCTAssertEqual(snap.pools.codex.primary?.earliestCreditExpiresAt, QuotaRouter.formatISO(creditExp))
        XCTAssertEqual(snap.pools.codex.bestBackup?.shortId, "syn2")
        XCTAssertEqual(snap.pools.codex.bestBackup?.serviceId, healthyBackupID)
        XCTAssertEqual(snap.pools.codex.bestBackup?.remWk, 98.0)
        // current + low5hBackup + healthyBackup = 3 个健康账号（排除 expired stale 与 error）
        XCTAssertEqual(snap.pools.codex.healthyAccountCount, 3)

        // 行动项含切备用号（携带 targetShortId + targetServiceId）与预热 Claude 5h，且文案不重复报余量百分比/多余模型名
        let switchAction = snap.routing.actions.first(where: { $0.kind == "switch_codex_backup" })
        XCTAssertEqual(switchAction?.targetShortId, "syn2")
        XCTAssertEqual(switchAction?.targetServiceId, healthyBackupID)
        XCTAssertTrue(snap.routing.actions.contains(where: { $0.kind == "prewarm_claude_5h" }))
        for copy in [snap.routing.headline, snap.routing.summary] + snap.routing.actions.map(\.label) {
            XCTAssertFalse(copy.contains("%"), "Routing copy must not repeat quota percentages: \(copy)")
            XCTAssertFalse(copy.contains("Neon"), "Routing copy must not expose model name Neon: \(copy)")
            XCTAssertFalse(copy.contains("Carbon"), "Routing copy must not expose model name Carbon: \(copy)")
        }

        // T1..T7 完整且合法
        XCTAssertEqual(snap.routing.tasks.map(\.id), ["T1", "T2", "T3", "T4", "T5", "T6", "T7"])
        let validPools: Set<String> = ["codex", "claude", "gemini"]
        let validEfforts: Set<String> = ["low", "med", "high", "xhigh"]
        for task in snap.routing.tasks {
            XCTAssertTrue(validPools.contains(task.pool), "Invalid pool \(task.pool)")
            XCTAssertTrue(validEfforts.contains(task.effort), "Invalid effort \(task.effort)")
        }

        // 验证落盘 0o600、JSON 契约字段完整且零 PII
        let dir = try makeTempDir("ssot-persist")
        defer { try? FileManager.default.removeItem(at: dir) }
        let outURL = dir.appendingPathComponent("routing-status.json")
        try QuotaRouter.persist(snap, to: outURL)
        let attrs = try FileManager.default.attributesOfItem(atPath: outURL.path)
        XCTAssertEqual((attrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)

        let rawData = try Data(contentsOf: outURL)
        let rawText = String(decoding: rawData, as: UTF8.self)
        XCTAssertFalse(rawText.contains("@"))
        let decoded = try JSONDecoder().decode(QuotaRoutingSnapshot.self, from: rawData)
        XCTAssertEqual(decoded, snap)

        // RelaySnapshot 顶层同时兼容十月 config 与新 routing
        let relayData = try encodeRelayPayloadJSON(states: states, lastUpdated: now, config: AppConfig.default, routing: snap)
        let relayObj = try XCTUnwrap(JSONSerialization.jsonObject(with: relayData) as? [String: Any])
        let configObj = try XCTUnwrap(relayObj["config"] as? [String: Any])
        XCTAssertEqual(configObj["refreshSeconds"] as? Int, 300)
        let routingObj = try XCTUnwrap(relayObj["routing"] as? [String: Any])
        XCTAssertEqual(routingObj["schemaVersion"] as? Int, 1)
        XCTAssertEqual(routingObj["producer"] as? String, "tokendeck-macos")
    }

    @MainActor func testHiddenAntigravityCardsRefreshBothPoolsAndRestoreSSOTHysteresis() async throws {
        let dir = try makeTempDir("ssot-hidden")
        defer { try? FileManager.default.removeItem(at: dir) }
        let statusURL = dir.appendingPathComponent("routing-status.json")
        let now = Date(timeIntervalSince1970: 1_800_000_000)

        actor Loader {
            var calls = 0

            func load(at now: Date) -> AntigravityLoadResult {
                calls += 1
                guard calls <= 3 else { return .failure("暂时不可用") }
                let remaining = [5.0, 18.0, 80.2][calls - 1]
                let gemini = AntigravityPoolSnapshot(groupKey: "gemini",
                    fiveHour: .init(remainingPercent: remaining, resetAt: now.addingTimeInterval(3600)),
                    weekly: .init(remainingPercent: 70, resetAt: now.addingTimeInterval(5 * 86400)))
                let claude = AntigravityPoolSnapshot(groupKey: "claude",
                    fiveHour: .init(remainingPercent: 100, resetAt: nil), weekly: nil)
                return .loaded(.init(observedAt: now, isStale: false, gemini: gemini, claude: claude))
            }
        }
        let loader = Loader()
        let clock = MutableClock(now)
        var deps = UsageDependencies()
        deps.currentCredentials = { .missingFile }
        deps.readCache = { _ in XCTFail("不应读取隐藏卡缓存"); return nil }
        deps.writeCache = { _, _ in XCTFail("不应写入隐藏卡缓存") }
        deps.saveConfig = { _ in }
        deps.notify = { _, _ in }
        deps.fetch = { _, _ in XCTFail("隐藏卡不应逐卡取数"); return .failure("unused") }
        let cfg = AppConfig(refreshSeconds: 300, services: AppConfig.antigravityDefaultServices(enabled: false))
        func makeStore() -> UsageStore {
            UsageStore(config: cfg, dependencies: deps, antigravityLoader: { force in
                XCTAssertFalse(force)
                return await loader.load(at: clock.now())
            }, routingStatusURL: statusURL, now: { clock.now() })
        }

        let store1 = makeStore()
        await store1.refresh()
        XCTAssertTrue(store1.states.isEmpty) // UI 卡片确实隐藏
        XCTAssertEqual(store1.routingSnapshot?.pools.gemini.available, true)
        XCTAssertEqual(store1.routingSnapshot?.pools.gemini.tier, .critical)
        XCTAssertEqual(QuotaRouter.loadPersisted(from: statusURL)?.pools.claude.unstarted5h, true)

        // 重启后 rem5h = 18%，处于 CRITICAL 滞回区。
        clock.advance(by: 60)
        let store2 = makeStore()
        await store2.refresh()
        XCTAssertEqual(store2.routingSnapshot?.pools.gemini.tier, .critical, "Restart must restore CRITICAL hysteresis from persisted routing-status.json")
        XCTAssertEqual(store2.routingSnapshot?.pools.gemini.prevTier, .critical)

        clock.advance(by: 60)
        await store2.refresh()
        store2.recomputeRouting(persist: true)
        let refreshed = try XCTUnwrap(QuotaRouter.loadPersisted(from: statusURL))
        XCTAssertEqual(refreshed.pools.gemini.tier, .normal)
        XCTAssertEqual(refreshed.pools.gemini.rem5h, 80.2)
        XCTAssertEqual(refreshed.sources.antigravityObservedAt, QuotaRouter.formatISO(clock.now()))

        clock.advance(by: 60)
        await store2.refresh()
        let stale = try XCTUnwrap(QuotaRouter.loadPersisted(from: statusURL))
        XCTAssertTrue(stale.pools.gemini.stale)
        XCTAssertTrue(stale.pools.claude.stale)
        XCTAssertEqual(stale.sources.antigravityObservedAt, refreshed.sources.antigravityObservedAt)
        let count = await loader.calls
        XCTAssertEqual(count, 4, "每轮一次，重算不应额外取数")
    }

    @MainActor func testUsageStoreTimerPreservationPopoverCooldownStatFastPathBgKeychainAndAlerts() async throws {
        let clock = MutableClock(Date(timeIntervalSince1970: 1_800_000_000))
        let acctA = makeCreds(1)
        let acctB = makeCreds(2)

        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            private var _fetchCalls = 0
            private var _currentCredCalls = 0
            private var _bgKeychainCalls = 0
            private var _bgOffMainThread = false
            private var _notifications: [String] = []
            private var _remoteResetOffset: TimeInterval = 3600

            var fetchCalls: Int { lock.withLock { _fetchCalls } }
            var currentCredCalls: Int { lock.withLock { _currentCredCalls } }
            var bgKeychainCalls: Int { lock.withLock { _bgKeychainCalls } }
            var bgOffMainThread: Bool { lock.withLock { _bgOffMainThread } }
            var notifications: [String] { lock.withLock { _notifications } }
            var remoteResetOffset: TimeInterval {
                get { lock.withLock { _remoteResetOffset } }
                set { lock.withLock { _remoteResetOffset = newValue } }
            }

            func incFetch() { lock.withLock { _fetchCalls += 1 } }
            func incCurrentCred() { lock.withLock { _currentCredCalls += 1 } }
            func recordBgKeychain(offMain: Bool) {
                lock.withLock {
                    _bgKeychainCalls += 1
                    if offMain { _bgOffMainThread = true }
                }
            }
            func addNotification(_ n: String) { lock.withLock { _notifications.append(n) } }
        }
        let counter = Counter()
        var currentFP = FileFingerprint(exists: true, mtimeSec: 100, mtimeNsec: 0, size: 50, inode: 1)

        var deps = UsageDependencies()
        deps.currentCredentials = {
            counter.incCurrentCred()
            return .ok(acctA)
        }
        deps.savedCredentials = { _ in
            XCTFail("Main-thread savedCredentials must not be called during refresh when async loader is active")
            return nil
        }
        deps.readCache = { _ in nil }
        deps.writeCache = { _, _ in }
        deps.saveConfig = { _ in }
        deps.requestNotificationAuthorization = {}
        deps.notify = { title, body in
            counter.addNotification("\(title):\(body)")
        }
        deps.fetch = { cfg, creds in
            counter.incFetch()
            let reset = clock.now().addingTimeInterval(counter.remoteResetOffset)
            if cfg.fetcher == .codexWham {
                XCTAssertNotNil(creds)
            }
            return .success(Usage(plan: "Plus", windows: [
                UsageWindow(label: "5 小时", pct: 85, resetAt: reset),
            ]))
        }

        var cfg = AppConfig(refreshSeconds: 300, services: [
            ServiceConfig(id: "codex", title: "Codex", accent: "#10A37F", category: .subscription, fetcher: .codexWham),
        ])
        cfg.codexAccounts = [
            CodexAccount(id: acctA.identity, name: "A"),
            CodexAccount(id: acctB.identity, name: "B"),
        ]
        cfg.alerts.enabled = true
        cfg.alerts.fiveHour = WindowAlertConfig(enabled: true, threshold: 60, rule: .usageExceedsThresholdOnly)
        cfg.alerts.cooldownSeconds = 1800

        let store = UsageStore(
            config: cfg,
            dependencies: deps,
            asyncSavedCredentials: { id in
                counter.recordBgKeychain(offMain: !checkIsMainThread())
                return id == acctB.identity ? acctB : acctA
            },
            codexAuthFingerprint: { currentFP },
            now: { clock.now() }
        )

        // 1. 后台拉取 savedCredentials（不阻塞主线程）
        await store.refresh()
        XCTAssertEqual(counter.bgKeychainCalls, 1) // acctB 走后台加载，acctA 直接复用 currentCredentials
        XCTAssertTrue(counter.bgOffMainThread)
        XCTAssertEqual(counter.notifications.count, 1)

        // 2. AlertNotifier 5 分钟桶量化：resetAt 抖动 +25s（同 5 分钟桶）不重复告警！
        clock.advance(by: 60)
        counter.remoteResetOffset = 3600 - 60 + 25 // 相对原 resetAt 偏移 +25s
        await store.refresh()
        XCTAssertEqual(counter.notifications.count, 1, "5-minute bucket should absorb ±25s resetAt jitter")

        // 3. Popover 20s 冷却：5s 后打开弹窗不触发网络全刷；25s 后打开触发网络全刷
        let callsBeforePopover = counter.fetchCalls
        clock.advance(by: 5)
        await store.refreshOnPopoverOpen(accountChanged: false, cooldownSeconds: 20)
        XCTAssertEqual(counter.fetchCalls, callsBeforePopover, "Within 20s cooldown without error, skip network refresh")

        clock.advance(by: 20)
        await store.refreshOnPopoverOpen(accountChanged: false, cooldownSeconds: 20)
        XCTAssertGreaterThan(counter.fetchCalls, callsBeforePopover, "After 20s cooldown, network refresh should run")

        // 4. 5s identityTimer stat() 快路径：指纹未变时不调 currentCredentials
        let credCallsBeforePoll = counter.currentCredCalls
        XCTAssertFalse(store.pollCurrentAccountIfChanged())
        XCTAssertEqual(counter.currentCredCalls, credCallsBeforePoll)
        // 指纹变更时才触发读取
        currentFP = FileFingerprint(exists: true, mtimeSec: 101, mtimeNsec: 0, size: 55, inode: 2)
        _ = store.pollCurrentAccountIfChanged()
        XCTAssertEqual(counter.currentCredCalls, credCallsBeforePoll + 1)

        // 5. applyConfig 仅在 refreshSeconds 改变时重置定时器
        store.start()
        let resetsAfterStart = store.refreshTimerResetCount
        XCTAssertEqual(resetsAfterStart, 1)
        store.setShowRoutingCard(false)
        store.setRoutingCardCollapsed(true)
        XCTAssertEqual(store.refreshTimerResetCount, resetsAfterStart, "Unrelated config change must not reset timer")
        store.setRefreshSeconds(600)
        XCTAssertEqual(store.refreshTimerResetCount, resetsAfterStart + 1)

        // 6. 已过期 .stale 窗口跳过假告警
        let expiredTime = clock.now().addingTimeInterval(-600)
        let expiredObserved = clock.now().addingTimeInterval(-3600)
        let expiredWindow = UsageWindow(label: "5 小时", pct: 95, resetAt: expiredTime)
        XCTAssertTrue(AlertNotifier.isWindowExpired(expiredWindow, observedAt: expiredObserved, isStale: true, now: clock.now()))
        XCTAssertTrue(AlertNotifier.isWindowExpired(expiredWindow, observedAt: nil, isStale: true, now: clock.now()))
        let keyA = AlertNotifier.alertKey(serviceID: "claude", window: UsageWindow(label: "5 小时", pct: 80, resetAt: Date(timeIntervalSince1970: 1_800_000_000)), rule: .usageExceedsThresholdOnly)
        let keyB = AlertNotifier.alertKey(serviceID: "claude", window: UsageWindow(label: "5 小时", pct: 80, resetAt: Date(timeIntervalSince1970: 1_800_000_045)), rule: .usageExceedsThresholdOnly)
        XCTAssertEqual(keyA, keyB)
    }

    func testKeychainBridgeHelperTimeoutTerminatesHungProcess() throws {
        let dir = try makeTempDir("kc-timeout")
        defer { try? FileManager.default.removeItem(at: dir) }
        let script = dir.appendingPathComponent("hang-helper")
        try "#!/bin/sh\nexec /bin/sleep 30\n".write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)

        let started = Date()
        let result = try XCTUnwrap(KeychainBridge.runHelperProcess(
            executableURL: script,
            inputData: Data("{}".utf8),
            timeout: 0.15
        ))
        let elapsed = Date().timeIntervalSince(started)
        XCTAssertTrue(result.timedOut)
        XCTAssertLessThan(elapsed, 2.0)
    }
}
