import XCTest
@testable import TokenDeck

final class FetcherParsingTests: XCTestCase {
    private let gateway = NewAPIFetcher(config: ServiceConfig(
        id: "test", title: "Gateway", accent: "#123456", category: .apiUsage, fetcher: .newAPI
    ))

    private func assertFailure(_ outcome: FetchOutcome, _ expected: String, line: UInt = #line) {
        guard case .failure(let message) = outcome else { return XCTFail("Expected failure", line: line) }
        XCTAssertEqual(message, expected, line: line)
    }

    func testClaudeParsesWindowsAndPlan() throws {
        let json = try JSONSerialization.jsonObject(with: Data(#"""
        {"plan_type":"pro", "five_hour":{"utilization":12.34,"resets_at":"2027-01-15T08:00:00Z"},
         "seven_day":{"utilization":"48.96","resets_at":null}}
        """#.utf8))
        guard case .success(let usage) = ClaudeFetcher().parse(json, status: 200) else { return XCTFail() }
        XCTAssertEqual(usage.plan, "Pro")
        XCTAssertEqual(usage.windows.map(\.kind), [.fiveHour, .weekly])
        XCTAssertEqual(usage.windows.map(\.pct), [12.3, 49])
        XCTAssertEqual(usage.windows.first?.resetAt, Date(timeIntervalSince1970: 1_800_000_000))
        XCTAssertNil(usage.windows.last?.resetAt)
    }

    func testClaudeChecksHTTPStatusBeforePayloadAndRejectsMalformedWindows() {
        let claude = ClaudeFetcher()
        assertFailure(claude.parse(NSNull(), status: 401), "Claude 登录已过期,请重新登录")
        assertFailure(claude.parse(NSNull(), status: 502), "接口请求失败 (HTTP 502)")
        assertFailure(claude.parse(NSNull(), status: 200), "接口返回结构异常")
        assertFailure(claude.parse(["five_hour": ["utilization": "NaN"]], status: 200),
                      "未解析到用量数据(接口结构可能已变)")
    }

    func testNewAPIConvertsBalanceUsageAndRequestCount() throws {
        let json = try JSONSerialization.jsonObject(with: Data(#"""
        {"success":true,"data":{"quota":"1250","used_quota":250,"request_count":"17"}}
        """#.utf8))
        guard case .success(let usage) = gateway.parse(json, status: 200, quotaPerUnit: 100, currency: "¥") else {
            return XCTFail()
        }
        let info = try XCTUnwrap(usage.balance)
        XCTAssertEqual(info.balance, 12.5)
        XCTAssertEqual(info.used, 2.5)
        XCTAssertEqual(info.currency, "¥")
        XCTAssertEqual(info.requestCount, 17)
    }

    func testNewAPIChecksHTTPStatusBeforePayloadAndRejectsMalformedBalance() {
        func parse(_ json: Any, status: Int) -> FetchOutcome {
            gateway.parse(json, status: status, quotaPerUnit: 500_000, currency: "$")
        }
        assertFailure(parse(NSNull(), status: 401), "Gateway 访问令牌已失效,请重新生成")
        assertFailure(parse(NSNull(), status: 503), "接口请求失败 (HTTP 503)")
        assertFailure(parse(NSNull(), status: 200), "接口返回结构异常")
        assertFailure(parse(["data": ["quota": false]], status: 200), "未解析到余额数据(接口结构可能已变)")
        let error: [String: Any] = ["success": false, "message": "invalid access token"]
        assertFailure(parse(error, status: 200), "Gateway 访问令牌无效,请重新生成")
    }

    func testNewAPIIgnoresOutOfRangeRequestCountAndUsesDefaultUnit() throws {
        let json = ["data": ["quota": "500000", "request_count": "1e100"]]
        guard case .success(let usage) = gateway.parse(json, status: 200, quotaPerUnit: 0, currency: "$") else {
            return XCTFail()
        }
        let info = try XCTUnwrap(usage.balance)
        XCTAssertEqual(info.balance, 1)
        XCTAssertNil(info.requestCount)
    }

    func testNewAPIPricingUsesVendorThenNameAndToleratesFailure() throws {
        let json = try JSONSerialization.jsonObject(with: Data(#"""
        {"vendors":[{"id":1,"name":"Test"}],"data":[{"model_name":"gpt-test","vendor_id":1},
         {"model_name":"claude-test"},{}]}
        """#.utf8))
        let models = gateway.parseModels(json, status: 200)
        XCTAssertEqual(models.map(\.name), ["gpt-test", "claude-test"])
        XCTAssertEqual(models.map(\.vendor), ["Test", "Anthropic"])
        XCTAssertTrue(gateway.parseModels(json, status: 502).isEmpty)
        XCTAssertTrue(gateway.parseModels(NSNull(), status: 200).isEmpty)
    }
}
