import Foundation

// 缓存到 ~/.cache/usage-dashboard/<service>.json（支持测试目录隔离与原子写）。
// 用量窗口型:{"ts","plan","windows":[{"label","pct","resetAt"}]}(与旧 Python 版兼容)
// 余额型:    {"ts","balance":{"balance","used","currency","requestCount","models":[{"name","vendor"}]}}
enum UsageCache {
    struct Cached { let usage: Usage; let ts: Date? }

    static var defaultDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".cache/usage-dashboard", isDirectory: true)
    }

    private static func path(_ service: String, directory: URL) -> URL? {
        let clean = service.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, !clean.contains("/"), !clean.contains("\\"), !clean.contains("..") else {
            return nil
        }
        return directory.appendingPathComponent("\(clean).json")
    }

    private static func formatISO(_ date: Date) -> String {
        date.formatted(Date.ISO8601FormatStyle(timeZone: TimeZone(secondsFromGMT: 0)!))
    }

    private static func parseISO(_ value: String) -> Date? {
        if let d = try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(value) {
            return d
        }
        return try? Date.ISO8601FormatStyle().parse(value)
    }

    private static func finite(_ value: Double, fallback: Double = 0) -> Double {
        value.isFinite ? value : fallback
    }

    static func write(_ usage: Usage, service: String) {
        write(usage, service: service, directory: defaultDirectory)
    }

    static func write(_ usage: Usage, service: String, directory: URL) {
        // 中性缺省提示（无真实配额）不覆盖已有缓存。
        if usage.neutralNotice != nil && usage.windows.isEmpty && usage.balance == nil && usage.apiInfo == nil && usage.codexCredits == nil {
            return
        }
        guard let target = path(service, directory: directory) else { return }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var obj: [String: Any] = ["ts": formatISO(usage.observedAt ?? Date()), "windowSchema": 1]
        obj["plan"] = usage.plan ?? NSNull()
        obj["windows"] = usage.windows.map { w -> [String: Any] in
            ["label": w.label,
             "pct": min(100, max(0, finite(w.pct))),
             "resetAt": w.resetAt.map { formatISO($0) } ?? NSNull()]
        }
        if let credits = usage.codexCredits {
            let safeCredits = CodexCredits(
                balance: credits.balance.flatMap { $0.isFinite ? $0 : nil },
                unlimited: credits.unlimited
            )
            if let encoded = try? JSONEncoder().encode(safeCredits),
               let value = try? JSONSerialization.jsonObject(with: encoded) {
                obj["codexCredits"] = value
            }
        }
        if let credits = usage.resetCredits, let encoded = try? JSONEncoder().encode(credits),
           let value = try? JSONSerialization.jsonObject(with: encoded) {
            obj["resetCredits"] = value
        }
        if let info = usage.apiInfo, let encoded = try? JSONEncoder().encode(info),
           let value = try? JSONSerialization.jsonObject(with: encoded) {
            obj["apiInfo"] = value
        }
        if let b = usage.balance {
            obj["balance"] = [
                "balance": finite(b.balance),
                "used": finite(b.used),
                "currency": b.currency,
                "requestCount": b.requestCount ?? NSNull(),
                "models": b.models.map { ["name": $0.name, "vendor": $0.vendor] },
            ]
        }
        if let data = try? JSONSerialization.data(withJSONObject: obj, options: [.withoutEscapingSlashes]) {
            try? data.write(to: target, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: target.path)
        }
    }

    static func read(_ service: String) -> Cached? {
        read(service, directory: defaultDirectory)
    }

    static func read(_ service: String, directory: URL) -> Cached? {
        guard let target = path(service, directory: directory),
              let data = try? Data(contentsOf: target),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        // 旧 Codex 缓存曾把周 primary 标为 5 小时，不能用于显示或告警。
        if (service == "codex" || service.hasPrefix("codex-")), obj["windowSchema"] as? Int != 1 {
            return nil
        }
        let ts = (obj["ts"] as? String).flatMap { parseISO($0) }
        let plan = obj["plan"] as? String

        if let value = obj["apiInfo"],
           let encoded = try? JSONSerialization.data(withJSONObject: value),
           let info = try? JSONDecoder().decode(APIInfo.self, from: encoded) {
            return Cached(usage: Usage(apiInfo: info), ts: ts)
        }
        // 余额型
        if let b = obj["balance"] as? [String: Any], let bal = num(b["balance"]) {
            let models = (b["models"] as? [[String: Any]] ?? []).compactMap { m -> ModelEntry? in
                guard let name = m["name"] as? String else { return nil }
                return ModelEntry(name: name, vendor: (m["vendor"] as? String) ?? "其他")
            }
            let info = BalanceInfo(balance: bal, used: num(b["used"]) ?? 0,
                                   currency: (b["currency"] as? String) ?? "$",
                                   requestCount: b["requestCount"] as? Int, models: models)
            return Cached(usage: Usage(balance: info), ts: ts)
        }

        // 用量窗口型
        let rawWindows = obj["windows"] as? [[String: Any]] ?? []
        let windows = rawWindows.compactMap { w -> UsageWindow? in
            guard let label = w["label"] as? String, let pct = num(w["pct"]) else { return nil }
            let resetAt = (w["resetAt"] as? String).flatMap { parseISO($0) }
            return UsageWindow(label: label, pct: pct, resetAt: resetAt)
        }
        guard !windows.isEmpty else { return nil }
        let credits = obj["resetCredits"].flatMap { try? JSONSerialization.data(withJSONObject: $0) }
            .flatMap { try? JSONDecoder().decode(ResetCredits.self, from: $0) }
        return Cached(usage: Usage(plan: plan, windows: windows, resetCredits: credits,
                                   codexCredits: CodexCredits.parse(obj["codexCredits"]),
                                   observedAt: ts), ts: ts)
    }

    private static func num(_ value: Any?) -> Double? {
        switch value {
        case let d as Double: return d.isFinite ? d : nil
        case let i as Int: return Double(i)
        case let s as String: return Double(s).flatMap { $0.isFinite ? $0 : nil }
        default: return nil
        }
    }
}
