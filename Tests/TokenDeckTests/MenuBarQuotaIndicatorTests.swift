import XCTest
import AppKit
@testable import TokenDeck

final class MenuBarQuotaIndicatorTests: XCTestCase {
    private typealias Indicator = MenuBarQuotaIndicator

    private func runtime(_ id: String = "card", fetcher: FetcherKind = .claudeOAuth, category: BillingCategory = .subscription,
                         display: ServiceDisplayOptions = .all, status: ServiceStatus) -> ServiceRuntime {
        ServiceRuntime(config: ServiceConfig(id: id, title: "Card " + id, accent: "#000000", category: category,
                                             fetcher: fetcher, display: display), status: status)
    }

    private func windows(_ five: Double, _ week: Double) -> Usage {
        Usage(windows: [UsageWindow(label: "5 小时", pct: five, resetAt: nil),
                        UsageWindow(label: "周", pct: week, resetAt: nil)])
    }

    private func project(_ runtime: ServiceRuntime?, refreshing: Set<String> = [],
                         alert: Indicator.Alert = .init(cardID: nil, count: 0, severity: nil)) -> Indicator.Indicator {
        Indicator.project(first: runtime, refreshingServiceIDs: refreshing, alert: alert)
    }

    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    func testPicksHighestVisibleWindowAndKeepsEarlierOnTie() {
        let max = project(runtime(status: .ok(windows(30, 70), fetchedAt: now)))
        XCTAssertEqual(max.kind, .needle(fraction: 0.7, rawPercent: 70))
        XCTAssertTrue(max.metricKey!.contains("weekly"))
        let tie = project(runtime(status: .ok(windows(50, 50), fetchedAt: now)))
        XCTAssertTrue(tie.metricKey!.contains("fiveHour"))
        var display = ServiceDisplayOptions.all
        display.weekly = false
        display.updatedAt = false
        let hidden = project(runtime(display: display, status: .ok(windows(30, 70), fetchedAt: now)))
        XCTAssertEqual(hidden.kind, .needle(fraction: 0.3, rawPercent: 30))
        XCTAssertFalse(hidden.tooltip.contains("70"))
        XCTAssertFalse(hidden.accessibilityText.contains("70"))
    }

    func testOutOfRangeClampsNeedleAndKeepsRawValue() {
        let over = project(runtime(status: .ok(windows(130, 10), fetchedAt: now)))
        XCTAssertEqual(over.kind, .needle(fraction: 1, rawPercent: 130))
        XCTAssertTrue(over.tooltip.contains("130%"))
        let under = project(runtime(status: .ok(windows(-5, -10), fetchedAt: now)))
        XCTAssertEqual(under.kind, .needle(fraction: 0, rawPercent: -5))
        XCTAssertTrue(under.tooltip.contains("-5%"))
    }

    func testNonFiniteCandidatesFallBackOrShowNothing() {
        let fallback = project(runtime(status: .ok(windows(.nan, 40), fetchedAt: now)))
        XCTAssertEqual(fallback.kind, .needle(fraction: 0.4, rawPercent: 40))
        let none = project(runtime(status: .ok(windows(.infinity, .nan), fetchedAt: now)))
        XCTAssertEqual(none.kind, .none)
        XCTAssertTrue(none.tooltip.contains("数据异常"))
    }

    private func phanthy(_ pools: [EnvironmentQuota], display: ServiceDisplayOptions = .all) -> ServiceRuntime {
        runtime("phanthy-code", fetcher: .phanthyCode, category: .apiUsage, display: display,
                status: .ok(Usage(apiInfo: APIInfo(balances: nil, isAvailable: nil, models: nil, quotas: pools)), fetchedAt: now))
    }

    private func pool(_ id: String, used: Double, remaining: Double, total: Double) -> EnvironmentQuota {
        EnvironmentQuota(id: id, name: id, used: used, remaining: remaining, total: total, resetsAt: "2026-10-23T00:00:00Z")
    }

    func testPhanthyUsesRawUsedOverTotalPerPoolOnlyWhenBothVisible() {
        let pools = [pool("cloud", used: 30, remaining: 70, total: 100), pool("local", used: 150, remaining: 0, total: 100)]
        let both = project(phanthy(pools))
        XCTAssertEqual(both.kind, .needle(fraction: 1, rawPercent: 150))
        XCTAssertEqual(both.metricKey, "pool:local")
        let invalid = project(phanthy([pool("cloud", used: 30, remaining: 70, total: 0), pool("local", used: 20, remaining: 80, total: 100)]))
        XCTAssertEqual(invalid.kind, .needle(fraction: 0.2, rawPercent: 20))
        for hide in [DisplayContent.used, .balance] {
            var display = ServiceDisplayOptions.all
            display.updatedAt = false
            display.set(hide, enabled: false)
            let partial = project(phanthy(pools, display: display))
            guard case .dash = partial.kind else { return XCTFail("Hidden field must not yield a ratio") }
            XCTAssertFalse(partial.tooltip.contains("%"))
            XCTAssertFalse(partial.accessibilityText.contains(hide == .used ? "150" : "70"))
            XCTAssertFalse(partial.tooltip.contains(hide == .used ? "150" : "70"))
        }
        var none = ServiceDisplayOptions.all
        none.updatedAt = false
        none.balance = false
        none.used = false
        let hidden = project(phanthy(pools, display: none))
        XCTAssertEqual(hidden.kind, .none)
        for text in ["30", "70", "150"] { XCTAssertFalse(hidden.tooltip.contains(text)); XCTAssertFalse(hidden.accessibilityText.contains(text)) }
    }

    private func router(_ info: OpenRouterInfo, display: ServiceDisplayOptions = .all) -> ServiceRuntime {
        runtime("openrouter", fetcher: .openRouter, category: .apiUsage, display: display,
                status: .ok(Usage(apiInfo: APIInfo(balances: nil, isAvailable: nil, models: nil, openRouter: info)), fetchedAt: now))
    }

    func testOpenRouterKeyIgnoresCumulativeUsedAndAccountHasNoRatio() {
        let key = project(router(OpenRouterInfo(scope: .key, used: 999, remaining: 25, limit: 100, reset: "monthly")))
        XCTAssertEqual(key.kind, .needle(fraction: 0.75, rawPercent: 75))
        XCTAssertEqual(key.metricKey, "openrouter:key")
        let other = project(router(OpenRouterInfo(scope: .key, used: 1, remaining: 25, limit: 100, reset: nil)))
        XCTAssertEqual(other.kind, key.kind)
        for bad in [OpenRouterInfo(scope: .key, used: 0, remaining: nil, limit: 100, reset: nil),
                    OpenRouterInfo(scope: .key, used: 0, remaining: 5, limit: 0, reset: nil),
                    OpenRouterInfo(scope: .key, used: 0, remaining: .nan, limit: 10, reset: nil),
                    OpenRouterInfo(scope: .key, used: 0, remaining: -Double.greatestFiniteMagnitude,
                                   limit: .leastNonzeroMagnitude, reset: nil)] {
            let invalid = project(router(bad))
            XCTAssertEqual(invalid.kind, .none)
            for text in [invalid.tooltip, invalid.accessibilityText] {
                XCTAssertFalse(text.lowercased().contains("inf"))
                XCTAssertFalse(text.lowercased().contains("nan"))
            }
        }
        let account = project(router(OpenRouterInfo(scope: .account, used: 3, remaining: 12.5, limit: nil, reset: nil)))
        XCTAssertEqual(account.kind, .dash("账户余 $12.50"))
        XCTAssertTrue(account.tooltip.contains("12.50"))
        var display = ServiceDisplayOptions.all
        display.balance = false
        let hidden = project(router(OpenRouterInfo(scope: .key, used: 999, remaining: 25, limit: 100, reset: nil), display: display))
        guard case .dash(let text) = hidden.kind else { return XCTFail("Expected used-only dash") }
        XCTAssertFalse(text.contains("25"))
        XCTAssertFalse(hidden.tooltip.contains("75"))
    }

    func testBalanceAndCreditsShowDashWithRealValue() {
        let codex = runtime("codex-a", fetcher: .codexWham, status: .ok(Usage(codexCredits: CodexCredits(balance: 42, unlimited: false)), fetchedAt: now))
        let credits = project(codex)
        guard case .dash(let text) = credits.kind else { return XCTFail("Expected credits dash") }
        XCTAssertTrue(text.contains("42"))
        let api = runtime("phanrouter", fetcher: .newAPI, category: .apiUsage,
                          status: .ok(Usage(balance: BalanceInfo(balance: 8.5, used: 3, currency: "$", requestCount: nil, models: [])), fetchedAt: now))
        XCTAssertEqual(project(api).kind, .dash("余 $8.50"))
        let windowsWin = project(runtime("codex-b", fetcher: .codexWham,
            status: .ok(Usage(windows: windows(20, 10).windows, codexCredits: CodexCredits(balance: 5, unlimited: false)), fetchedAt: now)))
        XCTAssertEqual(windowsWin.kind, .needle(fraction: 0.2, rawPercent: 20))
    }

    func testEmptyLoadingErrorAndHiddenHaveNoNeedleAndOnlyFirstCard() {
        XCTAssertEqual(project(nil).kind, .none)
        XCTAssertNil(project(nil).cardID)
        XCTAssertEqual(project(runtime(status: .loading)).kind, .none)
        let error = project(runtime(status: .error("失败")))
        XCTAssertEqual(error.kind, .none)
        XCTAssertEqual(error.cardID, "card")
        var display = ServiceDisplayOptions.all
        display.fiveHour = false
        display.weekly = false
        display.updatedAt = false
        let hidden = project(runtime(display: display, status: .ok(windows(33, 44), fetchedAt: now)),
                             alert: .init(cardID: "card", count: 1, severity: .critical))
        XCTAssertEqual(hidden.kind, .none)
        for text in ["33", "44"] { XCTAssertFalse(hidden.tooltip.contains(text)); XCTAssertFalse(hidden.accessibilityText.contains(text)) }
        XCTAssertTrue(hidden.tooltip.contains("首卡告警：1"))
    }

    func testCachedRefreshingAndTimeState() {
        let cachedAt = now.addingTimeInterval(-600)
        let cached = project(runtime(status: .stale(windows(40, 10), cachedAt: cachedAt, error: "x")))
        XCTAssertEqual(cached.freshness, .cached(cachedAt))
        XCTAssertEqual(cached.kind, .needle(fraction: 0.4, rawPercent: 40))
        XCTAssertTrue(cached.tooltip.contains("缓存于 " + TimeFmt.hm(cachedAt)!))
        let refreshing = project(runtime(status: .ok(windows(40, 10), fetchedAt: now)), refreshing: ["card"])
        XCTAssertTrue(refreshing.isRefreshing)
        XCTAssertEqual(refreshing.kind, .needle(fraction: 0.4, rawPercent: 40))
        XCTAssertTrue(refreshing.tooltip.contains("刷新中"))
        XCTAssertFalse(project(runtime(status: .ok(windows(40, 10), fetchedAt: now)), refreshing: ["other"]).isRefreshing)
    }

    func testAlertForAnotherCardCountsAsZeroAndTextIsItemized() {
        let card = runtime(status: .ok(windows(90, 10), fetchedAt: now))
        let stale = project(card, alert: .init(cardID: "other", count: 2, severity: .critical))
        XCTAssertEqual(stale.alertCount, 0)
        XCTAssertNil(stale.severity)
        let own = project(card, alert: .init(cardID: "card", count: 1, severity: .warning))
        XCTAssertEqual(own.alertCount, 1)
        XCTAssertEqual(own.severity, .warning)
        for text in [own.tooltip, own.accessibilityText] {
            for part in ["首卡：Card card", "指标：5 小时 已用 90%", "状态：最新", "首卡告警：1", "橙"] {
                XCTAssertTrue(text.contains(part), part)
            }
        }
    }

    func testShouldAnimateOnlyForFreshDataOnSameCard() {
        let a = project(runtime(status: .ok(windows(20, 10), fetchedAt: now)))
        let b = project(runtime(status: .ok(windows(60, 10), fetchedAt: now.addingTimeInterval(60))))
        XCTAssertTrue(Indicator.shouldAnimate(prev: a, next: b, reduceMotion: false))
        XCTAssertFalse(Indicator.shouldAnimate(prev: a, next: b, reduceMotion: true))
        XCTAssertFalse(Indicator.shouldAnimate(prev: nil, next: b, reduceMotion: false))
        let other = project(runtime("x", status: .ok(windows(60, 10), fetchedAt: now.addingTimeInterval(60))))
        XCTAssertFalse(Indicator.shouldAnimate(prev: a, next: other, reduceMotion: false))
        // Same fetch time with a different value is a configuration change.
        var display = ServiceDisplayOptions.all
        display.fiveHour = false
        let config = project(runtime(display: display, status: .ok(windows(20, 10), fetchedAt: now)))
        XCTAssertFalse(Indicator.shouldAnimate(prev: a, next: config, reduceMotion: false))
        let cached = project(runtime(status: .stale(windows(60, 10), cachedAt: now.addingTimeInterval(60), error: "x")))
        XCTAssertFalse(Indicator.shouldAnimate(prev: a, next: cached, reduceMotion: false))
        let dash = project(runtime("codex-a", fetcher: .codexWham, status: .ok(Usage(codexCredits: CodexCredits(balance: 1, unlimited: false)), fetchedAt: now)))
        XCTAssertFalse(Indicator.shouldAnimate(prev: dash, next: b, reduceMotion: false))
        XCTAssertFalse(Indicator.shouldAnimate(prev: a, next: project(runtime(status: .loading)), reduceMotion: false))
        // A new fetch that changes which window is highest may still turn.
        let switched = project(runtime(status: .ok(windows(10, 80), fetchedAt: now.addingTimeInterval(120))))
        XCTAssertTrue(Indicator.shouldAnimate(prev: b, next: switched, reduceMotion: false))
    }

    func testRunningAnimationSurvivesSameTargetSideUpdates() {
        let a = project(runtime(status: .ok(windows(20, 10), fetchedAt: now)))
        let b = project(runtime(status: .ok(windows(60, 10), fetchedAt: now.addingTimeInterval(60))))
        XCTAssertEqual(Indicator.transition(prev: a, next: b, animating: false, reduceMotion: false), .animate)
        // Badge, refreshing and tooltip changes on the same target keep the running animation.
        let badge = project(runtime(status: .ok(windows(60, 10), fetchedAt: now.addingTimeInterval(60))),
                            alert: .init(cardID: "card", count: 1, severity: .critical))
        let refreshing = project(runtime(status: .ok(windows(60, 10), fetchedAt: now.addingTimeInterval(60))), refreshing: ["card"])
        for side in [badge, refreshing] {
            XCTAssertNotEqual(side, b)
            XCTAssertEqual(Indicator.transition(prev: b, next: side, animating: true, reduceMotion: false), .keep)
            XCTAssertEqual(Indicator.transition(prev: b, next: side, animating: false, reduceMotion: false), .jump)
            XCTAssertEqual(Indicator.transition(prev: b, next: side, animating: true, reduceMotion: true), .jump)
        }
        let newer = project(runtime(status: .ok(windows(90, 10), fetchedAt: now.addingTimeInterval(90))))
        XCTAssertEqual(Indicator.transition(prev: b, next: newer, animating: true, reduceMotion: false), .animate)
        var display = ServiceDisplayOptions.all
        display.fiveHour = false
        let config = project(runtime(display: display, status: .ok(windows(60, 10), fetchedAt: now.addingTimeInterval(60))))
        XCTAssertEqual(Indicator.transition(prev: b, next: config, animating: true, reduceMotion: false), .jump)
        let other = project(runtime("x", status: .ok(windows(60, 10), fetchedAt: now.addingTimeInterval(60))))
        XCTAssertEqual(Indicator.transition(prev: b, next: other, animating: true, reduceMotion: false), .jump)
        XCTAssertEqual(Indicator.transition(prev: b, next: project(runtime(status: .loading)), animating: true, reduceMotion: false), .jump)
        // Same angle but switching to cached data must update immediately.
        let cached = project(runtime(status: .stale(windows(60, 10), cachedAt: now.addingTimeInterval(60), error: "x")))
        XCTAssertEqual(Indicator.transition(prev: b, next: cached, animating: true, reduceMotion: false), .jump)
        // Same fetch time and same ratio, but hiding 5h moves the metric to weekly.
        let both = project(runtime(status: .ok(windows(60, 60), fetchedAt: now.addingTimeInterval(60))))
        let weeklyOnly = project(runtime(display: display, status: .ok(windows(60, 60), fetchedAt: now.addingTimeInterval(60))))
        XCTAssertEqual(Self.fraction(both), Self.fraction(weeklyOnly))
        XCTAssertNotEqual(both.metricKey, weeklyOnly.metricKey)
        XCTAssertEqual(Indicator.transition(prev: both, next: weeklyOnly, animating: true, reduceMotion: false), .jump)
        // Both clamp to the right endpoint, but the raw value changed.
        let over120 = project(runtime(status: .ok(windows(120, 10), fetchedAt: now.addingTimeInterval(60))))
        let over130 = project(runtime(status: .ok(windows(130, 10), fetchedAt: now.addingTimeInterval(60))))
        XCTAssertEqual(Self.fraction(over120), Self.fraction(over130))
        XCTAssertEqual(Indicator.transition(prev: over120, next: over130, animating: true, reduceMotion: false), .jump)
    }

    // 补充证据：离屏原生绘制，不等同于真实菜单栏观察。
    @MainActor func testStatusImageCanvasShiftAndOffscreenExport() throws {
        _ = NSApplication.shared
        let base = project(runtime(status: .ok(windows(50, 10), fetchedAt: now)))
        let alert = project(runtime(status: .ok(windows(50, 10), fetchedAt: now)),
                            alert: .init(cardID: "card", count: 1, severity: .critical))
        let plain = MenuBarController.statusImage(base, fraction: 0.5)
        XCTAssertEqual(plain.size, NSSize(width: 18, height: 18))
        XCTAssertTrue(plain.isTemplate)
        let badged = MenuBarController.statusImage(alert, fraction: 0.5)
        XCTAssertEqual(badged.size, NSSize(width: 24, height: 18))
        XCTAssertFalse(badged.isTemplate)

        func bitmap(_ image: NSImage, scale: Int) throws -> NSBitmapImageRep {
            let rep = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(image.size.width) * scale,
                pixelsHigh: Int(image.size.height) * scale, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
            rep.size = image.size
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
            NSAppearance(named: .aqua)!.performAsCurrentDrawingAppearance {
                image.draw(in: NSRect(origin: .zero, size: image.size))
            }
            NSGraphicsContext.restoreGraphicsState()
            return rep
        }
        // Lowest ink row in top-down pixels. The gauge is shifted up 1.5pt, so the
        // center dot's bottom edge lands at y=13.5; without the shift it lands at y=15.0.
        func lowestInk(_ rep: NSBitmapImageRep, maxX: Int) -> Int? {
            for y in stride(from: rep.pixelsHigh - 1, through: 0, by: -1) {
                for x in 0..<min(maxX, rep.pixelsWide) where (rep.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.3 { return y }
            }
            return nil
        }
        func highestInk(_ rep: NSBitmapImageRep, from minX: Int) -> Int? {
            for y in 0..<rep.pixelsHigh {
                for x in minX..<rep.pixelsWide where (rep.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.3 { return y }
            }
            return nil
        }
        for flipped in [false, true] {
            let rep = try bitmap(MenuBarController.statusImage(base, fraction: 0.5, flipped: flipped), scale: 2)
            let bottom = try XCTUnwrap(lowestInk(rep, maxX: 36))
            XCTAssertEqual(Double(bottom) / 2, 13.5, accuracy: 0.5, "flipped \(flipped)")
            let badgeRep = try bitmap(MenuBarController.statusImage(alert, fraction: 0.5, flipped: flipped), scale: 2)
            // Badge stays at the original 13…23 × top 1…11 position regardless of the gauge shift.
            XCTAssertEqual(Double(try XCTUnwrap(highestInk(badgeRep, from: 40))) / 2, 1, accuracy: 0.6, "flipped \(flipped)")
        }

        let directory = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("agent-coops/tasks/menu-bar-quota-indicator/evidence/offscreen")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let cached = project(runtime(status: .stale(windows(80, 10), cachedAt: now, error: "x")))
        let dash = project(runtime("codex-a", fetcher: .codexWham, status: .ok(Usage(codexCredits: CodexCredits(balance: 3, unlimited: false)), fetchedAt: now)))
        let warning = project(runtime(status: .ok(windows(10, 90), fetchedAt: now)), alert: .init(cardID: "card", count: 1, severity: .warning))
        let samples: [(String, MenuBarQuotaIndicator.Indicator)] = [
            ("needle", base), ("cached", cached), ("dash", dash), ("none", project(nil)),
            ("alert-red", alert), ("alert-orange", warning)]
        for (name, sample) in samples {
            for scale in [1, 2] {
                let rep = try bitmap(MenuBarController.statusImage(sample, fraction: Self.fraction(sample)), scale: scale)
                try XCTUnwrap(rep.representation(using: .png, properties: [:]))
                    .write(to: directory.appendingPathComponent("\(name)@\(scale)x.png"))
            }
        }
    }

    private static func fraction(_ indicator: MenuBarQuotaIndicator.Indicator) -> Double? {
        if case .needle(let fraction, _) = indicator.kind { return fraction }
        return nil
    }
}
