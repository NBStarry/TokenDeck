import Foundation

struct PhanthyFetcher: UsageFetcher {
    let serviceID: String
    var readToken: () async throws -> String = { try await CredentialStore.renewPhanthyToken() }
    var request: (String, [String: String]) async throws -> (Any, Int) = {
        try await Http.getJSON($0, headers: $1)
    }

    func fetch() async -> FetchOutcome {
        let token: String
        do { token = try await readToken() }
        catch let error as CredentialStore.PhanthyCredentialError { return .failure(error.localizedDescription) }
        catch { return .failure("Phanthy Code 凭据读取失败，请稍后刷新") }
        do {
            let (json, status) = try await request("https://code.phanthy.com/api/oauth/usage",
                ["Authorization": "Bearer \(token)", "Accept": "application/json"])
            if status == 401 || status == 403 {
                return .failure("Phanthy Code 认证失败，请通过官方客户端重新登录")
            }
            guard (200..<300).contains(status) else {
                return .failure("Phanthy Code 查询失败（HTTP \(status)）")
            }
            return parse(json)
        } catch { return .failure("Phanthy Code 查询失败，请稍后刷新") }
    }

    func parse(_ json: Any) -> FetchOutcome {
        guard let pools = (json as? [String: Any])?["environment_quotas"] as? [String: Any] else {
            return .failure("Phanthy Code 每日额度数据缺失")
        }
        var quotas: [EnvironmentQuota] = []
        let formatter = ISO8601DateFormatter()
        for (id, name) in [("cloud_desktop", "云桌面／服务器"), ("non_cloud", "非云端")] {
            guard let pool = pools[id] as? [String: Any],
                  let used = number(pool["used_credits"]), used >= 0,
                  let remaining = number(pool["remaining_credits"]), remaining >= 0,
                  let total = number(pool["total_credits"]), total >= 0,
                  let reset = pool["resets_at"] as? String else {
                return .failure("Phanthy Code 每日额度数据格式异常")
            }
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            var date = formatter.date(from: reset)
            if date == nil {
                formatter.formatOptions = [.withInternetDateTime]
                date = formatter.date(from: reset)
            }
            guard date != nil else { return .failure("Phanthy Code 重置时间格式异常") }
            quotas.append(EnvironmentQuota(id: id, name: name, used: used, remaining: remaining,
                                           total: total, resetsAt: reset))
        }
        return .success(Usage(apiInfo: APIInfo(balances: nil, isAvailable: nil, models: nil, quotas: quotas)))
    }

    private func number(_ value: Any?) -> Double? {
        guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(), n.doubleValue.isFinite else { return nil }
        return n.doubleValue
    }
}
