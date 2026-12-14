import Foundation

/// 单个 Antigravity 额度窗口（入口已剥离所有账号/邮箱字段）。
struct AntigravityPoolBucket: Sendable, Equatable {
    let remainingPercent: Double   // 剩余百分比 0...100（已清洗非有限值）
    let resetAt: Date?
}

/// 单个 Antigravity 池（gemini 或 claude）的本地快照数据。
struct AntigravityPoolSnapshot: Sendable, Equatable {
    let groupKey: String           // "gemini" | "claude"
    let fiveHour: AntigravityPoolBucket?
    let weekly: AntigravityPoolBucket?

    var isEmpty: Bool { fiveHour == nil && weekly == nil }
}

/// 从 agy-powertools 本地 quota-snapshots.json 解析出的零 PII 快照。
struct AntigravityLocalSnapshot: Sendable, Equatable {
    let observedAt: Date?
    let isStale: Bool
    let gemini: AntigravityPoolSnapshot?
    let claude: AntigravityPoolSnapshot?
}

enum AntigravityLoadResult: Sendable, Equatable {
    case missingFile
    case invalidData(String)
    case loaded(AntigravityLocalSnapshot)
}

/// 只读解析 ~/.gemini/antigravity/plugin_data/agy-powertools/quota-snapshots.json。
/// 入口即丢弃顶层账号 key 与 email 字段；age > 2h 标记 stale；文件缺失时返回中性提示。
struct AntigravityQuotaFetcher: UsageFetcher, Sendable {
    static let geminiServiceID = "antigravity-gemini"
    static let claudeServiceID = "antigravity-claude"
    static let staleThresholdSeconds: TimeInterval = 2 * 60 * 60

    static var defaultSnapshotURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".gemini/antigravity/plugin_data/agy-powertools/quota-snapshots.json")
    }

    let serviceID: String
    let snapshotURL: URL
    let now: @Sendable () -> Date

    init(
        serviceID: String,
        snapshotURL: URL = AntigravityQuotaFetcher.defaultSnapshotURL,
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        self.serviceID = serviceID
        self.snapshotURL = snapshotURL
        self.now = now
    }

    static func groupKey(for serviceID: String) -> String? {
        switch serviceID {
        case geminiServiceID: return "gemini"
        case claudeServiceID: return "claude"
        default: return nil
        }
    }

    static func planTitle(for serviceID: String) -> String {
        switch serviceID {
        case geminiServiceID: return "AGY · Neon/Carbon"
        case claudeServiceID: return "Opus 5.5 独立池"
        default: return "Antigravity"
        }
    }

    static func displayTitle(for serviceID: String) -> String {
        switch serviceID {
        case geminiServiceID: return "Gemini"
        case claudeServiceID: return "AGY Claude"
        default: return serviceID
        }
    }

    func fetch() async -> FetchOutcome {
        fetchSync()
    }

    func fetchSync() -> FetchOutcome {
        guard let targetGroup = Self.groupKey(for: serviceID) else {
            return .failure("未知 Antigravity 服务标识")
        }
        let plan = Self.planTitle(for: serviceID)
        switch Self.loadSnapshot(from: snapshotURL, now: now()) {
        case .missingFile:
            return .success(Usage(
                plan: plan,
                windows: [],
                neutralNotice: "未检测到 Antigravity 本地快照（安装 agy-powertools 插件后自动同步）"
            ))
        case .invalidData(let reason):
            return .failure(reason)
        case .loaded(let snapshot):
            let pool = targetGroup == "gemini" ? snapshot.gemini : snapshot.claude
            guard let pool, !pool.isEmpty else {
                return .success(Usage(
                    plan: plan,
                    windows: [],
                    observedAt: snapshot.observedAt,
                    neutralNotice: "本地快照暂未包含 \(Self.displayTitle(for: serviceID)) 额度数据"
                ))
            }
            return .success(Self.makeUsage(serviceID: serviceID, pool: pool, snapshot: snapshot))
        }
    }

    static func loadSnapshot(
        from url: URL = defaultSnapshotURL,
        now: Date = Date()
    ) -> AntigravityLoadResult {
        guard FileManager.default.fileExists(atPath: url.path) else {
            return .missingFile
        }
        guard let data = try? Data(contentsOf: url) else {
            return .invalidData("无法读取 Antigravity 本地快照")
        }
        return parseSnapshot(data: data, now: now)
    }

    static func parseSnapshot(data: Data, now: Date = Date()) -> AntigravityLoadResult {
        guard let raw = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              !raw.isEmpty else {
            return .invalidData("Antigravity 本地快照格式异常")
        }

        // 入口即丢弃顶层账号 key 与 email，仅遍历记录值按 observedAt 选最新一条。
        var bestRecord: [String: Any]?
        var bestObservedAt: Date?
        var bestHasBuckets = false

        for value in raw.values {
            guard let record = value as? [String: Any] else { continue }
            let observed = parseDate(record["observedAt"])
            let hasBuckets = (record["buckets"] as? [[String: Any]])?.isEmpty == false

            if bestRecord == nil {
                bestRecord = record
                bestObservedAt = observed
                bestHasBuckets = hasBuckets
                continue
            }

            let obsTime = observed?.timeIntervalSince1970 ?? -Double.greatestFiniteMagnitude
            let bestTime = bestObservedAt?.timeIntervalSince1970 ?? -Double.greatestFiniteMagnitude
            if obsTime > bestTime || (obsTime == bestTime && hasBuckets && !bestHasBuckets) {
                bestRecord = record
                bestObservedAt = observed
                bestHasBuckets = hasBuckets
            }
        }

        guard let record = bestRecord,
              let buckets = record["buckets"] as? [[String: Any]] else {
            return .invalidData("Antigravity 快照缺少额度分组")
        }

        var fiveHourByGroup: [String: AntigravityPoolBucket] = [:]
        var weeklyByGroup: [String: AntigravityPoolBucket] = [:]

        for bucket in buckets {
            guard let rawGroup = bucket["groupKey"] as? String else { continue }
            let groupKey = rawGroup.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard groupKey == "gemini" || groupKey == "claude" else { continue }

            guard let rawWindow = bucket["window"] as? String else { continue }
            let windowKey = rawWindow.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

            let remaining: Double?
            if let pct = finiteNumber(bucket["remainingPercent"]) {
                remaining = clampPercent(pct)
            } else if let frac = finiteNumber(bucket["remainingFraction"]) {
                remaining = clampPercent((frac * 100.0 * 10.0).rounded() / 10.0)
            } else {
                remaining = nil
            }
            guard let remaining else { continue }

            let resetAt = parseDate(bucket["resetTimeMs"]) ?? parseDate(bucket["resetAt"])
            let parsed = AntigravityPoolBucket(remainingPercent: remaining, resetAt: resetAt)

            if windowKey == "5h" {
                fiveHourByGroup[groupKey] = parsed
            } else if windowKey == "weekly" {
                weeklyByGroup[groupKey] = parsed
            }
        }

        let isStale: Bool
        if let bestObservedAt {
            isStale = now.timeIntervalSince(bestObservedAt) > staleThresholdSeconds
        } else {
            isStale = true
        }

        let geminiPool = buildPool(groupKey: "gemini", fiveHour: fiveHourByGroup["gemini"], weekly: weeklyByGroup["gemini"])
        let claudePool = buildPool(groupKey: "claude", fiveHour: fiveHourByGroup["claude"], weekly: weeklyByGroup["claude"])

        return .loaded(AntigravityLocalSnapshot(
            observedAt: bestObservedAt,
            isStale: isStale,
            gemini: geminiPool,
            claude: claudePool
        ))
    }

    static func makeUsage(
        serviceID: String,
        pool: AntigravityPoolSnapshot,
        snapshot: AntigravityLocalSnapshot
    ) -> Usage {
        var windows: [UsageWindow] = []
        if let fh = pool.fiveHour {
            let usedPct: Double
            if fh.resetAt == nil && fh.remainingPercent >= 99.5 {
                // 5h 未启动态：契约要求 pct == 0 && resetAt == nil
                usedPct = 0
            } else {
                usedPct = clampPercent(((100.0 - fh.remainingPercent) * 10.0).rounded() / 10.0)
            }
            windows.append(UsageWindow(
                label: WindowKind.fiveHour.displayLabel,
                pct: usedPct,
                resetAt: fh.resetAt,
                kind: .fiveHour
            ))
        }
        if let wk = pool.weekly {
            let usedPct = clampPercent(((100.0 - wk.remainingPercent) * 10.0).rounded() / 10.0)
            windows.append(UsageWindow(
                label: WindowKind.weekly.displayLabel,
                pct: usedPct,
                resetAt: wk.resetAt,
                kind: .weekly
            ))
        }
        let staleMessage = snapshot.isStale ? "本地快照已超过 2 小时未更新" : nil
        return Usage(
            plan: planTitle(for: serviceID),
            windows: windows,
            observedAt: snapshot.observedAt,
            staleMessage: staleMessage
        )
    }

    private static func buildPool(
        groupKey: String,
        fiveHour: AntigravityPoolBucket?,
        weekly: AntigravityPoolBucket?
    ) -> AntigravityPoolSnapshot? {
        guard fiveHour != nil || weekly != nil else { return nil }
        return AntigravityPoolSnapshot(groupKey: groupKey, fiveHour: fiveHour, weekly: weekly)
    }

    private static func clampPercent(_ value: Double) -> Double {
        guard value.isFinite else { return 0 }
        return min(100.0, max(0.0, value))
    }

    private static func finiteNumber(_ value: Any?) -> Double? {
        guard let value, !(value is NSNull) else { return nil }
        if let n = value as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() {
            return nil
        }
        let num: Double?
        switch value {
        case let d as Double: num = d
        case let i as Int: num = Double(i)
        case let n as NSNumber: num = n.doubleValue
        case let s as String: num = Double(s.trimmingCharacters(in: .whitespacesAndNewlines))
        default: num = nil
        }
        guard let num, num.isFinite else { return nil }
        return num
    }

    private static func parseDate(_ value: Any?) -> Date? {
        guard let value, !(value is NSNull) else { return nil }
        if let num = finiteNumber(value) {
            guard num > 0 else { return nil }
            let secs = num > 1e11 ? num / 1000.0 : num
            return Date(timeIntervalSince1970: secs)
        }
        if let str = value as? String {
            let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            if let date = try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(trimmed) {
                return date
            }
            if let date = try? Date.ISO8601FormatStyle().parse(trimmed) {
                return date
            }
        }
        return nil
    }
}
