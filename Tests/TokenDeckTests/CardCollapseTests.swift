import XCTest
import SwiftUI
@testable import TokenDeck

final class CardCollapseTests: XCTestCase {
    @MainActor func testSummariesPreserveStatusAndBothQuotaPools() {
        let display = ServiceDisplayOptions()
        let info = APIInfo(balances: nil, isAvailable: nil, models: nil, quotas: [
            EnvironmentQuota(id: "cloud_desktop", name: "云桌面／服务器", used: 10, remaining: 90, total: 100, resetsAt: ""),
            EnvironmentQuota(id: "non_cloud", name: "非云端", used: 20, remaining: 0, total: 20, resetsAt: "")
        ])
        let usage = Usage(apiInfo: info)
        XCTAssertEqual(ServiceCardView.summary(.ok(usage, fetchedAt: Date()), display: display), "云余90 / 非云余0")
        XCTAssertEqual(ServiceCardView.summary(.stale(usage, cachedAt: nil, error: "offline"), display: display), "缓存 · 云余90 / 非云余0")
        XCTAssertEqual(ServiceCardView.summary(.loading, display: display), "加载中…")
        XCTAssertEqual(ServiceCardView.summary(.error("offline"), display: display), "加载失败")
        var hidden = display
        hidden.balance = false
        hidden.used = false
        XCTAssertEqual(ServiceCardView.summary(.ok(usage, fetchedAt: Date()), display: hidden), "额度已隐藏")
        let unavailable = Usage(apiInfo: APIInfo(balances: [APIBalance(currency: "USD", total: 0, toppedUp: 0, granted: 0)], isAvailable: false, models: nil))
        XCTAssertTrue(ServiceCardView.summary(.ok(unavailable, fetchedAt: Date()), display: display).contains("不可用"))
        let small = Usage(balance: BalanceInfo(balance: 0.04, used: 0, currency: "$", requestCount: nil, models: []))
        XCTAssertEqual(ServiceCardView.summary(.ok(small, fetchedAt: Date()), display: display), "余$0.04")
        let key = Usage(apiInfo: APIInfo(balances: nil, isAvailable: nil, models: nil, openRouter: OpenRouterInfo(scope: .key, used: 5, remaining: nil, limit: nil, reset: nil)))
        XCTAssertEqual(ServiceCardView.summary(.ok(key, fetchedAt: Date()), display: display), "Key未设限额")
    }

    @MainActor func testPersistentIDsAndCollapsedRendering() throws {
        _ = NSApplication.shared
        let id = "collapse-test-" + UUID().uuidString
        let secondID = id + "-other"
        defer {
            UserDefaults.standard.removeObject(forKey: "cardCollapsed." + id)
            UserDefaults.standard.removeObject(forKey: "cardCollapsed." + secondID)
        }
        let config = ServiceConfig(id: id, title: "同名长标题 ABCDEFGHIJKLMNOPQRSTUVWXYZ", accent: "#7C5CFC", category: .subscription, fetcher: .codexWham)
        let usage = Usage(apiInfo: APIInfo(balances: nil, isAvailable: nil, models: nil, quotas: [
            EnvironmentQuota(id: "cloud_desktop", name: "云桌面／服务器", used: 10, remaining: 29000, total: 30000, resetsAt: ""),
            EnvironmentQuota(id: "non_cloud", name: "非云端", used: 1, remaining: 4999, total: 5000, resetsAt: "")
        ]))
        let runtime = ServiceRuntime(config: config, status: .stale(usage, cachedAt: nil, error: "合成错误"))
        func host(_ runtime: ServiceRuntime) -> NSHostingView<some View> {
            NSHostingView(rootView: ServiceCardView(runtime: runtime, onRefresh: {}, dragProvider: { NSItemProvider() }).frame(width: 326).padding(12).background(Color(white: 0.12)))
        }
        let expanded = host(runtime)
        let expandedHeight = expanded.fittingSize.height
        UserDefaults.standard.set(true, forKey: "cardCollapsed." + id)
        let collapsed = host(runtime)
        let size = collapsed.fittingSize
        XCTAssertLessThan(size.height, expandedHeight)
        XCTAssertLessThan(size.height, 85)
        let other = ServiceConfig(id: secondID, title: config.title, accent: config.accent, category: config.category, fetcher: config.fetcher)
        XCTAssertEqual(host(ServiceRuntime(config: other, status: runtime.status)).fittingSize.height, expandedHeight, accuracy: 1)
        XCTAssertEqual(host(runtime).fittingSize.height, size.height, accuracy: 1)
        collapsed.frame = NSRect(origin: .zero, size: size)
        collapsed.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(collapsed.bitmapImageRepForCachingDisplay(in: collapsed.bounds))
        collapsed.cacheDisplay(in: collapsed.bounds, to: bitmap)
        let directory = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent(".build/card-drag-reorder-validation")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: directory.appendingPathComponent("mac-collapsed-drag.png"))
    }

    @MainActor func testUnstartedFiveHourCodexCreditsAndCountdownFormatting() {
        let display = ServiceDisplayOptions()
        let now = Date(timeIntervalSince1970: 1_800_000_000)

        // 5h 未启动态摘要
        let agyClaude = Usage(
            plan: "Opus 5.5 独立池",
            windows: [
                UsageWindow(label: "5 小时", pct: 0, resetAt: nil, kind: .fiveHour),
                UsageWindow(label: "周", pct: 1, resetAt: now.addingTimeInterval(3 * 86400 + 7 * 3600), kind: .weekly)
            ]
        )
        XCTAssertTrue(agyClaude.windows[0].isUnstartedFiveHour)
        XCTAssertEqual(ServiceCardView.summary(.ok(agyClaude, fetchedAt: now), display: display), "5时 未启 / 周 1%")

        // Antigravity 缺快照中性提示
        let neutral = Usage(plan: "AGY · Neon/Carbon", windows: [], neutralNotice: "未检测到 Antigravity 本地快照")
        XCTAssertEqual(ServiceCardView.summary(.ok(neutral, fetchedAt: now), display: display), "未检测到快照")
        XCTAssertTrue(ServiceCardView.hasVisibleSubscriptionBody(usage: neutral, display: display, fetcher: .antigravityLocal))

        // Codex 隐藏 5h + 周但保留 credits 时不误报「无可展示内容」
        var hideWindows = ServiceDisplayOptions()
        hideWindows.fiveHour = false
        hideWindows.weekly = false
        let codexWithCredits = Usage(
            plan: "Pro",
            windows: [
                UsageWindow(label: "5 小时", pct: 20, resetAt: now.addingTimeInterval(3600), kind: .fiveHour),
                UsageWindow(label: "周", pct: 63, resetAt: now.addingTimeInterval(5 * 86400), kind: .weekly)
            ],
            resetCredits: ResetCredits(availableCount: 1, applicableCount: 1, credits: [])
        )
        XCTAssertEqual(ServiceCardView.summary(.ok(codexWithCredits, fetchedAt: now), display: hideWindows), "重置券 1次")
        XCTAssertTrue(ServiceCardView.hasVisibleSubscriptionBody(usage: codexWithCredits, display: hideWindows, fetcher: .codexWham))

        let claudeNoCredits = Usage(plan: "Pro", windows: codexWithCredits.windows)
        XCTAssertEqual(ServiceCardView.summary(.ok(claudeNoCredits, fetchedAt: now), display: hideWindows), "无可展示内容")
        XCTAssertFalse(ServiceCardView.hasVisibleSubscriptionBody(usage: claudeNoCredits, display: hideWindows, fetcher: .claudeOAuth))

        // 周倒计时 >=24h 改 X天Y小时后
        XCTAssertEqual(TimeFmt.resetCountdown(now.addingTimeInterval(45 * 60), now: now), "重置 45m 后")
        XCTAssertEqual(TimeFmt.resetCountdown(now.addingTimeInterval(3 * 3600 + 20 * 60), now: now), "重置 3h 20m 后")
        XCTAssertEqual(TimeFmt.resetCountdown(now.addingTimeInterval(5 * 86400 + 14 * 3600 + 300), now: now), "重置 5天14小时后")
        XCTAssertNil(TimeFmt.resetCountdown(nil, now: now))
    }

    @MainActor func testRoutingCardViewStatesAndBalanceModelMaxHeight() {
        _ = NSApplication.shared
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let staleIso = Date(timeIntervalSince1970: 1_800_000_000 - 1_800).formatted(.iso8601)

        let geminiPool = RoutingPoolStatus(
            available: true, stale: false, tier: .normal, prevTier: nil, tierChangedAt: nil,
            rem5h: 80, reset5hAt: nil, unstarted5h: false, remWk: 92, resetWkAt: nil,
            elapsedWkPct: 21, paceRatio: 0.4
        )
        let claudePool = RoutingPoolStatus(
            available: true, stale: false, tier: .surplus, prevTier: nil, tierChangedAt: nil,
            rem5h: 100, reset5hAt: nil, unstarted5h: true, remWk: 99, resetWkAt: nil,
            elapsedWkPct: 52, paceRatio: 0.0
        )
        let codexBase = RoutingPoolStatus(
            available: true, stale: false, tier: .throttled, prevTier: nil, tierChangedAt: nil,
            rem5h: 55, reset5hAt: nil, unstarted5h: false, remWk: 37, resetWkAt: nil,
            elapsedWkPct: 19, paceRatio: 3.3
        )
        let codexPool = CodexRoutingPoolStatus(
            base: codexBase,
            primary: CodexPrimaryPoolInfo(shortId: "synA", serviceId: "codex-syn-a", isExactCurrent: true, plan: "Pro", resetCreditsApplicable: 1, earliestCreditExpiresAt: nil),
            bestBackup: CodexBackupPoolInfo(shortId: "synB", serviceId: "codex-syn-b", remWk: 98),
            healthyAccountCount: 2
        )

        XCTAssertEqual(RoutingCardView.formatFiveHourText(geminiPool), "5h剩80%")
        XCTAssertEqual(RoutingCardView.formatFiveHourText(claudePool), "5h未启")
        XCTAssertEqual(RoutingCardView.formatWeeklyText(codexPool.asPoolStatus), "周剩37%")
        XCTAssertEqual(RoutingCardView.formatPace(codexPool.paceRatio), "3.3x")

        let tasks = [
            RoutingTask(id: "T1", label: "核心工程开发", pool: "codex", model: "GPT-6.3 Astra", effort: "med", overflow: "切 #synB / Opus 5.5", note: "主号偏紧降 med"),
            RoutingTask(id: "T2", label: "架构规划/Spec", pool: "claude", model: "Opus 5.5", effort: "high", overflow: "Gemini Neon", note: "独立池充裕，可预热 5h 窗")
        ]
        let actions = [
            RoutingAction(kind: "switch_codex_backup", label: "切备用号 #synB（周剩 98%）", targetShortId: "synB", targetServiceId: "codex-syn-b")
        ]
        let snapshot = QuotaRoutingSnapshot(
            schemaVersion: 1,
            producer: "tokendeck-macos",
            generatedAt: staleIso,
            staleAfterSeconds: 900,
            sources: RoutingSources(antigravityObservedAt: staleIso, codexSyncedAt: staleIso, codexActiveDetected: true),
            pools: RoutingPools(gemini: geminiPool, claude: claudePool, codex: codexPool),
            routing: RoutingAdvice(headline: "Opus 充裕(5h未启) · Codex 偏紧可切 #synB", summary: "建议详情", actions: actions, tasks: tasks)
        )

        let collapsedHost = NSHostingView(rootView: RoutingCardView(
            snapshot: snapshot,
            collapsed: true,
            canSwitchAccount: { $0 == "codex-syn-b" },
            now: now
        ).frame(width: 326))
        let expandedHost = NSHostingView(rootView: RoutingCardView(
            snapshot: snapshot,
            collapsed: false,
            canSwitchAccount: { $0 == "codex-syn-b" },
            now: now
        ).frame(width: 326))
        let drawerOpenHost = NSHostingView(rootView: RoutingCardView(
            snapshot: snapshot,
            collapsed: false,
            initialDrawerExpanded: true,
            canSwitchAccount: { $0 == "codex-syn-b" },
            now: now
        ).frame(width: 326))

        XCTAssertLessThan(collapsedHost.fittingSize.height, 48)
        XCTAssertGreaterThan(expandedHost.fittingSize.height, collapsedHost.fittingSize.height)
        XCTAssertGreaterThan(drawerOpenHost.fittingSize.height, expandedHost.fittingSize.height)

        // 全池不可用自动隐藏不占位
        let emptySnapshot = QuotaRoutingSnapshot(
            schemaVersion: 1,
            producer: "tokendeck-macos",
            generatedAt: staleIso,
            staleAfterSeconds: 900,
            sources: RoutingSources(antigravityObservedAt: nil, codexSyncedAt: nil, codexActiveDetected: false),
            pools: RoutingPools(gemini: .unavailable, claude: .unavailable, codex: .unavailable),
            routing: RoutingAdvice(headline: "", summary: "", actions: [], tasks: [])
        )
        let hiddenHost = NSHostingView(rootView: RoutingCardView(snapshot: emptySnapshot, collapsed: false, now: now).frame(width: 326))
        XCTAssertEqual(hiddenHost.fittingSize.height, 0, accuracy: 0.5)

        // 余额模型列表展开时受 maxHeight: 260 约束防无限撑高
        let manyModels = (0..<60).map { ModelEntry(name: "model-\($0)", vendor: "Vendor\($0 % 20)") }
        let balanceInfo = BalanceInfo(balance: 12.5, used: 3.2, currency: "$", requestCount: 100, models: manyModels)
        let balanceHost = NSHostingView(rootView: BalanceCardBody(info: balanceInfo, accent: Theme.phanRouter, forceExpand: true).frame(width: 300))
        XCTAssertLessThan(balanceHost.fittingSize.height, 420)

        // 渲染 RoutingCard（折叠/展开/抽屉）与 Antigravity 5h 未启动卡用于视觉验证
        let agyClaudeRuntime = ServiceRuntime(
            config: ServiceConfig(id: "antigravity-claude", title: "AGY Claude", accent: "#E88B6B", category: .subscription, fetcher: .antigravityLocal),
            status: .ok(Usage(plan: "Opus 5.5 独立池", windows: [
                UsageWindow(label: "5 小时", pct: 0, resetAt: nil, kind: .fiveHour),
                UsageWindow(label: "周", pct: 1, resetAt: now.addingTimeInterval(3 * 86400 + 7 * 3600), kind: .weekly)
            ]), fetchedAt: now)
        )
        let previewStack = VStack(alignment: .leading, spacing: 10) {
            RoutingCardView(snapshot: snapshot, collapsed: true, canSwitchAccount: { $0 == "codex-syn-b" }, now: now)
            RoutingCardView(snapshot: snapshot, collapsed: false, canSwitchAccount: { $0 == "codex-syn-b" }, now: now)
            RoutingCardView(snapshot: snapshot, collapsed: false, initialDrawerExpanded: true, canSwitchAccount: { $0 == "codex-syn-b" }, now: now)
            ServiceCardView(runtime: agyClaudeRuntime)
        }
        .frame(width: 326)
        .padding(12)
        .background(Color(white: 0.12))
        .preferredColorScheme(.dark)
        let previewHost = NSHostingView(rootView: previewStack)
        let previewSize = previewHost.fittingSize
        previewHost.frame = NSRect(origin: .zero, size: previewSize)
        previewHost.layoutSubtreeIfNeeded()
        if let bmp = previewHost.bitmapImageRepForCachingDisplay(in: previewHost.bounds) {
            previewHost.cacheDisplay(in: previewHost.bounds, to: bmp)
            let dir = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent(".build/card-drag-reorder-validation")
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            if let finalPng = bmp.representation(using: .png, properties: [:]) {
                try? finalPng.write(to: dir.appendingPathComponent("routing-and-agy-preview.png"))
            }
        }
    }
}
