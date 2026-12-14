import XCTest
import SwiftUI
import Security
@testable import TokenDeck

final class PhanthyTests: XCTestCase {
    private func sample() -> [String: Any] {
        ["environment_quotas": [
            "cloud_desktop": ["used_credits": 125.5, "remaining_credits": 874.5, "total_credits": 1000,
                              "resets_at": "2026-10-16T16:00:00.000Z"],
            "non_cloud": ["used_credits": 20, "remaining_credits": 0, "total_credits": 20,
                          "resets_at": "2026-10-16T16:00:00Z"]]]
    }

    private func info(_ json: Any) throws -> APIInfo {
        guard case .success(let usage) = PhanthyFetcher(serviceID: "test").parse(json) else {
            throw NSError(domain: "fixture", code: 1)
        }
        return try XCTUnwrap(usage.apiInfo)
    }

    func testDailyPoolsAndInvalidFields() throws {
        let quotas = try XCTUnwrap(info(sample()).quotas)
        XCTAssertEqual(quotas.map(\.id), ["cloud_desktop", "non_cloud"])
        XCTAssertEqual(quotas[0].percent, 12.55)
        XCTAssertEqual(quotas[1].percent, 100)
        let pools = try XCTUnwrap(sample()["environment_quotas"] as? [String: [String: Any]])
        for field in ["used_credits", "remaining_credits", "total_credits"] {
            for invalid: Any in [NSNull(), true, "bad", Double.infinity, -1] {
                var changed = pools
                changed["cloud_desktop"]?[field] = invalid
                XCTAssertThrowsError(try info(["environment_quotas": changed]))
            }
        }
        var changed = pools
        changed["cloud_desktop"]?["total_credits"] = 0
        let zero = try XCTUnwrap(info(["environment_quotas": changed]).quotas?.first)
        XCTAssertNil(zero.percent)
        XCTAssertEqual(zero.remaining, 874.5)
        changed["cloud_desktop"]?["resets_at"] = "invalid"
        XCTAssertThrowsError(try info(["environment_quotas": changed]))
        XCTAssertThrowsError(try info(["five_hour": pools["cloud_desktop"]!]))
        XCTAssertThrowsError(try info(["environment_quotas": ["non_cloud": pools["non_cloud"]!]]))
    }

    @MainActor func testQuotaSharedResetOnlyForTwoEqualParsedInstants() throws {
        let quotas = try XCTUnwrap(info(sample()).quotas)
        // "…16:00:00.000Z" 与 "…16:00:00Z" 是同一瞬间：两池共用一行，标签沿用现有格式化而非原串。
        let shared = try XCTUnwrap(ProviderAPICardBody.sharedResetLabel(for: quotas, enabled: true))
        XCTAssertNotEqual(shared, quotas[0].resetsAt)
        let offset = EnvironmentQuota(id: "offset", name: "offset", used: 0, remaining: 1, total: 1,
                                      resetsAt: "2026-10-16T18:00:00+02:00")
        XCTAssertEqual(ProviderAPICardBody.sharedResetLabel(for: [quotas[1], offset], enabled: true), shared)
        XCTAssertNil(ProviderAPICardBody.sharedResetLabel(for: quotas, enabled: false))
        // 空、单池、超过两个池都不产生共用行，即使其中两个时刻相等。
        XCTAssertNil(ProviderAPICardBody.sharedResetLabel(for: [], enabled: true))
        XCTAssertNil(ProviderAPICardBody.sharedResetLabel(for: [quotas[0]], enabled: true))
        let later = EnvironmentQuota(id: "later", name: "later", used: 0, remaining: 1, total: 1,
                                     resetsAt: "2026-10-16T16:00:30Z")
        XCTAssertNil(ProviderAPICardBody.sharedResetLabel(for: quotas + [later], enabled: true))
        // 同一分钟内的不同时刻、以及任一侧无法解析时，都保留各池自己的行。
        XCTAssertNil(ProviderAPICardBody.sharedResetLabel(for: [quotas[0], later], enabled: true))
        let invalid = EnvironmentQuota(id: "invalid", name: "invalid", used: 0, remaining: 1, total: 1, resetsAt: "invalid")
        XCTAssertNil(ProviderAPICardBody.sharedResetLabel(for: [quotas[0], invalid], enabled: true))
        XCTAssertNil(ProviderAPICardBody.sharedResetLabel(for: [invalid, invalid], enabled: true))
        // 池内行沿用格式化或原样回退。
        XCTAssertEqual(ProviderAPICardBody.resetLabel("invalid"), "invalid")
        XCTAssertEqual(ProviderAPICardBody.resetLabel(quotas[0].resetsAt), ProviderAPICardBody.resetLabel(quotas[1].resetsAt))
        XCTAssertEqual(ProviderAPICardBody.resetLabel("2026-10-16T16:00:00Z"),
                       ProviderAPICardBody.resetLabel("2026-10-16T16:00:00.000Z"))
    }

    func testCredentialsAndConfigurationPreserveUserChoices() throws {
        let now = Date(timeIntervalSince1970: 100)
        func credential(_ expiry: Any) throws -> Data {
            try JSONSerialization.data(withJSONObject: ["claudeAiOauth": ["accessToken": "synthetic", "expiresAt": expiry]])
        }
        XCTAssertEqual(try CredentialStore.parsePhanthyOAuth(credential(100001), now: now), "synthetic")
        XCTAssertThrowsError(try CredentialStore.parsePhanthyOAuth(credential(100000), now: now)) {
            XCTAssertEqual($0 as? CredentialStore.PhanthyCredentialError, .expired)
        }
        XCTAssertThrowsError(try CredentialStore.parsePhanthyOAuth(credential(true), now: now)) {
            XCTAssertEqual($0 as? CredentialStore.PhanthyCredentialError, .invalid)
        }
        XCTAssertThrowsError(try CredentialStore.parsePhanthyOAuth(Data("{}".utf8), now: now))
        XCTAssertEqual(try CredentialStore.parsePhanthyOAuth(credential(NSNull()), now: now), "synthetic")
        let query = CredentialStore.phanthyKeychainQuery(environment: ["USER": "fixture"])
        XCTAssertEqual(query[kSecAttrService as String] as? String, "phanthy code-credentials")
        let custom = CredentialStore.phanthyKeychainQuery(environment: ["PHANTHY_CONFIG_DIR": "/tmp/example", "USER": "fixture"])
        XCTAssertNotEqual(query[kSecAttrService as String] as? String, custom[kSecAttrService as String] as? String)
        var config = AppConfig.default
        let ids = config.services.map(\.id)
        AppConfigStore.addPhanthyIfNeeded(&config)
        XCTAssertEqual(config.services.map(\.id), ids + ["phanthy-code"])
        config.services[config.services.count - 1].enabled = false
        AppConfigStore.addPhanthyIfNeeded(&config)
        XCTAssertEqual(config.services.count, ids.count + 1)
        XCTAssertFalse(config.services.last!.enabled)
    }

    func testAuthenticationFailureDoesNotExposeTokens() async {
        for status in [401, 403, 500] {
            let fetcher = PhanthyFetcher(serviceID: "test", readToken: { "synthetic-secret" }, request: { url, headers in
                XCTAssertEqual(url, "https://code.phanthy.com/api/oauth/usage")
                XCTAssertEqual(headers["Authorization"], "Bearer synthetic-secret")
                return (["error": "synthetic-secret"], status)
            })
            guard case .failure(let error) = await fetcher.fetch() else { return XCTFail() }
            XCTAssertFalse(error.contains("synthetic-secret"))
        }
        let missing = PhanthyFetcher(serviceID: "test", readToken: { throw CredentialStore.PhanthyCredentialError.missing }, request: { _, _ in
            XCTFail("Must not request without credentials"); return ([:], 500)
        })
        guard case .failure = await missing.fetch() else { return XCTFail() }
    }

    func testCredentialFailuresAreDistinctAndNextRefreshRereads() async {
        for error in [CredentialStore.PhanthyCredentialError.missing, .expired, .invalid, .locked, .denied, .readFailed] {
            let fetcher = PhanthyFetcher(serviceID: "test", readToken: { throw error }, request: { _, _ in
                XCTFail("Must not request with rejected credentials"); return ([:], 500)
            })
            guard case .failure(let message) = await fetcher.fetch() else { return XCTFail() }
            XCTAssertEqual(message, error.localizedDescription)
        }
        var expired = true
        let payload = sample()
        let fetcher = PhanthyFetcher(serviceID: "test", readToken: {
            if expired { throw CredentialStore.PhanthyCredentialError.expired }
            return "rotated-synthetic"
        }, request: { _, headers in
            XCTAssertEqual(headers["Authorization"], "Bearer rotated-synthetic")
            return (payload, 200)
        })
        guard case .failure = await fetcher.fetch() else { return XCTFail() }
        expired = false
        guard case .success = await fetcher.fetch() else { return XCTFail() }
    }

    func testSystemPartitionRequiresValidAppleToolEntry() throws {
        func hex(_ value: Any) throws -> String {
            try PropertyListSerialization.data(fromPropertyList: value, format: .xml, options: 0)
                .map { String(format: "%02x", $0) }.joined()
        }
        XCTAssertTrue(CredentialStore.phanthyAllowsSystemPartition(try hex(["Partitions": ["apple-tool:"]])))
        XCTAssertFalse(CredentialStore.phanthyAllowsSystemPartition(try hex(["Partitions": ["cdhash:synthetic"]])))
        XCTAssertFalse(CredentialStore.phanthyAllowsSystemPartition(try hex(["Other": ["apple-tool:"]])))
        XCTAssertFalse(CredentialStore.phanthyAllowsSystemPartition("invalid"))
        XCTAssertFalse(CredentialStore.phanthyAllowsSystemPartition("6170706c652d746f6f6c3a"))
    }

    func testAuthorizationReportUsesPhanthyReaderWithoutHelper() throws {
        var config = AppConfig(refreshSeconds: 300, services: [ServiceConfig(id: "phanthy-code", title: "Phanthy Code", accent: "#7C5CFC", category: .apiUsage, fetcher: .phanthyCode)])
        let report = try CredentialStore.configuredCredentialReport(config: config, read: { _ in
            XCTFail("Phanthy must not use the helper"); return errSecAuthFailed
        }, readPhanthy: { "synthetic" })
        XCTAssertEqual(report.checked, 1)
        XCTAssertTrue(report.failures.isEmpty)
        let expired = try CredentialStore.configuredCredentialReport(config: config, readPhanthy: {
            throw CredentialStore.PhanthyCredentialError.expired
        })
        XCTAssertEqual(expired.failures, [CredentialStore.PhanthyCredentialError.expired.localizedDescription])
        config.services[0].enabled = false
        let disabled = try CredentialStore.configuredCredentialReport(config: config, readPhanthy: {
            XCTFail("Disabled channels must not read credentials"); return "synthetic"
        })
        XCTAssertEqual(disabled.checked, 0)
    }

    func testRemainingQuotaPercentagePreservesRawValuesAndRejectsUnknownRatios() throws {
        for (remaining, total, expected): (Double, Double, Double?) in [
            (874.5, 1000, 87.45), (100, 100, 100), (0, 100, 0),
            (125, 100, 100), (-5, 100, 0), (50, 0, nil), (50, -1, nil),
            (.nan, 100, nil), (.infinity, 100, nil), (50, .infinity, nil),
            (Double.greatestFiniteMagnitude, Double.leastNonzeroMagnitude, nil)
        ] {
            let quota = EnvironmentQuota(id: "test", name: "test", used: 99, remaining: remaining,
                                         total: total, resetsAt: "2030-01-01T00:00:00Z")
            if let expected {
                XCTAssertEqual(try XCTUnwrap(quota.remainingPercent), expected, accuracy: 0.0001)
                XCTAssertEqual(quota.remaining, remaining)
                XCTAssertEqual(quota.total, total)
            } else {
                XCTAssertNil(quota.remainingPercent)
            }
        }
        XCTAssertEqual(Theme.barColor(100 - 10), Color(hex: "#F85149"))
        XCTAssertEqual(Theme.barColor(100 - 25), Color(hex: "#D29922"))
        XCTAssertEqual(Theme.barColor(100 - 25.1), Color(hex: "#3FB950"))
    }

    @MainActor func testCacheRelayAndCard() throws {
        _ = NSApplication.shared
        let parsed = try info(sample())
        XCTAssertNil(try JSONDecoder().decode(APIInfo.self, from: Data("{}".utf8)).quotas)
        let cacheDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tokendeck-phanthy-cache-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: cacheDir) }
        let id = "phanthy-test-" + UUID().uuidString
        UsageCache.write(Usage(apiInfo: parsed), service: id, directory: cacheDir)
        XCTAssertEqual(UsageCache.read(id, directory: cacheDir)?.usage.apiInfo?.quotas?.first?.remaining, 874.5)
        let config = ServiceConfig(id: "phanthy-code", title: "Phanthy Code", accent: "#7C5CFC", category: .apiUsage, fetcher: .phanthyCode)
        let runtime = ServiceRuntime(config: config, status: .ok(Usage(apiInfo: parsed), fetchedAt: Date()))
        let relay = relayPayloadJSON(states: [runtime], lastUpdated: nil)
        let text = String(decoding: relay, as: UTF8.self)
        XCTAssertTrue(text.contains("cloud_desktop"))
        XCTAssertTrue(text.contains("phanthyCode"))
        XCTAssertFalse(text.contains("accessToken"))
        let directory = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent(".build/phanthy-validation")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try relay.write(to: directory.appendingPathComponent("relay.json"))
        let progressDirectory = directory.deletingLastPathComponent().appendingPathComponent("phanthy-progress-validation")
        try FileManager.default.createDirectory(at: progressDirectory, withIntermediateDirectories: true)
        func capture(_ runtime: ServiceRuntime, width: CGFloat, name: String) throws -> Bool {
            let host = NSHostingView(rootView: ServiceCardView(runtime: runtime, onRefresh: {}).frame(width: width).padding(12).background(Color(white: 0.12)))
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width + 24, height: 360), styleMask: [.borderless], backing: .buffered, defer: false)
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
            try png.write(to: progressDirectory.appendingPathComponent(name + ".png"))
            if name == "after-card" { try png.write(to: directory.appendingPathComponent("card.png")) }
            let expected = try XCTUnwrap(NSColor(Theme.barColor(0)).usingColorSpace(bitmap.colorSpace))
            for y in stride(from: 0, to: bitmap.pixelsHigh, by: 4) {
                for x in stride(from: 0, to: bitmap.pixelsWide, by: 4) {
                    if let color = bitmap.colorAt(x: x, y: y),
                       abs(color.redComponent - expected.redComponent) < 0.03,
                       abs(color.greenComponent - expected.greenComponent) < 0.03,
                       abs(color.blueComponent - expected.blueComponent) < 0.03 { return true }
                }
            }
            return false
        }
        XCTAssertTrue(try capture(runtime, width: 360, name: "after-card"))
        XCTAssertTrue(try capture(runtime, width: 326, name: "after-326"))
        var hidden = config
        hidden.display.balance = false
        XCTAssertTrue(try capture(ServiceRuntime(config: hidden, status: runtime.status), width: 326, name: "balance-hidden-326"))
        var unavailable = parsed
        unavailable.quotas = parsed.quotas?.map {
            EnvironmentQuota(id: $0.id, name: $0.name, used: $0.used, remaining: $0.remaining,
                             total: 0, resetsAt: $0.resetsAt)
        }
        XCTAssertFalse(try capture(ServiceRuntime(config: config, status: .ok(Usage(apiInfo: unavailable), fetchedAt: Date())), width: 326, name: "zero-total-326"))
        for (name, used, total) in [("non-finite-used-326", Double.nan, 1000.0),
                                    ("infinite-used-326", .infinity, 1000.0),
                                    ("non-finite-total-326", 125.5, .infinity),
                                    ("overflow-used-326", Double.greatestFiniteMagnitude, Double.leastNonzeroMagnitude),
                                    ("negative-total-326", 125.5, -1.0)] {
            var invalidPercent = parsed
            invalidPercent.quotas = parsed.quotas?.map {
                EnvironmentQuota(id: $0.id, name: $0.name, used: used, remaining: $0.remaining,
                                 total: total, resetsAt: $0.resetsAt)
            }
            XCTAssertFalse(try capture(ServiceRuntime(config: config, status: .ok(Usage(apiInfo: invalidPercent), fetchedAt: Date())), width: 326, name: name))
        }
        _ = try capture(ServiceRuntime(config: config, status: .stale(Usage(apiInfo: parsed), cachedAt: Date(), error: "合成刷新失败")), width: 326, name: "stale-326")
        XCTAssertFalse(try capture(ServiceRuntime(config: config, status: .error("合成认证失败")), width: 326, name: "error-326"))
    }
}
