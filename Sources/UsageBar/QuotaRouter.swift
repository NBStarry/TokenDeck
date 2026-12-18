import Foundation
import Darwin

/// 三池水位等级（全栈统一枚举字符串）。
enum QuotaTier: String, Codable, Equatable, Sendable {
    case surplus = "SURPLUS"
    case normal = "NORMAL"
    case throttled = "THROTTLED"
    case critical = "CRITICAL"
    case unknown = "UNKNOWN"

    var displayLabel: String {
        switch self {
        case .surplus: return "过剩"
        case .normal: return "正常"
        case .throttled: return "偏紧"
        case .critical: return "熔断"
        case .unknown: return "未接入"
        }
    }

    init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = QuotaTier(rawValue: raw) ?? .unknown
    }
}

/// 路由快照数据源元信息（零 PII）。
struct RoutingSources: Codable, Equatable, Sendable {
    let antigravityObservedAt: String?
    let codexSyncedAt: String?
    let codexActiveDetected: Bool

    enum CodingKeys: String, CodingKey {
        case antigravityObservedAt, codexSyncedAt, codexActiveDetected
    }

    init(antigravityObservedAt: String?, codexSyncedAt: String?, codexActiveDetected: Bool) {
        self.antigravityObservedAt = antigravityObservedAt
        self.codexSyncedAt = codexSyncedAt
        self.codexActiveDetected = codexActiveDetected
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        antigravityObservedAt = try c.decodeIfPresent(String.self, forKey: .antigravityObservedAt)
        codexSyncedAt = try c.decodeIfPresent(String.self, forKey: .codexSyncedAt)
        codexActiveDetected = try c.decodeIfPresent(Bool.self, forKey: .codexActiveDetected) ?? false
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(antigravityObservedAt, forKey: .antigravityObservedAt)
        try c.encode(codexSyncedAt, forKey: .codexSyncedAt)
        try c.encode(codexActiveDetected, forKey: .codexActiveDetected)
    }
}

/// 单个订阅池（Gemini / Claude）的水位与节奏状态。
/// 注意：rem5h / remWk 全栈均为「剩余 % (0..100)」。
struct RoutingPoolStatus: Codable, Equatable, Sendable {
    let available: Bool
    let stale: Bool
    let tier: QuotaTier
    let prevTier: QuotaTier?
    let tierChangedAt: String?
    let rem5h: Double?
    let reset5hAt: String?
    let unstarted5h: Bool
    let remWk: Double?
    let resetWkAt: String?
    let elapsedWkPct: Double?
    let paceRatio: Double?

    static let unavailable = RoutingPoolStatus(
        available: false,
        stale: false,
        tier: .unknown,
        prevTier: nil,
        tierChangedAt: nil,
        rem5h: nil,
        reset5hAt: nil,
        unstarted5h: false,
        remWk: nil,
        resetWkAt: nil,
        elapsedWkPct: nil,
        paceRatio: nil
    )

    enum CodingKeys: String, CodingKey {
        case available, stale, tier, prevTier, tierChangedAt
        case rem5h, reset5hAt, unstarted5h
        case remWk, resetWkAt, elapsedWkPct, paceRatio
    }

    init(
        available: Bool,
        stale: Bool,
        tier: QuotaTier,
        prevTier: QuotaTier?,
        tierChangedAt: String?,
        rem5h: Double?,
        reset5hAt: String?,
        unstarted5h: Bool,
        remWk: Double?,
        resetWkAt: String?,
        elapsedWkPct: Double?,
        paceRatio: Double?
    ) {
        self.available = available
        self.stale = stale
        self.tier = tier
        self.prevTier = prevTier
        self.tierChangedAt = tierChangedAt
        self.rem5h = QuotaRouter.sanitizeOptional(rem5h)
        self.reset5hAt = reset5hAt
        self.unstarted5h = unstarted5h
        self.remWk = QuotaRouter.sanitizeOptional(remWk)
        self.resetWkAt = resetWkAt
        self.elapsedWkPct = QuotaRouter.sanitizeOptional(elapsedWkPct)
        self.paceRatio = QuotaRouter.sanitizeOptional(paceRatio)
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        available = try c.decodeIfPresent(Bool.self, forKey: .available) ?? false
        stale = try c.decodeIfPresent(Bool.self, forKey: .stale) ?? false
        tier = try c.decodeIfPresent(QuotaTier.self, forKey: .tier) ?? .unknown
        prevTier = try c.decodeIfPresent(QuotaTier.self, forKey: .prevTier)
        tierChangedAt = try c.decodeIfPresent(String.self, forKey: .tierChangedAt)
        rem5h = QuotaRouter.sanitizeOptional(try c.decodeIfPresent(Double.self, forKey: .rem5h))
        reset5hAt = try c.decodeIfPresent(String.self, forKey: .reset5hAt)
        unstarted5h = try c.decodeIfPresent(Bool.self, forKey: .unstarted5h) ?? false
        remWk = QuotaRouter.sanitizeOptional(try c.decodeIfPresent(Double.self, forKey: .remWk))
        resetWkAt = try c.decodeIfPresent(String.self, forKey: .resetWkAt)
        elapsedWkPct = QuotaRouter.sanitizeOptional(try c.decodeIfPresent(Double.self, forKey: .elapsedWkPct))
        paceRatio = QuotaRouter.sanitizeOptional(try c.decodeIfPresent(Double.self, forKey: .paceRatio))
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(available, forKey: .available)
        try c.encode(stale, forKey: .stale)
        try c.encode(tier, forKey: .tier)
        try c.encode(prevTier, forKey: .prevTier)
        try c.encode(tierChangedAt, forKey: .tierChangedAt)
        try c.encode(QuotaRouter.sanitizeOptional(rem5h), forKey: .rem5h)
        try c.encode(reset5hAt, forKey: .reset5hAt)
        try c.encode(unstarted5h, forKey: .unstarted5h)
        try c.encode(QuotaRouter.sanitizeOptional(remWk), forKey: .remWk)
        try c.encode(resetWkAt, forKey: .resetWkAt)
        try c.encode(QuotaRouter.sanitizeOptional(elapsedWkPct), forKey: .elapsedWkPct)
        try c.encode(QuotaRouter.sanitizeOptional(paceRatio), forKey: .paceRatio)
    }

    func sanitized() -> RoutingPoolStatus {
        RoutingPoolStatus(
            available: available,
            stale: stale,
            tier: tier,
            prevTier: prevTier,
            tierChangedAt: tierChangedAt,
            rem5h: rem5h,
            reset5hAt: reset5hAt,
            unstarted5h: unstarted5h,
            remWk: remWk,
            resetWkAt: resetWkAt,
            elapsedWkPct: elapsedWkPct,
            paceRatio: paceRatio
        )
    }
}

/// Codex 主耗账号元信息（无邮箱/无凭据）。
struct CodexPrimaryPoolInfo: Codable, Equatable, Sendable {
    let shortId: String
    let serviceId: String
    let isExactCurrent: Bool
    let plan: String
    let resetCreditsApplicable: Int
    let earliestCreditExpiresAt: String?

    enum CodingKeys: String, CodingKey {
        case shortId, serviceId, isExactCurrent, plan, resetCreditsApplicable, earliestCreditExpiresAt
    }

    init(
        shortId: String,
        serviceId: String,
        isExactCurrent: Bool,
        plan: String,
        resetCreditsApplicable: Int,
        earliestCreditExpiresAt: String?
    ) {
        self.shortId = shortId
        self.serviceId = serviceId
        self.isExactCurrent = isExactCurrent
        self.plan = plan
        self.resetCreditsApplicable = max(0, resetCreditsApplicable)
        self.earliestCreditExpiresAt = earliestCreditExpiresAt
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        shortId = try c.decodeIfPresent(String.self, forKey: .shortId) ?? ""
        serviceId = try c.decodeIfPresent(String.self, forKey: .serviceId) ?? ""
        isExactCurrent = try c.decodeIfPresent(Bool.self, forKey: .isExactCurrent) ?? false
        plan = try c.decodeIfPresent(String.self, forKey: .plan) ?? "Codex"
        resetCreditsApplicable = max(0, try c.decodeIfPresent(Int.self, forKey: .resetCreditsApplicable) ?? 0)
        earliestCreditExpiresAt = try c.decodeIfPresent(String.self, forKey: .earliestCreditExpiresAt)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(shortId, forKey: .shortId)
        try c.encode(serviceId, forKey: .serviceId)
        try c.encode(isExactCurrent, forKey: .isExactCurrent)
        try c.encode(plan, forKey: .plan)
        try c.encode(resetCreditsApplicable, forKey: .resetCreditsApplicable)
        try c.encode(earliestCreditExpiresAt, forKey: .earliestCreditExpiresAt)
    }
}

/// 最优健康备用 Codex 账号摘要。
struct CodexBackupPoolInfo: Codable, Equatable, Sendable {
    let shortId: String
    let serviceId: String
    let remWk: Double

    enum CodingKeys: String, CodingKey {
        case shortId, serviceId, remWk
    }

    init(shortId: String, serviceId: String, remWk: Double) {
        self.shortId = shortId
        self.serviceId = serviceId
        self.remWk = QuotaRouter.sanitizeFinite(remWk)
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        shortId = try c.decodeIfPresent(String.self, forKey: .shortId) ?? ""
        serviceId = try c.decodeIfPresent(String.self, forKey: .serviceId) ?? ""
        remWk = QuotaRouter.sanitizeFinite(try c.decodeIfPresent(Double.self, forKey: .remWk) ?? 0)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(shortId, forKey: .shortId)
        try c.encode(serviceId, forKey: .serviceId)
        try c.encode(QuotaRouter.sanitizeFinite(remWk), forKey: .remWk)
    }

    func sanitized() -> CodexBackupPoolInfo {
        CodexBackupPoolInfo(shortId: shortId, serviceId: serviceId, remWk: remWk)
    }
}

/// Codex 池状态（与 RoutingPoolStatus 同级展开 + primary/bestBackup/healthyAccountCount 扩展字段）。
struct CodexRoutingPoolStatus: Codable, Equatable, Sendable {
    let available: Bool
    let stale: Bool
    let tier: QuotaTier
    let prevTier: QuotaTier?
    let tierChangedAt: String?
    let rem5h: Double?
    let reset5hAt: String?
    let unstarted5h: Bool
    let remWk: Double?
    let resetWkAt: String?
    let elapsedWkPct: Double?
    let paceRatio: Double?
    let primary: CodexPrimaryPoolInfo?
    let bestBackup: CodexBackupPoolInfo?
    let healthyAccountCount: Int

    static let unavailable = CodexRoutingPoolStatus(
        base: .unavailable,
        primary: nil,
        bestBackup: nil,
        healthyAccountCount: 0
    )

    var asPoolStatus: RoutingPoolStatus {
        RoutingPoolStatus(
            available: available,
            stale: stale,
            tier: tier,
            prevTier: prevTier,
            tierChangedAt: tierChangedAt,
            rem5h: rem5h,
            reset5hAt: reset5hAt,
            unstarted5h: unstarted5h,
            remWk: remWk,
            resetWkAt: resetWkAt,
            elapsedWkPct: elapsedWkPct,
            paceRatio: paceRatio
        )
    }

    enum CodingKeys: String, CodingKey {
        case available, stale, tier, prevTier, tierChangedAt
        case rem5h, reset5hAt, unstarted5h
        case remWk, resetWkAt, elapsedWkPct, paceRatio
        case primary, bestBackup, healthyAccountCount
    }

    init(
        base: RoutingPoolStatus,
        primary: CodexPrimaryPoolInfo?,
        bestBackup: CodexBackupPoolInfo?,
        healthyAccountCount: Int
    ) {
        self.available = base.available
        self.stale = base.stale
        self.tier = base.tier
        self.prevTier = base.prevTier
        self.tierChangedAt = base.tierChangedAt
        self.rem5h = QuotaRouter.sanitizeOptional(base.rem5h)
        self.reset5hAt = base.reset5hAt
        self.unstarted5h = base.unstarted5h
        self.remWk = QuotaRouter.sanitizeOptional(base.remWk)
        self.resetWkAt = base.resetWkAt
        self.elapsedWkPct = QuotaRouter.sanitizeOptional(base.elapsedWkPct)
        self.paceRatio = QuotaRouter.sanitizeOptional(base.paceRatio)
        self.primary = primary
        self.bestBackup = bestBackup?.sanitized()
        self.healthyAccountCount = max(0, healthyAccountCount)
    }

    init(from decoder: Decoder) throws {
        let base = try RoutingPoolStatus(from: decoder)
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let primary = try c.decodeIfPresent(CodexPrimaryPoolInfo.self, forKey: .primary)
        let bestBackup = try c.decodeIfPresent(CodexBackupPoolInfo.self, forKey: .bestBackup)
        let healthy = try c.decodeIfPresent(Int.self, forKey: .healthyAccountCount) ?? 0
        self.init(base: base, primary: primary, bestBackup: bestBackup, healthyAccountCount: healthy)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(available, forKey: .available)
        try c.encode(stale, forKey: .stale)
        try c.encode(tier, forKey: .tier)
        try c.encode(prevTier, forKey: .prevTier)
        try c.encode(tierChangedAt, forKey: .tierChangedAt)
        try c.encode(QuotaRouter.sanitizeOptional(rem5h), forKey: .rem5h)
        try c.encode(reset5hAt, forKey: .reset5hAt)
        try c.encode(unstarted5h, forKey: .unstarted5h)
        try c.encode(QuotaRouter.sanitizeOptional(remWk), forKey: .remWk)
        try c.encode(resetWkAt, forKey: .resetWkAt)
        try c.encode(QuotaRouter.sanitizeOptional(elapsedWkPct), forKey: .elapsedWkPct)
        try c.encode(QuotaRouter.sanitizeOptional(paceRatio), forKey: .paceRatio)
        try c.encode(primary, forKey: .primary)
        try c.encode(bestBackup?.sanitized(), forKey: .bestBackup)
        try c.encode(healthyAccountCount, forKey: .healthyAccountCount)
    }

    func sanitized() -> CodexRoutingPoolStatus {
        CodexRoutingPoolStatus(
            base: asPoolStatus.sanitized(),
            primary: primary,
            bestBackup: bestBackup?.sanitized(),
            healthyAccountCount: healthyAccountCount
        )
    }
}

struct RoutingPools: Codable, Equatable, Sendable {
    let gemini: RoutingPoolStatus
    let claude: RoutingPoolStatus
    let codex: CodexRoutingPoolStatus

    func sanitized() -> RoutingPools {
        RoutingPools(
            gemini: gemini.sanitized(),
            claude: claude.sanitized(),
            codex: codex.sanitized()
        )
    }
}

/// 可执行或提示性路由行动项。
struct RoutingAction: Codable, Equatable, Sendable, Identifiable {
    let kind: String
    let label: String
    let targetShortId: String?
    let targetServiceId: String?

    var id: String { "\(kind):\(targetServiceId ?? label)" }

    enum CodingKeys: String, CodingKey {
        case kind, label, targetShortId, targetServiceId
    }

    init(kind: String, label: String, targetShortId: String? = nil, targetServiceId: String? = nil) {
        self.kind = kind
        self.label = label
        self.targetShortId = targetShortId
        self.targetServiceId = targetServiceId
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        kind = try c.decodeIfPresent(String.self, forKey: .kind) ?? ""
        label = try c.decodeIfPresent(String.self, forKey: .label) ?? ""
        targetShortId = try c.decodeIfPresent(String.self, forKey: .targetShortId)
        targetServiceId = try c.decodeIfPresent(String.self, forKey: .targetServiceId)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(kind, forKey: .kind)
        try c.encode(label, forKey: .label)
        try c.encode(targetShortId, forKey: .targetShortId)
        try c.encode(targetServiceId, forKey: .targetServiceId)
    }
}

/// T1–T7 任务分流推荐条目。
struct RoutingTask: Codable, Equatable, Sendable, Identifiable {
    let id: String          // "T1".."T7"
    let label: String
    let pool: String        // "codex" | "claude" | "gemini"
    let model: String
    let effort: String      // "low" | "med" | "high" | "xhigh"
    let overflow: String
    let note: String
}

struct RoutingAdvice: Codable, Equatable, Sendable {
    let headline: String
    let summary: String
    let actions: [RoutingAction]
    let tasks: [RoutingTask]
}

/// 全栈统一路由 SSOT 快照（落盘 ~/.cache/usage-dashboard/routing-status.json 及 Relay 顶层 routing 字段）。
struct QuotaRoutingSnapshot: Codable, Equatable, Sendable {
    static let currentSchemaVersion = 1
    static let defaultProducer = "tokendeck-macos"
    static let defaultStaleAfterSeconds = 900

    let schemaVersion: Int
    let producer: String
    let generatedAt: String
    let staleAfterSeconds: Int
    let sources: RoutingSources
    let pools: RoutingPools
    let routing: RoutingAdvice

    var hasAnyAvailablePool: Bool {
        pools.gemini.available || pools.claude.available || pools.codex.available
    }

    var generatedAtDate: Date? {
        QuotaRouter.parseISO(generatedAt)
    }

    /// 整体快照是否过期（超过 staleAfterSeconds，或全部可用池均为 stale）。
    func isSnapshotStale(at now: Date = Date()) -> Bool {
        if let gen = generatedAtDate, now.timeIntervalSince(gen) > Double(staleAfterSeconds) {
            return true
        }
        let availablePools = [pools.gemini, pools.claude, pools.codex.asPoolStatus].filter(\.available)
        return !availablePools.isEmpty && availablePools.allSatisfy(\.stale)
    }

    /// 若整体快照处于过期态，返回已过期/距上次观测的分钟数（供 UI 显示「缓存 Xm」胶囊）。
    func staleAgeMinutes(at now: Date = Date()) -> Int? {
        guard isSnapshotStale(at: now) else { return nil }
        var oldestSource: Date?
        if let gen = generatedAtDate, now.timeIntervalSince(gen) > Double(staleAfterSeconds) {
            oldestSource = gen
        }
        for iso in [sources.antigravityObservedAt, sources.codexSyncedAt].compactMap({ $0 }) {
            if let d = QuotaRouter.parseISO(iso) {
                if let current = oldestSource {
                    oldestSource = min(current, d)
                } else {
                    oldestSource = d
                }
            }
        }
        guard let ref = oldestSource ?? generatedAtDate else { return nil }
        return max(1, Int(now.timeIntervalSince(ref) / 60.0))
    }

    func sanitized() -> QuotaRoutingSnapshot {
        QuotaRoutingSnapshot(
            schemaVersion: schemaVersion,
            producer: producer,
            generatedAt: generatedAt,
            staleAfterSeconds: staleAfterSeconds,
            sources: sources,
            pools: pools.sanitized(),
            routing: routing
        )
    }
}

/// 纯函数路由计算器与 SSOT 原子落盘管理。
enum QuotaRouter {
    static let weekHours: Double = 168.0
    static let staleHours: Double = 2.0
    static let codexDropStaleHours: Double = 48.0

    static var defaultStatusURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".cache/usage-dashboard/routing-status.json")
    }

    /// 纯数据输入：供单测与 UsageStore 传入，无需依赖磁盘或 UI。
    struct AntigravityInput: Sendable {
        let observedAt: Date?
        let isStale: Bool
        let gemini: AntigravityPoolSnapshot?
        let claude: AntigravityPoolSnapshot?

        init(
            observedAt: Date?,
            isStale: Bool,
            gemini: AntigravityPoolSnapshot?,
            claude: AntigravityPoolSnapshot?
        ) {
            self.observedAt = observedAt
            self.isStale = isStale
            self.gemini = gemini
            self.claude = claude
        }

        init(snapshot: AntigravityLocalSnapshot) {
            self.observedAt = snapshot.observedAt
            self.isStale = snapshot.isStale
            self.gemini = snapshot.gemini
            self.claude = snapshot.claude
        }
    }

    struct CodexAccountInput: Sendable {
        let serviceId: String
        let orderIndex: Int
        let plan: String?
        let rem5h: Double?
        let reset5hAt: Date?
        let remWk: Double?
        let resetWkAt: Date?
        let syncedAt: Date?
        let isStale: Bool
        let isHealthy: Bool
        let resetCreditsApplicable: Int
        let earliestCreditExpiresAt: Date?

        var hasAnyQuota: Bool { rem5h != nil || remWk != nil }
    }

    struct PreviousPoolState: Sendable, Equatable {
        let tier: QuotaTier
        let tierChangedAt: String?
        var primaryServiceId: String? = nil
    }

    struct PreviousState: Sendable, Equatable {
        let gemini: PreviousPoolState?
        let claude: PreviousPoolState?
        let codex: PreviousPoolState?

        init(gemini: PreviousPoolState? = nil, claude: PreviousPoolState? = nil, codex: PreviousPoolState? = nil) {
            self.gemini = gemini
            self.claude = claude
            self.codex = codex
        }

        init(snapshot: QuotaRoutingSnapshot) {
            self.gemini = PreviousPoolState(tier: snapshot.pools.gemini.tier, tierChangedAt: snapshot.pools.gemini.tierChangedAt)
            self.claude = PreviousPoolState(tier: snapshot.pools.claude.tier, tierChangedAt: snapshot.pools.claude.tierChangedAt)
            self.codex = PreviousPoolState(tier: snapshot.pools.codex.tier,
                                           tierChangedAt: snapshot.pools.codex.tierChangedAt,
                                           primaryServiceId: snapshot.pools.codex.primary?.serviceId)
        }
    }

    // MARK: - Core Pure Functions (与 Python quota_router_hud.py 100% 对齐)

    static func sanitizeFinite(_ value: Double, fallback: Double = 0) -> Double {
        value.isFinite ? value : fallback
    }

    static func sanitizeOptional(_ value: Double?) -> Double? {
        guard let value, value.isFinite else { return nil }
        return value
    }

    static func clamp(_ value: Double, lo: Double, hi: Double) -> Double {
        guard value.isFinite else { return lo }
        return max(lo, min(hi, value))
    }

    static func formatISO(_ date: Date?) -> String? {
        date?.formatted(Date.ISO8601FormatStyle(timeZone: TimeZone(secondsFromGMT: 0)!))
    }

    static func parseISO(_ value: String?) -> Date? {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else {
            return nil
        }
        if let d = try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(value) {
            return d
        }
        return try? Date.ISO8601FormatStyle().parse(value)
    }

    static func shortAccountID(from serviceID: String) -> String {
        let stripped = serviceID.hasPrefix("codex-") ? String(serviceID.dropFirst(6)) : serviceID
        return String(stripped.prefix(4))
    }

    /// 过期窗口守卫：若 resetAt <= now && observedAt < resetAt，则该窗口已重置过期，不参与降级判定。
    static func isWindowExpired(resetAt: Date?, observedAt: Date?, now: Date) -> Bool {
        guard let resetAt, let observedAt else { return false }
        return resetAt <= now && observedAt < resetAt
    }

    /// 计算周进度百分比与消耗节奏比。
    /// elapsedWkPct = clamp((168 - tLeftWkH) / 168 * 100, 0, 100)
    /// paceRatio = (100 - remWk) / max(elapsedWkPct, 5.0)
    static func computeWeeklyPace(remWk: Double?, tLeftWkH: Double?) -> (elapsedWkPct: Double?, paceRatio: Double?) {
        guard let remWk, remWk.isFinite, let tLeftWkH, tLeftWkH.isFinite else {
            return (nil, nil)
        }
        let elapsed = clamp((weekHours - tLeftWkH) / weekHours * 100.0, lo: 0.0, hi: 100.0)
        let used = clamp(100.0 - remWk, lo: 0.0, hi: 100.0)
        let pace = used / max(elapsed, 5.0)
        let roundedElapsed = (elapsed * 10.0).rounded() / 10.0
        let roundedPace = (pace * 100.0).rounded() / 100.0
        return (sanitizeOptional(roundedElapsed), sanitizeOptional(roundedPace))
    }

    /// 水位分级与滞回判定（严格遵守 #11 第 3 节算法）。
    static func classifyTier(
        rem5h: Double?,
        remWk: Double?,
        tLeftWkH: Double?,
        elapsedWkPct: Double?,
        paceRatio: Double?,
        prevTier: QuotaTier? = nil
    ) -> QuotaTier {
        let r5 = sanitizeOptional(rem5h)
        let rW = sanitizeOptional(remWk)
        let tW = sanitizeOptional(tLeftWkH)
        let el = sanitizeOptional(elapsedWkPct)
        let pace = sanitizeOptional(paceRatio)

        if r5 == nil && rW == nil {
            return .unknown
        }

        let usedWk = rW.map { clamp(100.0 - $0, lo: 0.0, hi: 100.0) } ?? 0.0

        // 1. CRITICAL（10%+ 滞回）
        let enterCritical = (r5 != nil && r5! < 10.0) || (rW != nil && rW! < 10.0)
        let recoverCritical = (r5 == nil || r5! > 25.0) && (rW == nil || rW! > 20.0)
        if enterCritical || (prevTier == .critical && !recoverCritical) {
            return .critical
        }

        // 2. THROTTLED（滞回；节奏触发要求周已用 >= 20%）
        let enterThrottled = (r5 != nil && r5! < 30.0)
            || (rW != nil && rW! < 25.0)
            || (pace != nil && pace! > 1.35 && usedWk >= 20.0)
        let recoverThrottled = (r5 == nil || r5! > 40.0)
            && (rW == nil || rW! > 35.0)
            && (pace == nil || pace! < 1.2 || usedWk < 20.0)
        if enterThrottled || (prevTier == .throttled && !recoverThrottled) {
            return .throttled
        }

        // 3. SURPLUS（临期清仓或低节奏余量 + 周重置防卡死守卫）
        let enterSurplusExpiry = (rW != nil && rW! > 60.0)
            && (tW != nil && tW! < 72.0)
            && (r5 == nil || r5! >= 40.0)
        let enterSurplusUnderused = (rW != nil && rW! > 60.0)
            && (el != nil && el! >= 25.0)
            && (pace != nil && pace! < 0.6)
            && (r5 == nil || r5! > 60.0)
        let keepSurplusWindowValid = (tW != nil && tW! < 84.0)
            || (el != nil && el! >= 20.0 && pace != nil && pace! < 0.75)
        let keepSurplus = prevTier == .surplus
            && (rW != nil && rW! >= 50.0)
            && (r5 == nil || r5! >= 45.0)
            && keepSurplusWindowValid

        if enterSurplusExpiry || enterSurplusUnderused || keepSurplus {
            return .surplus
        }

        return .normal
    }

    // MARK: - Full Routing Snapshot Evaluation

    static func evaluate(
        antigravity: AntigravityInput?,
        codexAccounts: [CodexAccountInput],
        currentAccountID: String?,
        previous: PreviousState? = nil,
        now: Date = Date()
    ) -> QuotaRoutingSnapshot {
        let nowISO = formatISO(now) ?? ""

        let geminiPool = buildAntigravityPoolStatus(
            pool: antigravity?.gemini,
            observedAt: antigravity?.observedAt,
            isStale: antigravity?.isStale ?? false,
            previous: previous?.gemini,
            now: now,
            nowISO: nowISO
        )
        let claudePool = buildAntigravityPoolStatus(
            pool: antigravity?.claude,
            observedAt: antigravity?.observedAt,
            isStale: antigravity?.isStale ?? false,
            previous: previous?.claude,
            now: now,
            nowISO: nowISO
        )
        let (codexPool, codexSyncedAt, codexActiveDetected) = buildCodexPoolStatus(
            accounts: codexAccounts,
            currentAccountID: currentAccountID,
            previous: previous?.codex,
            now: now,
            nowISO: nowISO
        )

        let pools = RoutingPools(gemini: geminiPool, claude: claudePool, codex: codexPool)
        let advice = buildAdvice(pools: pools)
        let sources = RoutingSources(
            antigravityObservedAt: formatISO(antigravity?.observedAt),
            codexSyncedAt: formatISO(codexSyncedAt),
            codexActiveDetected: codexActiveDetected
        )

        return QuotaRoutingSnapshot(
            schemaVersion: QuotaRoutingSnapshot.currentSchemaVersion,
            producer: QuotaRoutingSnapshot.defaultProducer,
            generatedAt: nowISO,
            staleAfterSeconds: QuotaRoutingSnapshot.defaultStaleAfterSeconds,
            sources: sources,
            pools: pools,
            routing: advice
        )
    }

    /// 从 UsageStore 的运行态构建 CodexAccountInput 列表（自动区分健康账号 vs .error / 鉴权过期 .stale）。
    static func extractCodexInputs(from states: [ServiceRuntime], now: Date) -> [CodexAccountInput] {
        var result: [CodexAccountInput] = []
        for (index, rt) in states.enumerated() {
            guard rt.config.fetcher == .codexWham, rt.id != "codex-unavailable" else { continue }
            let usage: Usage
            let syncedAt: Date?
            let isStale: Bool
            let isHealthy: Bool

            switch rt.status {
            case .ok(let u, let fetchedAt):
                usage = u
                syncedAt = u.observedAt ?? fetchedAt
                isStale = now.timeIntervalSince(syncedAt ?? fetchedAt) > staleHours * 3600.0
                isHealthy = true
            case .stale(let u, let cachedAt, let err):
                usage = u
                syncedAt = u.observedAt ?? cachedAt
                isStale = true
                let authBroken = isAuthErrorMessage(err)
                let ageH = syncedAt.map { now.timeIntervalSince($0) / 3600.0 } ?? 9999.0
                let hasFutureReset = u.windows.contains { ($0.resetAt ?? .distantPast) > now }
                isHealthy = !authBroken && (ageH <= codexDropStaleHours || hasFutureReset)
            case .loading, .error:
                continue
            }

            var rem5h: Double?
            var reset5hAt: Date?
            var remWk: Double?
            var resetWkAt: Date?
            for w in usage.windows {
                guard w.pct.isFinite else { continue }
                let rem = clamp(((100.0 - w.pct) * 10.0).rounded() / 10.0, lo: 0.0, hi: 100.0)
                switch w.kind {
                case .fiveHour:
                    rem5h = rem
                    reset5hAt = w.resetAt
                case .weekly:
                    remWk = rem
                    resetWkAt = w.resetAt
                }
            }
            guard rem5h != nil || remWk != nil else { continue }

            let rcApplicable = usage.resetCredits.map { rc in
                max(0, rc.applicableCount ?? rc.availableCount)
            } ?? 0
            let earliestExpiry = usage.resetCredits?.credits?
                .filter(\.applicable)
                .compactMap(\.expiresAt)
                .min()

            result.append(CodexAccountInput(
                serviceId: rt.id,
                orderIndex: index,
                plan: usage.plan,
                rem5h: rem5h,
                reset5hAt: reset5hAt,
                remWk: remWk,
                resetWkAt: resetWkAt,
                syncedAt: syncedAt,
                isStale: isStale,
                isHealthy: isHealthy,
                resetCreditsApplicable: rcApplicable,
                earliestCreditExpiresAt: earliestExpiry
            ))
        }
        return result
    }

    static func isAuthErrorMessage(_ message: String) -> Bool {
        let lower = message.lowercased()
        let cnTokens = ["过期", "重新登录", "凭证不完整", "未能读取登录凭证", "未找到 Codex 认证", "登录失败"]
        if cnTokens.contains(where: { message.contains($0) }) { return true }
        let enTokens = ["401", "expired", "unauthorized", "re-login", "invalid_token"]
        return enTokens.contains(where: { lower.contains($0) })
    }

    // MARK: - Pool Builders

    private static func buildAntigravityPoolStatus(
        pool: AntigravityPoolSnapshot?,
        observedAt: Date?,
        isStale: Bool,
        previous: PreviousPoolState?,
        now: Date,
        nowISO: String
    ) -> RoutingPoolStatus {
        guard let pool, !pool.isEmpty else {
            return .unavailable
        }
        return buildPoolStatus(
            rem5h: pool.fiveHour?.remainingPercent,
            reset5hAt: pool.fiveHour?.resetAt,
            remWk: pool.weekly?.remainingPercent,
            resetWkAt: pool.weekly?.resetAt,
            observedAt: observedAt,
            isStale: isStale,
            previous: previous,
            now: now,
            nowISO: nowISO
        )
    }

    private static func buildPoolStatus(
        rem5h: Double?,
        reset5hAt: Date?,
        remWk: Double?,
        resetWkAt: Date?,
        observedAt: Date?,
        isStale: Bool,
        previous: PreviousPoolState?,
        now: Date,
        nowISO: String
    ) -> RoutingPoolStatus {
        let raw5h = sanitizeOptional(rem5h).map { clamp(($0 * 10.0).rounded() / 10.0, lo: 0.0, hi: 100.0) }
        let rawWk = sanitizeOptional(remWk).map { clamp(($0 * 10.0).rounded() / 10.0, lo: 0.0, hi: 100.0) }
        guard raw5h != nil || rawWk != nil else {
            return .unavailable
        }

        let expired5h = isWindowExpired(resetAt: reset5hAt, observedAt: observedAt, now: now)
        let expiredWk = isWindowExpired(resetAt: resetWkAt, observedAt: observedAt, now: now)

        let effectiveRem5h = expired5h ? nil : raw5h
        let effectiveRemWk = expiredWk ? nil : rawWk
        let effectiveTLeftWkH: Double? = {
            guard !expiredWk, let resetWkAt else { return nil }
            return max(0.0, resetWkAt.timeIntervalSince(now) / 3600.0)
        }()

        let unstarted5h = reset5hAt == nil && raw5h != nil && raw5h! >= 99.5
        let (elapsedWkPct, paceRatio) = computeWeeklyPace(remWk: effectiveRemWk, tLeftWkH: effectiveTLeftWkH)

        let prevTierForHysteresis = (previous?.tier == .unknown) ? nil : previous?.tier
        let tier = classifyTier(
            rem5h: effectiveRem5h,
            remWk: effectiveRemWk,
            tLeftWkH: effectiveTLeftWkH,
            elapsedWkPct: elapsedWkPct,
            paceRatio: paceRatio,
            prevTier: prevTierForHysteresis
        )

        let prevTierOut = previous?.tier
        let tierChangedAt: String?
        if let prev = previous {
            tierChangedAt = (prev.tier != tier) ? nowISO : (prev.tierChangedAt ?? nowISO)
        } else {
            tierChangedAt = (tier == .unknown) ? nil : nowISO
        }

        return RoutingPoolStatus(
            available: true,
            stale: isStale,
            tier: tier,
            prevTier: prevTierOut,
            tierChangedAt: tierChangedAt,
            rem5h: raw5h,
            reset5hAt: formatISO(reset5hAt),
            unstarted5h: unstarted5h,
            remWk: rawWk,
            resetWkAt: formatISO(resetWkAt),
            elapsedWkPct: elapsedWkPct,
            paceRatio: paceRatio
        )
    }

    private static func buildCodexPoolStatus(
        accounts: [CodexAccountInput],
        currentAccountID: String?,
        previous: PreviousPoolState?,
        now: Date,
        nowISO: String
    ) -> (CodexRoutingPoolStatus, Date?, Bool) {
        let usable = accounts.filter(\.hasAnyQuota)
        guard !usable.isEmpty else {
            return (.unavailable, nil, false)
        }

        // 精确锁 currentAccountID；缺失或无数据时回退到消耗压力最高且卡片排前的健康账号。
        let primaryAccount: CodexAccountInput
        let isExactCurrent: Bool
        if let currentID = currentAccountID,
           let matched = usable.first(where: { $0.serviceId == currentID }) {
            primaryAccount = matched
            isExactCurrent = true
        } else {
            let candidates = usable.filter(\.isHealthy)
            let pool = candidates.isEmpty ? usable : candidates
            primaryAccount = pool.sorted { lhs, rhs in
                let lRem = lhs.remWk ?? 100.0
                let rRem = rhs.remWk ?? 100.0
                if lRem != rRem { return lRem < rRem }
                if lhs.orderIndex != rhs.orderIndex { return lhs.orderIndex < rhs.orderIndex }
                return lhs.serviceId < rhs.serviceId
            }[0]
            isExactCurrent = false
        }

        let base = buildPoolStatus(
            rem5h: primaryAccount.rem5h,
            reset5hAt: primaryAccount.reset5hAt,
            remWk: primaryAccount.remWk,
            resetWkAt: primaryAccount.resetWkAt,
            observedAt: primaryAccount.syncedAt,
            isStale: primaryAccount.isStale,
            previous: previous?.primaryServiceId == primaryAccount.serviceId ? previous : nil,
            now: now,
            nowISO: nowISO
        )

        let primaryInfo = CodexPrimaryPoolInfo(
            shortId: shortAccountID(from: primaryAccount.serviceId),
            serviceId: primaryAccount.serviceId,
            isExactCurrent: isExactCurrent,
            plan: primaryAccount.plan?.isEmpty == false ? primaryAccount.plan! : "Codex",
            resetCreditsApplicable: primaryAccount.resetCreditsApplicable,
            earliestCreditExpiresAt: formatISO(primaryAccount.earliestCreditExpiresAt)
        )

        // bestBackup：仅从健康账号筛选 remWk >= 50 && (rem5h == nil || rem5h >= 40)，按 remWk 降序取最优。
        let healthyAccounts = usable.filter(\.isHealthy)
        let backups = healthyAccounts.compactMap { acct -> (CodexAccountInput, Double)? in
            guard acct.serviceId != primaryAccount.serviceId else { return nil }
            let exp5 = isWindowExpired(resetAt: acct.reset5hAt, observedAt: acct.syncedAt, now: now)
            let expW = isWindowExpired(resetAt: acct.resetWkAt, observedAt: acct.syncedAt, now: now)
            guard !expW, let remWk = sanitizeOptional(acct.remWk), remWk >= 50.0 else { return nil }
            let eff5h = exp5 ? nil : sanitizeOptional(acct.rem5h)
            guard eff5h == nil || eff5h! >= 40.0 else { return nil }
            return (acct, clamp((remWk * 10.0).rounded() / 10.0, lo: 0.0, hi: 100.0))
        }.sorted { lhs, rhs in
            if lhs.1 != rhs.1 { return lhs.1 > rhs.1 }
            return lhs.0.serviceId < rhs.0.serviceId
        }

        let bestBackup = backups.first.map { acct, remWk in
            CodexBackupPoolInfo(
                shortId: shortAccountID(from: acct.serviceId),
                serviceId: acct.serviceId,
                remWk: remWk
            )
        }

        let status = CodexRoutingPoolStatus(
            base: base,
            primary: primaryInfo,
            bestBackup: bestBackup,
            healthyAccountCount: healthyAccounts.count
        )
        return (status, primaryAccount.syncedAt, isExactCurrent)
    }

    // MARK: - Advice, Actions & T1–T7 Generation

    private static func buildAdvice(pools: RoutingPools) -> RoutingAdvice {
        let g = pools.gemini
        let c = pools.claude
        let x = pools.codex

        let anyAvailable = g.available || c.available || x.available
        let headline = buildHeadline(g: g, c: c, x: x, anyAvailable: anyAvailable)
        let summary = buildSummary(g: g, c: c, x: x, anyAvailable: anyAvailable)
        let actions = buildActions(g: g, c: c, x: x)
        let tasks = buildTasks(g: g, c: c, x: x)

        return RoutingAdvice(headline: headline, summary: summary, actions: actions, tasks: tasks)
    }

    private static func buildHeadline(
        g: RoutingPoolStatus,
        c: RoutingPoolStatus,
        x: CodexRoutingPoolStatus,
        anyAvailable: Bool
    ) -> String {
        guard anyAvailable else { return "暂无可用配额数据" }
        let backup = x.bestBackup
        let rc = x.primary?.resetCreditsApplicable ?? 0

        if x.tier == .critical {
            if let b = backup { return "Codex 熔断：建议切至备用号 #\(b.shortId)" }
            if rc > 0 { return "Codex 熔断：建议启用重置券" }
            return "Codex 熔断：暂停派单并溢出"
        }
        if g.tier == .critical {
            return "Gemini 熔断：新任务溢出至 Claude / Codex"
        }
        if c.tier == .critical {
            return "Claude 熔断：架构与审查切回 Gemini / Codex"
        }
        if c.tier == .surplus && x.tier == .throttled {
            if let b = backup { return "Claude 过剩 · Codex 偏紧：建议分流或切 #\(b.shortId)" }
            return "Claude 过剩 · Codex 偏紧：建议降档并分流"
        }
        if c.tier == .surplus && g.tier == .throttled {
            return "Claude 过剩 · Gemini 偏紧：优先分流至 Claude"
        }
        if c.tier == .surplus {
            return c.unstarted5h
                ? "Claude 过剩：优先承接规划/架构/重构与交叉 Review（可预热 5h 窗）"
                : "Claude 过剩：优先承接规划/架构/重构与交叉 Review"
        }
        if g.tier == .surplus && x.tier == .throttled {
            if let b = backup { return "Gemini 过剩 · Codex 偏紧：建议分流或切 #\(b.shortId)" }
            return "Gemini 过剩 · Codex 偏紧：建议降档并分流"
        }
        if g.tier == .surplus {
            return "Gemini 过剩：优先承接视觉/大仓调研与常规任务"
        }
        if x.tier == .throttled {
            if let b = backup { return "Codex 偏紧：建议降档或切至备用号 #\(b.shortId)" }
            if rc > 0 { return "Codex 偏紧：建议降档或启用重置券" }
            return "Codex 偏紧：建议降档并分流非独占任务"
        }
        if g.tier == .throttled {
            return "Gemini 偏紧：建议降档并将复杂任务分流至 Claude"
        }
        if c.tier == .throttled {
            return "Claude 偏紧：建议降档，仅留高密度规划与审查"
        }
        if x.tier == .surplus {
            return "Codex 过剩：优先承接核心工程开发与跑测闭环"
        }
        return "三池健康：按默认分工执行"
    }

    private static func buildSummary(
        g: RoutingPoolStatus,
        c: RoutingPoolStatus,
        x: CodexRoutingPoolStatus,
        anyAvailable: Bool
    ) -> String {
        guard anyAvailable else {
            return "等待本地配额同步后自动生成分流建议。"
        }
        var tips: [String] = []

        if c.tier == .surplus {
            let prewarm = c.unstarted5h ? "（可先发 1 轮预热 5h 窗）" : ""
            tips.append("Claude 独立池过剩\(prewarm)，优先承接规划/架构/大仓重构与交叉 Review")
        }
        if g.tier == .surplus {
            tips.append("Gemini 池过剩，优先承接视觉 UI、大上下文调研与常规任务")
        }
        if x.tier == .surplus {
            tips.append("Codex 池过剩，优先承接核心工程开发与跑测闭环")
        }

        if x.tier == .throttled || x.tier == .critical {
            let rc = x.primary?.resetCreditsApplicable ?? 0
            let backupNote: String
            if let b = x.bestBackup {
                backupNote = "，或切至备用号 #\(b.shortId)"
            } else if rc > 0 {
                backupNote = "，或启用重置券"
            } else {
                backupNote = ""
            }
            if x.tier == .critical {
                tips.append("Codex 主号熔断，暂停派单并溢出至 Claude / Gemini\(backupNote)")
            } else {
                tips.append("Codex 主号偏紧，建议降一档 effort，非独占重活分流至 Claude / Gemini\(backupNote)")
            }
        }

        if g.tier == .critical {
            tips.append("Gemini 池熔断，停开新任务，前端与调研溢出至 Claude 或 Codex")
        } else if g.tier == .throttled {
            tips.append("Gemini 池偏紧，建议降档并将复杂组件/规划溢出至 Claude")
        }

        if c.tier == .critical {
            tips.append("Claude 池熔断，架构与审查切回 Gemini 或 Codex")
        } else if c.tier == .throttled {
            tips.append("Claude 池偏紧，建议降档，仅留高密度规划与审查")
        }

        if tips.isEmpty {
            tips.append("三池健康，按默认分工执行：核心开发走 Codex、规划与交叉审查走 Claude、UI 与大仓调研走 Gemini")
        }

        return tips.joined(separator: "；") + "。"
    }

    private static func buildActions(
        g: RoutingPoolStatus,
        c: RoutingPoolStatus,
        x: CodexRoutingPoolStatus
    ) -> [RoutingAction] {
        var actions: [RoutingAction] = []

        if x.tier == .critical || x.tier == .throttled {
            if let backup = x.bestBackup {
                actions.append(RoutingAction(
                    kind: "switch_codex_backup",
                    label: "切至备用号 #\(backup.shortId)",
                    targetShortId: backup.shortId,
                    targetServiceId: backup.serviceId
                ))
            } else if let rc = x.primary?.resetCreditsApplicable, rc > 0 {
                actions.append(RoutingAction(
                    kind: "use_reset_credit",
                    label: "主号可启用重置券"
                ))
            }
            if x.tier == .throttled {
                actions.append(RoutingAction(
                    kind: "reduce_codex_effort",
                    label: "Codex 建议降一档 effort（high → med）"
                ))
            }
        }

        if c.tier == .surplus && c.unstarted5h {
            actions.append(RoutingAction(
                kind: "prewarm_claude_5h",
                label: "Claude 5h 窗未启动，可先派 1 轮规划/审查预热"
            ))
        }

        if g.tier == .throttled {
            actions.append(RoutingAction(
                kind: "disable_carbon",
                label: "Gemini 偏紧，建议降档并控制重型推理"
            ))
        } else if g.tier == .critical {
            actions.append(RoutingAction(
                kind: "overflow_gemini",
                label: "Gemini 熔断，新任务溢出至 Claude / Codex"
            ))
        }

        if c.tier == .critical {
            actions.append(RoutingAction(
                kind: "overflow_claude",
                label: "Claude 熔断，架构与审查切回 Gemini / Codex"
            ))
        }

        return actions
    }

    private static func buildTasks(
        g: RoutingPoolStatus,
        c: RoutingPoolStatus,
        x: CodexRoutingPoolStatus
    ) -> [RoutingTask] {
        let backupText = x.bestBackup.map { "切 #\($0.shortId)" }

        func pickHealthyFallback(prefer: [String]) -> (pool: String, model: String, effort: String) {
            for candidate in prefer {
                switch candidate {
                case "claude" where c.tier != .critical:
                    return ("claude", "Opus 5.5", c.tier == .throttled ? "med" : "high")
                case "gemini" where g.tier != .critical:
                    return ("gemini", "Neon", g.tier == .throttled ? "med" : "high")
                case "codex" where x.tier != .critical:
                    return ("codex", "GPT-6.3 Astra", x.tier == .throttled ? "med" : "high")
                default:
                    continue
                }
            }
            return ("gemini", "Neon", "med")
        }

        // T1: 后端/核心工程开发
        let t1: RoutingTask = {
            let overflowBase = [backupText, "Opus 5.5"].compactMap { $0 }.joined(separator: " / ")
            switch x.tier {
            case .surplus:
                return RoutingTask(id: "T1", label: "核心工程开发", pool: "codex", model: "GPT-6.3 Astra",
                                   effort: "xhigh", overflow: "Opus 5.5", note: "Codex 充裕，拉满 xhigh")
            case .normal, .unknown:
                return RoutingTask(id: "T1", label: "核心工程开发", pool: "codex", model: "GPT-6.3 Astra",
                                   effort: "high", overflow: "Opus 5.5", note: "非 UI 核心基线主力")
            case .throttled:
                return RoutingTask(id: "T1", label: "核心工程开发", pool: "codex", model: "GPT-6.3 Astra",
                                   effort: "med", overflow: overflowBase, note: "主号偏紧降 med，非独占溢出")
            case .critical:
                let fb = pickHealthyFallback(prefer: ["claude", "gemini"])
                return RoutingTask(id: "T1", label: "核心工程开发", pool: fb.pool, model: fb.model,
                                   effort: fb.effort, overflow: backupText ?? "Gemini Neon", note: "Codex 熔断，切换顺位池")
            }
        }()

        // T2: 架构规划 / Spec / 大仓重构
        let t2: RoutingTask = {
            switch c.tier {
            case .surplus:
                return RoutingTask(id: "T2", label: "架构规划/Spec", pool: "claude", model: "Opus 5.5",
                                   effort: "high", overflow: "Gemini Neon",
                                   note: c.unstarted5h ? "独立池充裕，可顺手预热 5h 窗" : "独立池充裕，优先承接")
            case .normal, .unknown:
                return RoutingTask(id: "T2", label: "架构规划/Spec", pool: "claude", model: "Opus 5.5",
                                   effort: "high", overflow: "Gemini Neon", note: "复杂规划与契约基线主力")
            case .throttled:
                return RoutingTask(id: "T2", label: "架构规划/Spec", pool: "claude", model: "Opus 5.5",
                                   effort: "med", overflow: "Gemini Neon / Astra", note: "池偏紧降 med，仅留高密度规划")
            case .critical:
                let fb = pickHealthyFallback(prefer: ["gemini", "codex"])
                return RoutingTask(id: "T2", label: "架构规划/Spec", pool: fb.pool, model: fb.model,
                                   effort: fb.effort, overflow: "GPT-6.3 Astra", note: "Claude 熔断，切顺位池")
            }
        }()

        // T3: UI 视觉 / 浏览器联调
        let t3: RoutingTask = {
            switch g.tier {
            case .surplus:
                return RoutingTask(id: "T3", label: "UI 视觉/交互", pool: "gemini", model: "Neon",
                                   effort: "xhigh", overflow: "Opus 5.5", note: "Gemini 充裕，拉满 xhigh")
            case .normal, .unknown:
                return RoutingTask(id: "T3", label: "UI 视觉/交互", pool: "gemini", model: "Neon",
                                   effort: "high", overflow: "Opus 5.5", note: "浏览器视觉闭环首选")
            case .throttled:
                if c.tier == .surplus {
                    return RoutingTask(id: "T3", label: "UI 视觉/交互", pool: "claude", model: "Opus 5.5",
                                       effort: "high", overflow: "Neon (med)", note: "Gemini 偏紧，复杂组件溢出至充裕 Opus")
                }
                return RoutingTask(id: "T3", label: "UI 视觉/交互", pool: "gemini", model: "Neon",
                                   effort: "med", overflow: "Opus 5.5", note: "禁开 Carbon，Neon 降 med")
            case .critical:
                let fb = pickHealthyFallback(prefer: ["claude", "codex"])
                return RoutingTask(id: "T3", label: "UI 视觉/交互", pool: fb.pool, model: fb.model,
                                   effort: fb.effort, overflow: "GPT-6.3 Astra", note: "Gemini 熔断，切换顺位池")
            }
        }()

        // T4: 大仓只读调研（>200K 上下文）
        let t4: RoutingTask = {
            switch g.tier {
            case .surplus:
                return RoutingTask(id: "T4", label: "大仓只读调研", pool: "gemini", model: "Neon",
                                   effort: "xhigh", overflow: "Opus 5.5", note: "大上下文池充裕，放开深挖")
            case .normal, .unknown:
                return RoutingTask(id: "T4", label: "大仓只读调研", pool: "gemini", model: "Neon",
                                   effort: "high", overflow: "Opus 5.5", note: ">200K 上下文默认主力")
            case .throttled:
                return RoutingTask(id: "T4", label: "大仓只读调研", pool: "gemini", model: "Neon",
                                   effort: "med", overflow: "Opus 5.5", note: "禁开 Carbon，收敛并发与范围")
            case .critical:
                let fb = pickHealthyFallback(prefer: ["claude", "codex"])
                return RoutingTask(id: "T4", label: "大仓只读调研", pool: fb.pool, model: fb.model,
                                   effort: fb.effort, overflow: "GPT-6.3 Astra", note: "Gemini 熔断，分段调研")
            }
        }()

        // T5: 长程 Debug / 终端跑测闭环
        let t5: RoutingTask = {
            let overflowBase = [backupText, "Gemini Neon"].compactMap { $0 }.joined(separator: " / ")
            switch x.tier {
            case .surplus:
                return RoutingTask(id: "T5", label: "长程 Debug/跑测", pool: "codex", model: "GPT-6.3 Astra",
                                   effort: "xhigh", overflow: "Gemini Neon", note: "Codex 充裕，放开跑测闭环")
            case .normal, .unknown:
                return RoutingTask(id: "T5", label: "长程 Debug/跑测", pool: "codex", model: "GPT-6.3 Astra",
                                   effort: "high", overflow: "Gemini Neon", note: "终端跑测闭环首选")
            case .throttled:
                return RoutingTask(id: "T5", label: "长程 Debug/跑测", pool: "codex", model: "GPT-6.3 Astra",
                                   effort: "med", overflow: overflowBase, note: "主号偏紧降 med，控制并发")
            case .critical:
                let fb = pickHealthyFallback(prefer: ["gemini", "claude"])
                return RoutingTask(id: "T5", label: "长程 Debug/跑测", pool: fb.pool, model: fb.model,
                                   effort: fb.effort, overflow: backupText ?? "Opus 5.5", note: "Codex 熔断，避免 Opus 暴力试错")
            }
        }()

        // T6: 异构交叉 Code Review
        let t6: RoutingTask = {
            switch c.tier {
            case .surplus:
                return RoutingTask(id: "T6", label: "交叉 Code Review", pool: "claude", model: "Opus 5.5",
                                   effort: "high", overflow: "Neon / Astra", note: "Opus 充裕，优先承接异构深审")
            case .normal:
                return RoutingTask(id: "T6", label: "交叉 Code Review", pool: "claude", model: "Opus 5.5",
                                   effort: "med", overflow: "Neon / Astra", note: "异构审 Diff 防同模型盲区")
            case .throttled:
                if g.tier != .critical {
                    return RoutingTask(id: "T6", label: "交叉 Code Review", pool: "gemini", model: "Neon",
                                       effort: g.tier == .surplus ? "high" : "med", overflow: "GPT-6.3 Astra",
                                       note: "Claude 偏紧，常规快审改走 Neon")
                }
                return RoutingTask(id: "T6", label: "交叉 Code Review", pool: "claude", model: "Opus 5.5",
                                   effort: "med", overflow: "GPT-6.3 Astra", note: "降 med 仅审关键改动")
            case .critical:
                let fb = pickHealthyFallback(prefer: ["gemini", "codex"])
                return RoutingTask(id: "T6", label: "交叉 Code Review", pool: fb.pool, model: fb.model,
                                   effort: fb.effort, overflow: "GPT-6.3 Astra", note: "Claude 熔断，切异构审查")
            case .unknown:
                return RoutingTask(id: "T6", label: "交叉 Code Review", pool: "gemini", model: "Neon",
                                   effort: "med", overflow: "GPT-6.3 Astra", note: "Claude 未接入，走 Neon 快审")
            }
        }()

        // T7: 疑难破局 / 极限推理
        let t7: RoutingTask = {
            switch g.tier {
            case .surplus:
                return RoutingTask(id: "T7", label: "疑难破局/推理", pool: "gemini", model: "Carbon",
                                   effort: "high", overflow: "Opus 5.5", note: "Gemini 充裕，疑难按需开 Carbon")
            case .normal:
                return RoutingTask(id: "T7", label: "疑难破局/推理", pool: "gemini", model: "Neon",
                                   effort: "high", overflow: "Carbon / Opus 5.5", note: "默认 Neon，连卡 2 轮才升 Carbon")
            case .throttled, .critical:
                let fb = pickHealthyFallback(prefer: ["claude", "codex"])
                return RoutingTask(id: "T7", label: "疑难破局/推理", pool: fb.pool, model: fb.model,
                                   effort: fb.effort, overflow: "GPT-6.3 Astra", note: "Gemini 受限禁开 Carbon，转顺位池")
            case .unknown:
                let fb = pickHealthyFallback(prefer: ["claude", "codex"])
                return RoutingTask(id: "T7", label: "疑难破局/推理", pool: fb.pool, model: fb.model,
                                   effort: fb.effort, overflow: "GPT-6.3 Astra", note: "Gemini 未接入，转顺位池")
            }
        }()

        return [t1, t2, t3, t4, t5, t6, t7]
    }

    // MARK: - Atomic Persistence (tmp + 0o600 + rename)

    static func loadPersisted(from url: URL = defaultStatusURL) -> QuotaRoutingSnapshot? {
        guard let data = try? Data(contentsOf: url),
              let snapshot = try? JSONDecoder().decode(QuotaRoutingSnapshot.self, from: data),
              snapshot.schemaVersion == QuotaRoutingSnapshot.currentSchemaVersion else {
            return nil
        }
        return snapshot
    }

    static func encode(_ snapshot: QuotaRoutingSnapshot) throws -> Data {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try enc.encode(snapshot.sanitized())
    }

    static func persist(_ snapshot: QuotaRoutingSnapshot, to url: URL = defaultStatusURL) throws {
        let fm = FileManager.default
        let dir = url.deletingLastPathComponent()
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let data = try encode(snapshot)
        let tmp = dir.appendingPathComponent(".routing-status-\(UUID().uuidString).tmp")
        guard fm.createFile(atPath: tmp.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        if Darwin.rename(tmp.path, url.path) != 0 {
            let err = errno
            try? fm.removeItem(at: tmp)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(err))
        }
    }
}
