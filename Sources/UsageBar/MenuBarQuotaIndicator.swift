import Foundation

// 菜单栏首卡表针的纯数据投影：只读 states.first 的可见数据，不回退到后续卡片。
enum MenuBarQuotaIndicator {
    enum Kind: Equatable {
        case none
        case dash(String)
        case needle(fraction: Double, rawPercent: Double)
    }

    enum Freshness: Equatable {
        case live(Date)
        case cached(Date?)
    }

    struct Alert: Equatable {
        var cardID: String?
        var count: Int
        var severity: AlertSeverity?
    }

    struct Indicator: Equatable {
        var cardID: String?
        var metricKey: String?
        var kind: Kind
        var freshness: Freshness?
        var isRefreshing: Bool
        var alertCount: Int
        var severity: AlertSeverity?
        var tooltip: String
        var accessibilityText: String
    }

    private enum Candidate {
        case percent(key: String, name: String, value: Double)
        case value(String)
        case invalid
    }

    static func project(first runtime: ServiceRuntime?, refreshingServiceIDs: Set<String>, alert: Alert) -> Indicator {
        // 告警计数可能来自 willSet 期间的另一张首卡，错配时按 0 处理，等待随后的重算。
        let matched = runtime != nil && alert.cardID == runtime?.id && alert.count > 0
        let count = matched ? alert.count : 0
        let severity = matched ? alert.severity : nil
        let alertLine = "首卡告警：" + (count > 0
            ? "\(count) · " + (severity == .warning ? "橙 · 仅周额度" : "红 · 含 5 小时") : "无")
        guard let runtime else {
            return finish(Indicator(cardID: nil, metricKey: nil, kind: .none, freshness: nil, isRefreshing: false,
                                    alertCount: count, severity: severity, tooltip: "", accessibilityText: ""),
                          lines: ["首卡：无（未启用任何渠道）", "指标：暂无"], alertLine: alertLine)
        }
        let refreshing = refreshingServiceIDs.contains(runtime.id)
        var result = Indicator(cardID: runtime.id, metricKey: nil, kind: .none, freshness: nil, isRefreshing: refreshing,
                               alertCount: count, severity: severity, tooltip: "", accessibilityText: "")
        var lines = ["首卡：" + runtime.config.title]
        let usage: Usage
        let state: String
        switch runtime.status {
        case .loading:
            lines += ["指标：暂无数据", "状态：加载中，暂无缓存"]
            return finish(result, lines: lines, alertLine: alertLine)
        case .error:
            lines += ["指标：暂无数据", "状态：加载失败，暂无缓存" + (refreshing ? " · 刷新中" : "")]
            return finish(result, lines: lines, alertLine: alertLine)
        case .ok(let value, let fetchedAt):
            usage = value
            result.freshness = .live(fetchedAt)
            let time = runtime.config.display.updatedAt ? TimeFmt.hm(fetchedAt).map { " · 更新于 " + $0 } ?? "" : ""
            state = (refreshing ? "刷新中（保留上次结果）" : "最新") + time
        case .stale(let value, let cachedAt, _):
            usage = value
            result.freshness = .cached(cachedAt)
            state = "缓存 · " + (TimeFmt.hm(cachedAt).map { "缓存于 " + $0 } ?? "缓存时间未知")
                + " · 刷新失败" + (refreshing ? " · 刷新中" : "")
        }

        let candidates = candidates(usage, config: runtime.config)
        var best: (key: String, name: String, value: Double)?
        var percentCount = 0
        for case .percent(let key, let name, let value) in candidates {
            percentCount += 1
            // 严格大于：并列时保留显示顺序靠前的一项。
            if best == nil || value > best!.value { best = (key, name, value) }
        }
        if let best {
            result.metricKey = best.key
            result.kind = .needle(fraction: min(1, max(0, best.value / 100)), rawPercent: best.value)
            let range = best.value > 100 ? "（已超出额度，表针停在右端）" : best.value < 0 ? "（低于 0%，表针停在左端）" : ""
            lines.append("指标：\(best.name) 已用 \(percent(best.value))" + range
                         + (percentCount > 1 ? "，为 \(percentCount) 项中已用比例最高" : ""))
        } else {
            let values = candidates.compactMap { if case .value(let text) = $0 { return text } else { return nil } }
            if !values.isEmpty {
                let text = values.joined(separator: "；")
                result.metricKey = "dash"
                result.kind = .dash(text)
                lines.append("指标：" + text + "（无可靠总额，不显示已用比例）")
            } else if candidates.contains(where: { if case .invalid = $0 { return true } else { return false } }) {
                lines.append("指标：数据异常，无法计算已用比例")
            } else {
                lines.append("指标：首卡额度已隐藏或暂无额度查询")
            }
        }
        lines.append("状态：" + state)
        return finish(result, lines: lines, alertLine: alertLine)
    }

    // 只有同一首卡收到新的实时数据、前后都是有效表针时才转动；其他变化立即更新。
    static func shouldAnimate(prev: Indicator?, next: Indicator, reduceMotion: Bool) -> Bool {
        guard !reduceMotion, let prev, prev.cardID != nil, prev.cardID == next.cardID,
              case .needle(let from, _) = prev.kind, case .needle(let to, _) = next.kind,
              case .live(let fetchedAt) = next.freshness, from != to else { return false }
        if case .live(let previous) = prev.freshness { return fetchedAt > previous }
        return true
    }

    enum Transition: Equatable { case keep, animate, jump }

    // 动画进行中若表针目标与数据均不变（只有提示、角标或刷新标记变化），保留当前动画；其余按 shouldAnimate 转或跳。
    // 完整比较 kind（含 rawPercent）、指标与新鲜度：同一端点或同一角度下的缓存切换、指标改变都必须立即更新。
    static func transition(prev: Indicator?, next: Indicator, animating: Bool, reduceMotion: Bool) -> Transition {
        if animating, !reduceMotion, let prev, prev.cardID == next.cardID, case .needle = next.kind,
           prev.kind == next.kind, prev.metricKey == next.metricKey, prev.freshness == next.freshness {
            return .keep
        }
        return shouldAnimate(prev: prev, next: next, reduceMotion: reduceMotion) ? .animate : .jump
    }

    // 顺序与 ServiceCardView 一致：apiInfo（池 → OpenRouter → 余额）、余额型、订阅窗口 + credits。
    private static func candidates(_ usage: Usage, config: ServiceConfig) -> [Candidate] {
        let display = config.display
        var result: [Candidate] = []
        if let info = usage.apiInfo {
            for quota in info.quotas ?? [] {
                if display.balance && display.used {
                    // 用原始 used/total，不用会截断到 0–100 的 EnvironmentQuota.percent。
                    let ratio = quota.used / quota.total * 100
                    result.append(quota.total.isFinite && quota.total > 0 && quota.used.isFinite && ratio.isFinite
                                  ? .percent(key: "pool:" + quota.id, name: quota.name, value: ratio) : .invalid)
                } else if display.balance {
                    result.append(quota.remaining.isFinite ? .value(quota.name + " 余 " + number(quota.remaining)) : .invalid)
                } else if display.used {
                    result.append(quota.used.isFinite ? .value(quota.name + " 已用 " + number(quota.used)) : .invalid)
                }
            }
            if let router = info.openRouter, display.balance {
                if router.scope == .key, let limit = router.limit {
                    // limit 与 remaining 同属当前 Key 周期；累计 used 口径不同，不作分子。
                    if let remaining = router.remaining, limit.isFinite, limit > 0, remaining.isFinite,
                       case let ratio = (limit - remaining) / limit * 100, ratio.isFinite {
                        result.append(.percent(key: "openrouter:key", name: "Key 限额", value: ratio))
                    } else { result.append(.invalid) }
                } else {
                    let scope = router.scope == .account ? "账户" : "Key"
                    if let remaining = router.remaining {
                        result.append(remaining.isFinite ? .value(scope + "余 $" + money(remaining)) : .invalid)
                    } else { result.append(.value(scope + (router.limit == nil ? "未设限额" : "额度未知"))) }
                }
            } else if let router = info.openRouter, display.used {
                let scope = router.scope == .account ? "账户" : "Key"
                result.append(router.used.isFinite ? .value(scope + "已用 $" + money(router.used)) : .invalid)
            }
            if let balances = info.balances, display.balance {
                for balance in balances {
                    result.append(balance.total.isFinite ? .value(balance.currency + " " + money(balance.total)) : .invalid)
                }
            }
            return result
        }
        if let balance = usage.balance {
            if display.balance {
                result.append(balance.balance.isFinite ? .value("余 " + balance.currency + money(balance.balance)) : .invalid)
            } else if display.used {
                result.append(balance.used.isFinite ? .value("历史消耗 " + balance.currency + money(balance.used)) : .invalid)
            }
            return result
        }
        for window in usage.windows where window.kind == .fiveHour ? display.fiveHour : display.weekly {
            result.append(window.pct.isFinite
                          ? .percent(key: "window:\(window.kind.rawValue):\(window.label)", name: window.label, value: window.pct)
                          : .invalid)
        }
        if config.fetcher == .codexWham && display.balance {
            result.append(.value((usage.codexCredits ?? CodexCredits(balance: nil, unlimited: false)).summaryText))
        }
        return result
    }

    private static func finish(_ indicator: Indicator, lines: [String], alertLine: String) -> Indicator {
        var result = indicator
        let all = ["订阅用量"] + lines + [alertLine]
        result.tooltip = all.joined(separator: "\n")
        result.accessibilityText = all.joined(separator: "，")
        return result
    }

    private static func percent(_ value: Double) -> String {
        value.formatted(.number.grouping(.never).precision(.fractionLength(0...1))) + "%"
    }

    private static func number(_ value: Double) -> String {
        value.formatted(.number.grouping(.never).precision(.fractionLength(0...2)))
    }

    private static func money(_ value: Double) -> String { String(format: "%.2f", value) }
}
