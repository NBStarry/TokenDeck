import XCTest
import SwiftUI
@testable import TokenDeck

final class CardCollapseTests: XCTestCase {
    private func isolatedDefaults() throws -> UserDefaults {
        let prefix = "tokendeck-typography-test-"
        let name = prefix + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        XCTAssertTrue((defaults.persistentDomain(forName: name) ?? [:]).isEmpty)
        let marker = "isolation-" + UUID().uuidString
        defaults.set(marker, forKey: marker)
        XCTAssertTrue(defaults.synchronize())
        XCTAssertEqual(defaults.persistentDomain(forName: name)?[marker] as? String, marker)
        XCTAssertEqual(UserDefaults(suiteName: name)?.string(forKey: marker), marker)
        XCTAssertNil(UserDefaults.standard.object(forKey: marker))
        defaults.removeObject(forKey: marker)
        addTeardownBlock {
            guard name.hasPrefix(prefix), UUID(uuidString: String(name.dropFirst(prefix.count))) != nil else {
                XCTFail("Refuse to clean an unowned preference domain"); return
            }
            let owned = try XCTUnwrap(UserDefaults(suiteName: name))
            owned.removePersistentDomain(forName: name)
            XCTAssertTrue(owned.synchronize())
            XCTAssertTrue((owned.persistentDomain(forName: name) ?? [:]).isEmpty)
        }
        print("ISOLATED_PREFERENCE_SUITE " + name)
        return defaults
    }

    @MainActor private func renderTypography(_ runtime: ServiceRuntime, defaults: UserDefaults, width: CGFloat, name: String) throws -> NSBitmapImageRep {
        let host = NSHostingView(rootView: ServiceCardView(runtime: runtime, onRefresh: {}, defaults: defaults).frame(width: width))
        let size = host.fittingSize
        host.frame = NSRect(origin: .zero, size: size)
        host.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        bitmap.size = size // Preserve measured host points for independent x/y pixel-to-point conversion.
        let run = ProcessInfo.processInfo.environment["TOKENDECK_TYPOGRAPHY_RUN"] ?? UUID().uuidString
        let directory = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent(".build/collapsed-typography-renders/" + run)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: directory.appendingPathComponent(name + ".png"))
        XCTAssertEqual(size.width, width, accuracy: 0.01)
        if defaults.bool(forKey: "cardCollapsed." + runtime.config.id) { XCTAssertEqual(size.height, 42, accuracy: 0.01) }
        return bitmap
    }

    private func inkBounds(_ bitmap: NSBitmapImageRep, color: Color) throws -> CGRect? {
        let target = try XCTUnwrap(NSColor(color).usingColorSpace(bitmap.colorSpace))
        var xs: [Int] = [], ys: [Int] = []
        for y in 0..<bitmap.pixelsHigh {
            for x in 0..<bitmap.pixelsWide {
                guard let pixel = bitmap.colorAt(x: x, y: y), pixel.alphaComponent > 0.5,
                      abs(pixel.redComponent - target.redComponent) < 0.03,
                      abs(pixel.greenComponent - target.greenComponent) < 0.03,
                      abs(pixel.blueComponent - target.blueComponent) < 0.03 else { continue }
                xs.append(x); ys.append(y)
            }
        }
        guard let minX = xs.min(), let maxX = xs.max(), let minY = ys.min(), let maxY = ys.max() else { return nil }
        return CGRect(x: minX, y: minY, width: maxX - minX + 1, height: maxY - minY + 1)
    }

    @MainActor func testCollapsedHeaderPreservesBrandInkAndQuotaColor() throws {
        _ = NSApplication.shared
        let defaults = try isolatedDefaults()
        let id = "typography-red-" + UUID().uuidString
        let quota = EnvironmentQuota(id: "cloud_desktop", name: "云", used: 34.5, remaining: 65.5, total: 100, resetsAt: "")
        let runtime = ServiceRuntime(config: ServiceConfig(id: id, title: "Phanthy Code", accent: "#abcdef", category: .apiUsage, fetcher: .phanthyCode),
            status: .ok(Usage(apiInfo: APIInfo(balances: nil, isAvailable: nil, models: nil, quotas: [quota])), fetchedAt: Date()))
        let expanded = try renderTypography(runtime, defaults: defaults, width: 326, name: "brand-expanded")
        defaults.set(true, forKey: "cardCollapsed." + id)
        let collapsed = try renderTypography(runtime, defaults: defaults, width: 326, name: "brand-collapsed")
        let brand = Theme.brandColor(.phanthyCode, fallback: "#abcdef")
        let expandedInk = try XCTUnwrap(inkBounds(expanded, color: brand))
        let collapsedInk = try XCTUnwrap(inkBounds(collapsed, color: brand))
        XCTAssertEqual(collapsedInk.width, expandedInk.width, accuracy: 1, "Title must retain expanded 14pt ink width")
        XCTAssertNotNil(try inkBounds(collapsed, color: Theme.barColor(34.5)), "Collapsed percentage must retain green semantic ink")
    }

    // Compare the same leading glyph mask, never the entire title's lower ink edge.
    private func titlePrefixMask(_ bitmap: NSBitmapImageRep, width: CGFloat) throws -> (x: CGFloat, y: CGFloat, mask: Set<Int>) {
        let scale = CGFloat(bitmap.pixelsWide) / width
        let yScale = CGFloat(bitmap.pixelsHigh) / bitmap.size.height
        let white = try XCTUnwrap(NSColor(Color.white).usingColorSpace(bitmap.colorSpace))
        func ink(_ x: Int, _ y: Int) -> Bool {
            guard let c = bitmap.colorAt(x: x, y: y) else { return false }
            return abs(c.redComponent - white.redComponent) < 0.03 && abs(c.greenComponent - white.greenComponent) < 0.03 && abs(c.blueComponent - white.blueComponent) < 0.03
        }
        let xs = Int(8 * scale)..<Int(40 * scale)
        let ys = Int(8 * yScale)..<Int(39 * yScale)
        let left = try XCTUnwrap(xs.first { x in ys.contains { ink(x, $0) } })
        let glyphWidth = Int(30 * scale)
        let top = try XCTUnwrap(ys.first { y in (left..<(left + glyphWidth)).contains { ink($0, y) } })
        var mask: Set<Int> = []
        for y in top..<Int(39 * yScale) {
            for x in left..<(left + glyphWidth) where ink(x, y) {
                mask.insert((y - top) * glyphWidth + x - left)
            }
        }
        return (CGFloat(left) / scale, CGFloat(top) / yScale, mask)
    }

    @MainActor private func accountFixture(_ title: String, percent: Double = 99.9, current: Bool = true,
                                           display: ServiceDisplayOptions = .init()) -> ServiceRuntime {
        let config = ServiceConfig(id: "header-v4-" + UUID().uuidString, title: title, accent: "#614AFC", category: .subscription, fetcher: .codexWham, display: display)
        let usage = Usage(windows: [UsageWindow(label: "5小时", pct: percent, resetAt: nil), UsageWindow(label: "周", pct: percent, resetAt: nil)])
        return ServiceRuntime(config: config, status: .stale(usage, cachedAt: nil, error: "synthetic"), isCurrentAccount: current)
    }

    @MainActor func testHeaderPrefixGlyphPositionIsStableAcrossCollapse() throws {
        _ = NSApplication.shared
        let defaults = try isolatedDefaults()
        for width in [320.0, 326.0, 360.0] {
            let runtime = accountFixture("Codex · 北桥项目开发验证账号")
            let expanded = try renderTypography(runtime, defaults: defaults, width: width, name: "anchor-expanded-\(Int(width))")
            defaults.set(true, forKey: "cardCollapsed." + runtime.config.id)
            let collapsed = try renderTypography(runtime, defaults: defaults, width: width, name: "anchor-collapsed-\(Int(width))")
            let before = try titlePrefixMask(expanded, width: width)
            let after = try titlePrefixMask(collapsed, width: width)
            XCTAssertEqual(before.mask, after.mask, "The common leading glyph shape must match before measuring translation")
            XCTAssertEqual(after.x, before.x, accuracy: 0.5, "Title local left anchor in points")
            XCTAssertEqual(after.y, before.y, accuracy: 0.5, "Vertical translation of identical prefix mask in points")
            print("HEADER_GLYPH_TRANSLATION width=\(width) scale=\(Double(collapsed.pixelsWide) / width) dx=\(after.x-before.x) dy=\(after.y-before.y)")
        }
    }

    private func accountInkDifference(_ first: NSBitmapImageRep, _ second: NSBitmapImageRep, width: CGFloat) -> Int {
        let scale = CGFloat(first.pixelsWide) / width
        let yScale = CGFloat(first.pixelsHigh) / first.size.height
        var changed = 0
        // Upper account glyph ink excludes ellipsis dots: truncation can shift dots even when the changed character is absent.
        for y in Int(10 * yScale)..<Int(22 * yScale) {
            for x in Int(69 * scale)..<Int(105 * scale) {
                guard let a = first.colorAt(x: x, y: y), let b = second.colorAt(x: x, y: y) else { continue }
                if abs(a.redComponent - b.redComponent) + abs(a.greenComponent - b.greenComponent) + abs(a.blueComponent - b.blueComponent) > 0.15 { changed += 1 }
            }
        }
        return changed
    }

    @MainActor func testCollapsedAccountRetainsSecondChineseAndThirdLatinGlyph() throws {
        _ = NSApplication.shared
        let defaults = try isolatedDefaults()
        for width in [320.0, 326.0, 360.0] {
            for percent in [99.9, 100.0] {
                for (label, first, second) in [
                    ("chinese", "Codex · 北桥项目开发验证账号", "Codex · 北山项目开发验证账号"),
                    ("latin", "Codex · abCdefghijklmnopqrstuvwxyz@example.test", "Codex · abWdefghijklmnopqrstuvwxyz@example.test")
                ] {
                    var images: [NSBitmapImageRep] = []
                    for (index, title) in [first, second].enumerated() {
                        let runtime = accountFixture(title, percent: percent)
                        defaults.set(true, forKey: "cardCollapsed." + runtime.config.id)
                        images.append(try renderTypography(runtime, defaults: defaults, width: width, name: "prefix-\(label)-\(percent)-\(Int(width))-\(index)"))
                    }
                    let difference = accountInkDifference(images[0], images[1], width: width)
                    XCTAssertGreaterThan(difference, 0, "\(label) must show the second Chinese or third Latin character, not just Codex/ellipsis")
                    print("HEADER_ACCOUNT_DIFFERENCE \(label) width=\(width) percent=\(percent) pixels=\(difference)")
                }
            }
        }
    }

    @MainActor func testAccountTitleVariantsAndStatesAtAllWidths() throws {
        _ = NSApplication.shared
        let defaults = try isolatedDefaults()
        let titles = [
            ("short", "Codex · 北桥"), ("literal-dot", "Codex · 北·桥"),
            ("duplicate", "Codex · 北桥（abc123）"), ("unsaved", "Codex · 北桥（未保存）"),
            ("fallback", "Codex · Codex 账号 abc123"), ("no-account", "Codex")
        ]
        for width in [320.0, 326.0, 360.0] {
            for (name, title) in titles {
                for current in [false, true] where title != "Codex" || !current {
                    let runtime = accountFixture(title, current: current)
                    defaults.set(true, forKey: "cardCollapsed." + runtime.config.id)
                    _ = try renderTypography(runtime, defaults: defaults, width: width, name: "account-\(name)-\(current)-\(Int(width))")
                }
            }
            let unknown = Usage(windows: [UsageWindow(label: "5小时", pct: .nan, resetAt: nil), UsageWindow(label: "周", pct: .infinity, resetAt: nil)])
            let normal = Usage(windows: [UsageWindow(label: "5小时", pct: 99.9, resetAt: nil), UsageWindow(label: "周", pct: 100, resetAt: nil)])
            let states: [(String, ServiceStatus, ServiceDisplayOptions)] = [
                ("loading", .loading, .init()), ("error", .error("synthetic"), .init()),
                ("unknown", .ok(unknown, fetchedAt: Date()), .init()),
                ("hidden", .ok(normal, fetchedAt: Date()), .init(fiveHour: false, weekly: false)),
                ("single", .ok(normal, fetchedAt: Date()), .init(weekly: false))
            ]
            for (name, status, display) in states {
                let base = accountFixture("Codex · 北桥项目开发验证账号", display: display)
                let runtime = ServiceRuntime(config: base.config, status: status, isCurrentAccount: true)
                defaults.set(true, forKey: "cardCollapsed." + runtime.config.id)
                _ = try renderTypography(runtime, defaults: defaults, width: width, name: "account-state-\(name)-\(Int(width))")
            }
        }
    }

    @MainActor func testHeaderWidthBudgetReferences() throws {
        _ = NSApplication.shared
        func measure<V: View>(_ view: V, name: String) throws -> CGFloat {
            let host = NSHostingView(rootView: view.background(Theme.cardBg))
            let size = host.fittingSize
            host.frame = NSRect(origin: .zero, size: size)
            host.layoutSubtreeIfNeeded()
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let run = ProcessInfo.processInfo.environment["TOKENDECK_TYPOGRAPHY_RUN"] ?? UUID().uuidString
            let directory = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent(".build/collapsed-typography-renders/" + run)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: directory.appendingPathComponent(name + ".png"))
            return size.width
        }
        let current = try measure(Text("当前").font(.system(size: 9)).foregroundColor(.white).fixedSize(), name: "reference-current")
        let chinese = try measure(Text("Codex · 北桥…").font(.system(size: 14, weight: .semibold)).foregroundColor(.white).fixedSize().frame(height: 22), name: "reference-chinese-ellipsis")
        let latin = try measure(Text("Codex · abC…").font(.system(size: 14, weight: .semibold)).foregroundColor(.white).fixedSize().frame(height: 22), name: "reference-latin-ellipsis")
        for percent in [99.9, 100.0] {
            let quota = try measure(HStack(spacing: 2) {
                HStack(spacing: 1) { Text("5时"); Text(ServiceCardView.percentLabel(percent)).fontWeight(.semibold).monospacedDigit() }.fixedSize()
                Rectangle().fill(Color.white.opacity(0.16)).frame(width: 1, height: 12)
                HStack(spacing: 1) { Text("周"); Text(ServiceCardView.percentLabel(percent)).fontWeight(.semibold).monospacedDigit() }.fixedSize()
            }.font(.system(size: 11)).foregroundColor(.white).fixedSize(), name: "reference-quota-\(percent)")
            for width in [320.0, 326.0, 360.0] {
                let budget = width - 24 - current - quota - 12 - 42 - 4
                print("HEADER_WIDTH_BUDGET W=\(width) C=\(current) Q=\(quota) G=4 warning=12 actions=42 title=\(budget) chineseEllipsis=\(chinese) latinEllipsis=\(latin) chineseShortfall=\(max(0, chinese-budget))")
            }
        }
    }

    @MainActor func testCollapsedQuotaStylesPreserveValuesVisibilityAndRawThresholds() {
        for percent in [0.0, 74.9, 75, 89.9, 90, 100, -1, 125, .nan, .infinity] {
            let usage = Usage(windows: [UsageWindow(label: "5小时", pct: percent, resetAt: nil), UsageWindow(label: "周", pct: 25, resetAt: nil)])
            let status = ServiceStatus.ok(usage, fetchedAt: Date())
            let parts = ServiceCardView.collapsedQuotaBriefs(status, display: .init())
            XCTAssertEqual(parts.map(\.label), ["5时", "周"])
            XCTAssertEqual(parts[0].valueText, percent.isFinite ? ServiceCardView.integerPercentLabel(percent) : "比例不可用")
            XCTAssertEqual(parts[0].valueColor, percent.isFinite ? Theme.barColor(percent) : Theme.subGray)
            XCTAssertEqual(ServiceCardView.quotaBriefs(status, display: .init()).map { $0.1 }, parts.map(\.valueText))
            let weekly = ServiceCardView.collapsedQuotaBriefs(status, display: .init(fiveHour: false))
            XCTAssertEqual(weekly.map(\.label), ["周"])
            XCTAssertEqual(weekly.first?.valueColor, Theme.barColor(25))
            XCTAssertEqual(ServiceCardView.collapsedQuotaBriefs(status, display: .init(weekly: false)).count, 1)
            XCTAssertTrue(ServiceCardView.collapsedQuotaBriefs(status, display: .init(fiveHour: false, weekly: false)).isEmpty)
            let quota = EnvironmentQuota(id: "cloud_desktop", name: "云", used: percent, remaining: 0, total: 100, resetsAt: "")
            let pool = ServiceStatus.stale(Usage(apiInfo: APIInfo(balances: nil, isAvailable: nil, models: nil, quotas: [quota])), cachedAt: nil, error: "synthetic")
            let brief = ServiceCardView.collapsedQuotaBriefs(pool, display: .init())
            let valid = ProviderAPICardBody.usedPercent(for: quota)
            XCTAssertEqual(brief.first?.valueColor, valid.map(Theme.barColor) ?? Theme.subGray)
            XCTAssertEqual(brief.first?.valueText, valid.map(ServiceCardView.percentLabel) ?? "比例不可用")
            XCTAssertTrue(ServiceCardView.collapsedQuotaBriefs(pool, display: .init(used: false)).isEmpty)
        }
        for total in [0.0, -1, .infinity] {
            let quota = EnvironmentQuota(id: "non_cloud", name: "本地", used: 20, remaining: 0, total: total, resetsAt: "")
            let status = ServiceStatus.ok(Usage(apiInfo: APIInfo(balances: nil, isAvailable: nil, models: nil, quotas: [quota])), fetchedAt: Date())
            XCTAssertEqual(ServiceCardView.collapsedQuotaBriefs(status, display: .init()).first?.valueColor, Theme.subGray)
        }
        XCTAssertTrue(ServiceCardView.collapsedQuotaBriefs(.loading, display: .init()).isEmpty)
        XCTAssertTrue(ServiceCardView.collapsedQuotaBriefs(.error("synthetic"), display: .init()).isEmpty)
    }

    @MainActor func testSummarySegmentsKeepLegacyFormatsAndPerFieldStyles() {
        let accent = Color(hex: "#614AFC")
        func check(_ status: ServiceStatus, _ expected: String, display: ServiceDisplayOptions = .init()) -> [ServiceCardView.SummarySegment] {
            let parts = ServiceCardView.summarySegments(status, display: display, accent: accent)
            XCTAssertEqual(parts.map(\.text).joined(), expected)
            XCTAssertEqual(ServiceCardView.summary(status, display: display), expected)
            return parts
        }
        let quotas = [EnvironmentQuota(id: "cloud_desktop", name: "云", used: 75, remaining: 25, total: 100, resetsAt: ""),
                      EnvironmentQuota(id: "non_cloud", name: "本地", used: .nan, remaining: 0, total: 0, resetsAt: "")]
        let pool = ServiceStatus.ok(Usage(apiInfo: APIInfo(balances: nil, isAvailable: nil, models: nil, quotas: quotas)), fetchedAt: Date())
        let parts = check(pool, "云 75.0% · 本地 比例不可用")
        XCTAssertEqual(ServiceCardView.quotaBriefs(pool, display: .init()).map { $0.1 }, ["75%", "比例不可用"])
        XCTAssertEqual(parts.map(\.color), [.white, Theme.barColor(75), .white, .white, Theme.subGray])
        XCTAssertEqual(parts[1].weight, .semibold)
        XCTAssertEqual(parts[1].fontSize, 11)
        XCTAssertEqual(check(pool, "额度已隐藏", display: .init(used: false)).first?.color, Theme.subGray)
        let balance = Usage(balance: BalanceInfo(balance: 12345.67, used: 400, currency: "¥", requestCount: nil, models: []))
        let money = check(.ok(balance, fetchedAt: Date()), "余¥12345.67")
        XCTAssertEqual(money.map(\.color), [.white, accent])
        XCTAssertTrue(money.allSatisfy { $0.fontSize == 11 && $0.weight == .regular })
        let cached = check(.stale(balance, cachedAt: nil, error: "secret-error"), "缓存 · 余¥12345.67")
        XCTAssertEqual(cached.first?.color, Theme.amber)
        XCTAssertEqual(cached.last?.color, accent)
        let hidden = check(.ok(balance, fetchedAt: Date()), "余额已隐藏", display: .init(balance: false, used: true))
        XCTAssertEqual(hidden.first?.color, Theme.subGray)
        XCTAssertEqual(hidden.first?.fontSize, 12)
        XCTAssertFalse(hidden.map(\.text).joined().contains("400"))
        let windows = Usage(windows: [UsageWindow(label: "5小时", pct: 74.9, resetAt: nil), UsageWindow(label: "周", pct: 90, resetAt: nil)], codexCredits: CodexCredits(balance: 999, unlimited: false))
        let windowParts = check(.ok(windows, fetchedAt: Date()), "5小时 75% / 周 90%")
        XCTAssertEqual(windowParts.map(\.color), [.white, Theme.barColor(74.9), .white, .white, Theme.barColor(90)])
        XCTAssertFalse(ServiceCardView.summary(.ok(windows, fetchedAt: Date()), display: .init(), isCodex: true).contains("credits"))
        XCTAssertEqual(check(.ok(windows, fetchedAt: Date()), "无可展示内容", display: .init(fiveHour: false, weekly: false)).first?.fontSize, 12)
        XCTAssertEqual(check(.loading, "加载中…").first?.fontSize, 12)
        XCTAssertEqual(check(.loading, "加载中…").first?.color, Theme.subGray)
        XCTAssertEqual(check(.error("do not expose"), "加载失败").first?.color, Theme.red)
        XCTAssertEqual(check(.error("do not expose"), "加载失败").first?.fontSize, 12)
    }

    @MainActor func testAPISummarySegmentsPreserveCurrencyAndAvailabilitySemantics() {
        let accent = Color(hex: "#4176E6")
        func parts(_ info: APIInfo, display: ServiceDisplayOptions = .init()) -> [ServiceCardView.SummarySegment] {
            ServiceCardView.summarySegments(.ok(Usage(apiInfo: info), fetchedAt: Date()), display: display, accent: accent)
        }
        for scope in [OpenRouterInfo.Scope.account, .key] {
            let name = scope == .account ? "账户" : "Key"
            for (remaining, limit, suffix): (Double?, Double?, String) in [(12.34, 20, "余$12.34"), (nil, nil, "未设限额"), (nil, 20, "额度未知")] {
                let info = APIInfo(balances: nil, isAvailable: nil, models: nil, openRouter: OpenRouterInfo(scope: scope, used: 5.67, remaining: remaining, limit: limit, reset: nil))
                let actual = parts(info)
                XCTAssertEqual(actual.map(\.text).joined(), name + suffix)
                XCTAssertEqual(actual.last?.color, remaining == nil ? Theme.subGray : accent)
                XCTAssertTrue(actual.allSatisfy { $0.fontSize == 11 && $0.weight == .regular })
                XCTAssertEqual(ServiceCardView.summary(.ok(Usage(apiInfo: info), fetchedAt: Date()), display: .init()), name + suffix)
                let used = parts(info, display: .init(balance: false))
                XCTAssertEqual(used.map(\.text).joined(), name + "用$5.67")
                XCTAssertEqual(used.map(\.color), [.white, Theme.subGray])
                XCTAssertEqual(parts(info, display: .init(balance: false, used: false)).map(\.text).joined(), "额度已隐藏")
            }
        }
        let info = APIInfo(balances: [APIBalance(currency: "CNY", total: 12.34, toppedUp: 0, granted: 0), APIBalance(currency: "USD", total: 0.04, toppedUp: 0, granted: 0)], isAvailable: false, models: nil)
        let multi = parts(info)
        XCTAssertEqual(multi.map(\.text).joined(), "不可用 · CNY 12.34 / USD 0.04")
        XCTAssertEqual(multi.map(\.color), [Theme.amber, .white, accent, .white, .white, accent])
        XCTAssertTrue(multi.allSatisfy { $0.fontSize == 11 && $0.weight == .regular })
        XCTAssertEqual(parts(info, display: .init(balance: false)).map(\.text).joined(), "不可用 · 余额已隐藏")
        XCTAssertEqual(parts(info, display: .init(balance: false)).last?.color, Theme.subGray)
        XCTAssertEqual(parts(APIInfo(balances: [], isAvailable: nil, models: nil)).map(\.text).joined(), "余额未知")
        XCTAssertEqual(parts(APIInfo(balances: [], isAvailable: nil, models: nil)).first?.color, Theme.subGray)
        XCTAssertEqual(parts(APIInfo(balances: nil, isAvailable: nil, models: ["hidden-model"])).map(\.text).joined(), "暂无额度查询")
    }

    @MainActor func testTypographyAtApprovedWidthsCapturesFieldsAndControls() throws {
        _ = NSApplication.shared
        let defaults = try isolatedDefaults()
        let date = Date(timeIntervalSince1970: 2_000_000_000)
        let windows = Usage(windows: [UsageWindow(label: "5小时", pct: 100, resetAt: nil), UsageWindow(label: "周", pct: 100, resetAt: nil)])
        let quotas = [EnvironmentQuota(id: "cloud_desktop", name: "云", used: 100, remaining: 0, total: 100, resetsAt: ""),
                      EnvironmentQuota(id: "non_cloud", name: "本地", used: 100, remaining: 0, total: 100, resetsAt: "")]
        let pool = Usage(apiInfo: APIInfo(balances: nil, isAvailable: nil, models: nil, quotas: quotas))
        let unknown = Usage(apiInfo: APIInfo(balances: nil, isAvailable: nil, models: nil, quotas: [
            EnvironmentQuota(id: "cloud_desktop", name: "云", used: .nan, remaining: 0, total: 0, resetsAt: ""),
            EnvironmentQuota(id: "non_cloud", name: "本地", used: 0, remaining: 0, total: 0, resetsAt: "")]))
        let money = Usage(balance: BalanceInfo(balance: 128.50, used: 0, currency: "¥", requestCount: nil, models: []))
        let longMoney = Usage(balance: BalanceInfo(balance: 123456789.12, used: 0, currency: "¥", requestCount: nil, models: []))
        let multi = Usage(apiInfo: APIInfo(balances: [APIBalance(currency: "CNY", total: 123.45, toppedUp: 0, granted: 0),
            APIBalance(currency: "USD", total: 67.89, toppedUp: 0, granted: 0)], isAvailable: true, models: nil))
        let samples: [(String, String, FetcherKind, ServiceStatus, ServiceDisplayOptions, Color?)] = [
            ("codex-100", "Codex", .codexWham, .ok(windows, fetchedAt: date), .init(), Theme.red),
            ("phanthy-100", "Phanthy Code", .phanthyCode, .ok(pool, fetchedAt: date), .init(), Theme.red),
            ("cached", "Codex", .codexWham, .stale(windows, cachedAt: date, error: "synthetic"), .init(), Theme.red),
            ("error", "Codex", .codexWham, .error("synthetic"), .init(), Theme.red),
            ("loading", "Codex", .codexWham, .loading, .init(), Theme.subGray),
            ("unknown", "Phanthy Code", .phanthyCode, .ok(unknown, fetchedAt: date), .init(), Theme.subGray),
            ("hidden", "Phanthy Code", .phanthyCode, .ok(pool, fetchedAt: date), .init(used: false), Theme.subGray),
            ("money", "PhanRouter", .newAPI, .ok(money, fetchedAt: date), .init(), Color(hex: "#614AFC")),
            ("long-money", "PhanRouter", .newAPI, .ok(longMoney, fetchedAt: date), .init(), Color(hex: "#614AFC")),
            ("multi-currency", "DeepSeek", .deepseek, .ok(multi, fetchedAt: date), .init(), Color(hex: "#614AFC"))
        ]
        for width in [320.0, 326.0, 360.0] {
            for (name, title, fetcher, status, display, color) in samples {
                let id = "typography-matrix-" + UUID().uuidString
                defaults.set(true, forKey: "cardCollapsed." + id)
                let config = ServiceConfig(id: id, title: title, accent: "#614AFC", category: fetcher == .codexWham ? .subscription : .apiUsage, fetcher: fetcher, display: display)
                let runtime = ServiceRuntime(config: config, status: status, isCurrentAccount: fetcher == .codexWham)
                let bitmap = try renderTypography(runtime, defaults: defaults, width: width, name: "\(name)-\(Int(width))")
                if let color { XCTAssertNotNil(try inkBounds(bitmap, color: color), "\(name) must render its actual semantic color") }
            }
        }
    }

    @MainActor func testUnifiedCardsAtApprovedWidthsAndStates() throws {
        _ = NSApplication.shared
        let defaults = try isolatedDefaults()
        let directory = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent(".build/phanthy-unified-approved-20261023/renders")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let reset = Date(timeIntervalSince1970: 2_000_000_000)
        let quotas = [
            EnvironmentQuota(id: "cloud_desktop", name: "云桌面／服务器", used: 126, remaining: 874, total: 1000, resetsAt: "2033-05-18T03:33:20Z"),
            EnvironmentQuota(id: "non_cloud", name: "非云端", used: 76, remaining: 24, total: 100, resetsAt: "2033-05-18T03:33:20.000Z")
        ]
        for width in [320.0, 326.0, 360.0] {
            for phanthy in [false, true] {
                let usage = phanthy ? Usage(apiInfo: APIInfo(balances: nil, isAvailable: nil, models: nil, quotas: quotas))
                    : Usage(plan: "Pro", windows: [UsageWindow(label: "5小时", pct: 12.6, resetAt: reset), UsageWindow(label: "本周", pct: 76, resetAt: reset)],
                            codexCredits: CodexCredits(balance: 12345.67, unlimited: false))
                for state in ["normal", "stale", "error"] {
                    let id = "unified-test-" + UUID().uuidString
                    defer { defaults.removeObject(forKey: "cardCollapsed." + id) }
                    let status: ServiceStatus = state == "error" ? .error("合成刷新失败") : state == "stale"
                        ? .stale(usage, cachedAt: reset, error: "合成刷新失败") : .ok(usage, fetchedAt: reset)
                    for closed in [false, true] {
                        defaults.set(closed, forKey: "cardCollapsed." + id)
                        var heights: [CGFloat] = []
                        for balance in [false, true] {
                            let config = ServiceConfig(id: id, title: phanthy ? "Phanthy Code" : "Codex · 长账号 ABCDEFGHIJKLMNOPQRSTUVWXYZ",
                                accent: "#abcdef", category: phanthy ? .apiUsage : .subscription,
                                fetcher: phanthy ? .phanthyCode : .codexWham, display: .init(balance: balance))
                            let runtime = ServiceRuntime(config: config, status: status, isCurrentAccount: !phanthy)
                            let host = NSHostingView(rootView: ServiceCardView(runtime: runtime, onRefresh: {}, dragProvider: { NSItemProvider() }, defaults: defaults).frame(width: width))
                            let size = host.fittingSize
                            XCTAssertEqual(size.width, width, accuracy: 0.01)
                            if closed { XCTAssertEqual(size.height, 42, accuracy: 0.01) }
                            heights.append(size.height)
                            host.frame = NSRect(origin: .zero, size: size)
                            host.layoutSubtreeIfNeeded()
                            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                            host.cacheDisplay(in: host.bounds, to: bitmap)
                            let name = "\(phanthy ? "phanthy" : "codex")-\(Int(width))-\(state)-\(closed ? "collapsed" : "expanded")-balance\(balance)"
                            try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: directory.appendingPathComponent(name + ".png"))
                        }
                        XCTAssertEqual(heights[0], heights[1], accuracy: 0.01)
                    }
                }
            }
        }
        let hiddenBalance = ServiceDisplayOptions(balance: false)
        let status = ServiceStatus.ok(Usage(apiInfo: APIInfo(balances: nil, isAvailable: nil, models: nil, quotas: quotas)), fetchedAt: reset)
        XCTAssertEqual(ServiceCardView.quotaBriefs(status, display: hiddenBalance).map { $0.1 }, ["12.6%", "76%"])
        XCTAssertEqual(Theme.brandColor(.newAPI, fallback: "#abcdef"), Color(hex: "#abcdef"))
        let invalid = EnvironmentQuota(id: "cloud_desktop", name: "云", used: .nan, remaining: 0, total: 0, resetsAt: "invalid")
        let localInvalid = EnvironmentQuota(id: "non_cloud", name: "非云端", used: .nan, remaining: 0, total: 0, resetsAt: "invalid")
        let invalidStatus = ServiceStatus.ok(Usage(apiInfo: APIInfo(balances: nil, isAvailable: nil, models: nil, quotas: [invalid, localInvalid])), fetchedAt: reset)
        let id = "unified-invalid-" + UUID().uuidString
        defer { defaults.removeObject(forKey: "cardCollapsed." + id) }
        defaults.set(true, forKey: "cardCollapsed." + id)
        let config = ServiceConfig(id: id, title: "Phanthy Code", accent: "#27BFAE", category: .apiUsage, fetcher: .phanthyCode)
        let host = NSHostingView(rootView: ServiceCardView(runtime: ServiceRuntime(config: config, status: invalidStatus), onRefresh: {}, defaults: defaults).frame(width: 320))
        let size = host.fittingSize
        host.frame = NSRect(origin: .zero, size: size)
        host.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: directory.appendingPathComponent("invalid-collapsed-320.png"))
    }

    @MainActor func testCreditsUseExistingHeightAndSummaryAt326Points() throws {
        _ = NSApplication.shared
        let defaults = try isolatedDefaults()
        let windows = [UsageWindow(label: "5 小时", pct: 35, resetAt: nil), UsageWindow(label: "周", pct: 70, resetAt: nil)]
        let usage = Usage(windows: windows, codexCredits: CodexCredits(balance: Double.greatestFiniteMagnitude, unlimited: false))
        let directory = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent(".build/codex-credit-validation")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var measurements: [[String: Any]] = []
        for stale in [false, true] {
            for showWindows in [true, false] {
                for updated in [true, false] {
                    var heights: [CGFloat] = []
                    for balance in [false, true] {
                        let display = ServiceDisplayOptions(fiveHour: showWindows, weekly: showWindows, updatedAt: updated, balance: balance)
                        let config = ServiceConfig(id: "credits-height-test-" + UUID().uuidString, title: "Codex · 长账号 ABCDEFGHIJKLMNOPQRSTUVWXYZ", accent: "#10A37F", category: .subscription, fetcher: .codexWham, display: display)
                        let status: ServiceStatus = stale ? .stale(usage, cachedAt: nil, error: "合成错误") : .ok(usage, fetchedAt: Date())
                        let runtime = ServiceRuntime(config: config, status: status)
                        let host = NSHostingView(rootView: ServiceCardView(runtime: runtime, defaults: defaults).frame(width: 326))
                        let size = host.fittingSize
                        XCTAssertEqual(size.width, 326)
                        heights.append(size.height)
                        host.frame = NSRect(origin: .zero, size: size)
                        host.layoutSubtreeIfNeeded()
                        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                        host.cacheDisplay(in: host.bounds, to: bitmap)
                        try XCTUnwrap(bitmap.representation(using: .png, properties: [:])).write(to: directory.appendingPathComponent("credits-\(stale)-\(showWindows)-\(updated)-\(balance).png"))
                    }
                    XCTAssertEqual(heights[0], heights[1], accuracy: 0.01)
                    measurements.append(["stale": stale, "showWindows": showWindows, "updatedAt": updated, "offHeight": heights[0], "onHeight": heights[1]])
                }
            }
        }
        try JSONSerialization.data(withJSONObject: measurements, options: [.prettyPrinted, .sortedKeys]).write(to: directory.appendingPathComponent("heights.json"))
        let summary = ServiceCardView.summary(.ok(usage, fetchedAt: Date()), display: .init(), isCodex: true)
        XCTAssertTrue(summary.contains("5 小时"))
        XCTAssertFalse(summary.contains("credits"))
        XCTAssertFalse(ServiceCardView.summary(.ok(usage, fetchedAt: Date()), display: .init(balance: false), isCodex: true).contains("credits"))
        let codex = ServiceConfig(id: "codex", title: "Codex", accent: "#10A37F", category: .subscription, fetcher: .codexWham)
        let claude = ServiceConfig(id: "claude", title: "Claude", accent: "#fff", category: .subscription, fetcher: .claudeOAuth)
        XCTAssertTrue(DisplayContent.options(for: codex).contains(.balance))
        XCTAssertFalse(DisplayContent.options(for: claude).contains(.balance))
    }

    @MainActor func testSummariesPreserveStatusAndBothQuotaPools() {
        let display = ServiceDisplayOptions()
        let info = APIInfo(balances: nil, isAvailable: nil, models: nil, quotas: [
            EnvironmentQuota(id: "cloud_desktop", name: "云桌面／服务器", used: 10, remaining: 90, total: 100, resetsAt: ""),
            EnvironmentQuota(id: "non_cloud", name: "非云端", used: 20, remaining: 0, total: 20, resetsAt: "")
        ])
        let usage = Usage(apiInfo: info)
        XCTAssertEqual(ServiceCardView.summary(.ok(usage, fetchedAt: Date()), display: display), "云 10.0% · 本地 100.0%")
        XCTAssertEqual(ServiceCardView.summary(.stale(usage, cachedAt: nil, error: "offline"), display: display), "缓存 · 云 10.0% · 本地 100.0%")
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
        let defaults = try isolatedDefaults()
        let id = "collapse-test-" + UUID().uuidString
        let secondID = id + "-other"
        defer {
            defaults.removeObject(forKey: "cardCollapsed." + id)
            defaults.removeObject(forKey: "cardCollapsed." + secondID)
        }
        let config = ServiceConfig(id: id, title: "同名长标题 ABCDEFGHIJKLMNOPQRSTUVWXYZ", accent: "#7C5CFC", category: .subscription, fetcher: .codexWham)
        let usage = Usage(apiInfo: APIInfo(balances: nil, isAvailable: nil, models: nil, quotas: [
            EnvironmentQuota(id: "cloud_desktop", name: "云桌面／服务器", used: 10, remaining: 29000, total: 30000, resetsAt: ""),
            EnvironmentQuota(id: "non_cloud", name: "非云端", used: 1, remaining: 4999, total: 5000, resetsAt: "")
        ]))
        let runtime = ServiceRuntime(config: config, status: .stale(usage, cachedAt: nil, error: "合成错误"))
        func host(_ runtime: ServiceRuntime) -> NSHostingView<some View> {
            NSHostingView(rootView: ServiceCardView(runtime: runtime, onRefresh: {}, dragProvider: { NSItemProvider() }, defaults: defaults).frame(width: 326).padding(12).background(Color(white: 0.12)))
        }
        let expanded = host(runtime)
        let expandedHeight = expanded.fittingSize.height
        defaults.set(true, forKey: "cardCollapsed." + id)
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

        // 5h 未启动态 + 订阅窗口整数百分比（消除 9.2% / 10.1% 小数残留）
        let agyClaude = Usage(
            plan: nil,
            windows: [
                UsageWindow(label: "5 小时", pct: 0, resetAt: nil, kind: .fiveHour),
                UsageWindow(label: "周", pct: 9.2, resetAt: now.addingTimeInterval(3 * 86400 + 7 * 3600), kind: .weekly)
            ]
        )
        XCTAssertTrue(agyClaude.windows[0].isUnstartedFiveHour)
        XCTAssertEqual(ServiceCardView.summary(.ok(agyClaude, fetchedAt: now), display: display), "5时 未启 / 周 9%")
        let agyBriefs = ServiceCardView.collapsedQuotaBriefs(.ok(agyClaude, fetchedAt: now), display: display, detectUnstarted: true)
        XCTAssertEqual(agyBriefs.map(\.label), ["5时", "周"])
        XCTAssertEqual(agyBriefs.map(\.valueText), ["未启", "9%"])
        XCTAssertEqual(agyBriefs[0].valueColor, Theme.subGray)

        let agyGemini = Usage(
            plan: nil,
            windows: [
                UsageWindow(label: "5 小时", pct: 10.1, resetAt: now.addingTimeInterval(3600), kind: .fiveHour),
                UsageWindow(label: "周", pct: 9.6, resetAt: now.addingTimeInterval(5 * 86400), kind: .weekly)
            ]
        )
        XCTAssertEqual(ServiceCardView.summary(.ok(agyGemini, fetchedAt: now), display: display), "5 小时 10% / 周 10%")
        XCTAssertEqual(ServiceCardView.collapsedQuotaBriefs(.ok(agyGemini, fetchedAt: now), display: display, detectUnstarted: true).map(\.valueText), ["10%", "10%"])

        // 缺少 CLI 和仅缺少一个池的额度不能混为一谈。
        let neutral = Usage(neutralNotice: AntigravityQuotaFetcher.missingNotice)
        XCTAssertEqual(ServiceCardView.summary(.ok(neutral, fetchedAt: now), display: display), "未检测到 agy CLI")
        let missingPool = Usage(neutralNotice: "agy 暂未返回该池额度")
        XCTAssertEqual(ServiceCardView.summary(.ok(missingPool, fetchedAt: now), display: display), "暂无额度数据")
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
        XCTAssertTrue(TimeFmt.resetLabel(now.addingTimeInterval(5 * 86400 + 14 * 3600), now: now).hasSuffix(" · 5天14小时后"))
        XCTAssertTrue(TimeFmt.resetLabel(now.addingTimeInterval(3 * 3600 + 20 * 60), now: now).hasSuffix(" · 3小时20分后"))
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

        XCTAssertEqual(RoutingCardView.statusWord(for: .normal), "正常")
        XCTAssertEqual(RoutingCardView.statusWord(for: .surplus), "过剩")
        XCTAssertEqual(RoutingCardView.statusWord(for: .throttled), "偏紧")
        XCTAssertEqual(RoutingCardView.statusWord(for: .critical), "熔断")
        XCTAssertEqual(RoutingCardView.statusWord(for: .unknown), "未接入")

        let tasks = [
            RoutingTask(id: "T1", label: "核心工程开发", pool: "codex", model: "GPT-6.3 Astra", effort: "med", overflow: "切 #synB / Opus 5.5", note: "主号偏紧降 med"),
            RoutingTask(id: "T2", label: "架构规划/Spec", pool: "claude", model: "Opus 5.5", effort: "high", overflow: "Gemini", note: "独立池过剩，优先承接")
        ]
        let actions = [
            RoutingAction(kind: "switch_codex_backup", label: "建议切至备用号 #synB", targetShortId: "synB", targetServiceId: "codex-syn-b")
        ]
        let snapshot = QuotaRoutingSnapshot(
            schemaVersion: 1,
            producer: "tokendeck-macos",
            generatedAt: staleIso,
            staleAfterSeconds: 900,
            sources: RoutingSources(antigravityObservedAt: staleIso, codexSyncedAt: staleIso, codexActiveDetected: true),
            pools: RoutingPools(gemini: geminiPool, claude: claudePool, codex: codexPool),
            routing: RoutingAdvice(headline: "Claude 过剩 · Codex 偏紧建议切 #synB", summary: "优先由 Claude 承接规划与交叉 Review，Codex 降档或切备用号。", actions: actions, tasks: tasks)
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
        XCTAssertLessThan(expandedHost.fittingSize.height, 155)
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

        // 渲染 RoutingCard（折叠/展开/抽屉）与 Antigravity 无模型名整数卡用于视觉验证
        let agyClaudeRuntime = ServiceRuntime(
            config: ServiceConfig(id: "antigravity-claude", title: "AGY Claude", accent: "#E88B6B", category: .subscription, fetcher: .antigravityLocal),
            status: .ok(Usage(plan: nil, windows: [
                UsageWindow(label: "5 小时", pct: 0, resetAt: nil, kind: .fiveHour),
                UsageWindow(label: "周", pct: 9.2, resetAt: now.addingTimeInterval(3 * 86400 + 7 * 3600), kind: .weekly)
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
