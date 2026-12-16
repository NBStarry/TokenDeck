import Foundation

// 契约镜像结构。字段名即 JSON 键(camelCase),与 Rust ServiceSnapshot / 手机 types.ts 对齐。
// 注意：直接编码 ServiceConfig 会得到 fetcher:"claudeOAuth"（Swift rawValue），
// 但契约要求 "claudeOauth"（手机 types.ts FetcherKind），因此这里使用 RelayConfig 镜像。

private struct RelayPayload: Encodable {
    let ts: String?
    let services: [RelayService]
    let config: RelayDisplayConfig?
    let routing: QuotaRoutingSnapshot?

    enum CodingKeys: String, CodingKey {
        case ts, services, config, routing
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(ts, forKey: .ts)
        try c.encode(services, forKey: .services)
        try c.encodeIfPresent(config, forKey: .config)
        try c.encodeIfPresent(routing, forKey: .routing)
    }
}

private struct RelayDisplayConfig: Encodable {
    let refreshSeconds: Int
    let alerts: UsageAlertConfig
    let services: [RelayConfig]
}

private struct RelayConfig: Encodable {
    let id: String
    let title: String
    let accent: String
    let category: String   // "subscription" | "apiUsage"
    let fetcher: String    // 与手机 FetcherKind 对齐，见 fetcherString。
    let credentialFile: String?
    let enabled: Bool
    let display: ServiceDisplayOptions
}

private struct RelayService: Encodable { let config: RelayConfig; let status: RelayStatus; let isCurrentAccount: Bool }
private struct RelayWindow: Encodable { let label: String; let pct: Double; let resetAt: String? }
private struct RelayModel: Encodable { let name: String; let vendor: String }
private struct RelayBalance: Encodable {
    let balance: Double; let used: Double; let currency: String
    let requestCount: Int?; let models: [RelayModel]
}
private struct RelayResetCredit: Encodable { let expiresAt: String?; let applicable: Bool }
private struct RelayResetCredits: Encodable {
    let availableCount: Int; let applicableCount: Int?; let credits: [RelayResetCredit]?
}
private struct RelayUsage: Encodable {
    let plan: String?; let windows: [RelayWindow]; let balance: RelayBalance?
    let apiInfo: APIInfo?
    let resetCredits: RelayResetCredits?
    let codexCredits: CodexCredits?
}
// status: { kind, usage?, fetchedAt?, cachedAt?, error?, message? }
private struct RelayStatus: Encodable {
    let kind: String
    let usage: RelayUsage?
    let fetchedAt: String?
    let cachedAt: String?
    let error: String?
    let message: String?
}

private func iso(_ d: Date?) -> String? {
    d?.formatted(Date.ISO8601FormatStyle(timeZone: TimeZone(secondsFromGMT: 0)!))
}

private func finite(_ value: Double, fallback: Double = 0) -> Double {
    value.isFinite ? value : fallback
}

private func finiteOptional(_ value: Double?) -> Double? {
    guard let value, value.isFinite else { return nil }
    return value
}

private func sanitizeAPIInfo(_ info: APIInfo) -> APIInfo {
    let balances = info.balances?.map { b in
        APIBalance(
            currency: b.currency,
            total: finite(b.total),
            toppedUp: finite(b.toppedUp),
            granted: finite(b.granted)
        )
    }
    let openRouter = info.openRouter.map { r in
        OpenRouterInfo(
            scope: r.scope,
            used: finite(r.used),
            remaining: finiteOptional(r.remaining),
            limit: finiteOptional(r.limit),
            reset: r.reset
        )
    }
    let quotas = info.quotas?.map { q in
        EnvironmentQuota(
            id: q.id,
            name: q.name,
            used: finite(q.used),
            remaining: finite(q.remaining),
            total: finite(q.total),
            resetsAt: q.resetsAt
        )
    }
    return APIInfo(
        balances: balances,
        isAvailable: info.isAvailable,
        models: info.models,
        openRouter: openRouter,
        quotas: quotas
    )
}

// 将 BillingCategory 转换为契约 JSON 字符串（与手机 types.ts 对齐）。
private func categoryString(_ c: BillingCategory) -> String {
    switch c {
    case .subscription: return "subscription"
    case .apiUsage: return "apiUsage"
    }
}

// 将 FetcherKind 转换为契约 JSON 字符串（与手机 types.ts 对齐）。
// Swift rawValue: "claudeOAuth"（大写 A），契约要求 "claudeOauth"（小写 a）。
private func fetcherString(_ f: FetcherKind) -> String {
    switch f {
    case .claudeOAuth: return "claudeOauth"
    case .codexWham:   return "codexWham"
    case .antigravityLocal: return "unsupported" // Prevent older mobile decoders from crashing.
    case .newAPI:      return "newAPI"
    case .deepseek: return "deepseek"
    case .yicloud: return "yicloud"
    case .yichuan: return "yichuan"
    case .phanthyCode: return "phanthyCode"
    case .openRouter: return "unsupported" // Older mobile decoders must still accept the snapshot.
    case .unsupported: return "unsupported"
    }
}

private func mapConfig(_ c: ServiceConfig) -> RelayConfig {
    let title = c.id == "codex" ? "Codex" : c.title
    return RelayConfig(
        id: c.id,
        title: title,
        accent: c.accent,
        category: categoryString(c.category),
        fetcher: fetcherString(c.fetcher),
        credentialFile: nil,
        enabled: c.enabled,
        display: c.display
    )
}

private func mapUsage(_ u: Usage) -> RelayUsage {
    RelayUsage(
        plan: u.plan,
        windows: u.windows.map {
            RelayWindow(label: $0.label, pct: min(100, max(0, finite($0.pct))), resetAt: iso($0.resetAt))
        },
        balance: u.balance.map { b in
            RelayBalance(balance: finite(b.balance), used: finite(b.used), currency: b.currency,
                         requestCount: b.requestCount,
                         models: b.models.map { RelayModel(name: $0.name, vendor: $0.vendor) })
        },
        apiInfo: u.apiInfo.map(sanitizeAPIInfo),
        resetCredits: u.resetCredits.map { r in
            RelayResetCredits(availableCount: r.availableCount, applicableCount: r.applicableCount,
                              credits: r.credits?.map { RelayResetCredit(expiresAt: iso($0.expiresAt), applicable: $0.applicable) })
        },
        codexCredits: u.codexCredits.map {
            CodexCredits(balance: finiteOptional($0.balance), unlimited: $0.unlimited)
        })
}

private func mapStatus(_ s: ServiceStatus) -> RelayStatus {
    switch s {
    case .loading:
        return RelayStatus(kind: "loading", usage: nil, fetchedAt: nil, cachedAt: nil, error: nil, message: nil)
    case .ok(let u, let at):
        return RelayStatus(kind: "ok", usage: mapUsage(u), fetchedAt: iso(at), cachedAt: nil, error: nil, message: nil)
    case .stale(let u, let cachedAt, let err):
        return RelayStatus(kind: "stale", usage: mapUsage(u), fetchedAt: nil, cachedAt: iso(cachedAt), error: err, message: nil)
    case .error(let msg):
        return RelayStatus(kind: "error", usage: nil, fetchedAt: nil, cachedAt: nil, error: nil, message: msg)
    }
}

/// 严格编码中转响应 JSON：编码失败时抛错，绝不静默返回空列表。
func encodeRelayPayloadJSON(
    states: [ServiceRuntime],
    lastUpdated: Date?,
    config: AppConfig? = nil,
    routing: QuotaRoutingSnapshot? = nil
) throws -> Data {
    let payload = RelayPayload(
        ts: iso(lastUpdated),
        services: states.map {
            RelayService(
                config: mapConfig($0.config),
                status: mapStatus($0.status),
                isCurrentAccount: $0.isCurrentAccount
            )
        },
        config: config.map { settings in
            RelayDisplayConfig(
                refreshSeconds: settings.refreshSeconds,
                alerts: settings.alerts,
                services: states.map { mapConfig($0.config) } + settings.services.filter { !$0.enabled }.map(mapConfig)
            )
        },
        routing: routing?.sanitized()
    )
    let enc = JSONEncoder()
    enc.outputFormatting = [.withoutEscapingSlashes]
    return try enc.encode(payload)
}

/// 兼容旧调用点；编码失败返回空 Data（由 RelayServer 判定为 HTTP 500，绝不返回 200 空列表）。
func relayPayloadJSON(
    states: [ServiceRuntime],
    lastUpdated: Date?,
    config: AppConfig? = nil,
    routing: QuotaRoutingSnapshot? = nil
) -> Data {
    (try? encodeRelayPayloadJSON(states: states, lastUpdated: lastUpdated, config: config, routing: routing)) ?? Data()
}

/// 按版本号懒序列化的中转快照缓存：状态变更仅递增版本号，无手机拉取时零编码开销。
final class RelaySnapshotCache: @unchecked Sendable {
    struct Input {
        let states: [ServiceRuntime]
        let lastUpdated: Date?
        let config: AppConfig?
        let routing: QuotaRoutingSnapshot?

        init(
            states: [ServiceRuntime],
            lastUpdated: Date?,
            config: AppConfig? = nil,
            routing: QuotaRoutingSnapshot? = nil
        ) {
            self.states = states
            self.lastUpdated = lastUpdated
            self.config = config
            self.routing = routing
        }
    }

    private let lock = NSLock()
    private var version: UInt64 = 1
    private var encodedVersion: UInt64 = 0
    private var cachedData: Data?
    private var latestInput: Input
    private let encoder: @Sendable (Input) throws -> Data
    private var _encodeCount: Int = 0

    var encodeCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return _encodeCount
    }

    init(
        initial: Input,
        encoder: @escaping @Sendable (Input) throws -> Data = { input in
            try encodeRelayPayloadJSON(
                states: input.states,
                lastUpdated: input.lastUpdated,
                config: input.config,
                routing: input.routing
            )
        }
    ) {
        self.latestInput = initial
        self.encoder = encoder
    }

    func update(
        states: [ServiceRuntime],
        lastUpdated: Date?,
        config: AppConfig? = nil,
        routing: QuotaRoutingSnapshot?
    ) {
        lock.lock()
        latestInput = Input(states: states, lastUpdated: lastUpdated, config: config, routing: routing)
        version &+= 1
        lock.unlock()
    }

    func data() -> Data? {
        lock.lock()
        if encodedVersion == version, let cached = cachedData {
            lock.unlock()
            return cached
        }
        let targetVersion = version
        let snapshotInput = latestInput
        lock.unlock()

        let encoded = try? encoder(snapshotInput)

        lock.lock()
        _encodeCount += 1
        if version == targetVersion {
            cachedData = encoded
            encodedVersion = targetVersion
        }
        lock.unlock()
        return encoded
    }
}
