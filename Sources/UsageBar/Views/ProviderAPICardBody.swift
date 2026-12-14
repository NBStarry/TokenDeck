import SwiftUI

struct ProviderAPICardBody: View {
    let info: APIInfo
    let display: ServiceDisplayOptions
    let accent: Color
    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            if let quotas = info.quotas {
                ForEach(quotas) { quota in
                    VStack(alignment: .leading, spacing: 5) {
                        HStack(spacing: 6) {
                            Text(quota.id == "cloud_desktop" ? "每日 云" : quota.id == "non_cloud" ? "每日 本地" : quota.name)
                                .foregroundColor(.white).fixedSize().help(quota.name)
                                .accessibilityLabel(quota.name + "每日额度")
                            Text(display.balance ? "余\(quota.remaining.formatted()) / \(quota.total.formatted())" : "")
                                .font(.system(size: 10)).foregroundColor(Theme.subGray)
                                .lineLimit(1).truncationMode(.tail).frame(maxWidth: .infinity)
                                .help(display.balance ? "剩余 \(quota.remaining.formatted()) / 总额 \(quota.total.formatted())" : "")
                            if display.used {
                                Text(Self.usedPercent(for: quota).map { "已用 " + ServiceCardView.percentLabel($0) } ?? "比例不可用")
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundColor(Self.usedPercent(for: quota).map(Theme.barColor) ?? Theme.subGray)
                                    .fixedSize()
                            }
                        }
                        if display.used, let percent = Self.usedPercent(for: quota) {
                            ProgressBarView(pct: percent)
                                .accessibilityLabel("\(quota.name)已用额度")
                                .accessibilityValue(String(format: "%.1f%%", percent))
                        }
                        // 仅当两个池的重置时刻是同一解析瞬间时才移到池外共用一行。
                        if display.resetCountdown, sharedReset == nil {
                            Text(Self.resetLabel(quota.resetsAt)).font(.system(size: 10)).foregroundColor(Theme.subGray)
                        }
                    }
                }
                if let sharedReset {
                    Text(sharedReset).font(.system(size: 10)).foregroundColor(Theme.subGray)
                }
            }
            if let router = info.openRouter {
                Text(router.scope == .account ? "账户额度 · USD" : "当前 Key · USD")
                    .foregroundColor(Theme.labelGray)
                if display.balance {
                    if let remaining = router.remaining {
                        Text(String(format: "%@ $%.2f", router.scope == .account ? "账户余额" : "Key 剩余额度", remaining))
                            .font(.system(size: 18, weight: .semibold)).foregroundColor(accent)
                    } else {
                        Text(router.limit == nil ? "Key 未设限额" : "Key 剩余额度未知")
                            .foregroundColor(Theme.subGray)
                    }
                    if let limit = router.limit { Text(String(format: "Key 限额 $%.2f", limit)).foregroundColor(Theme.subGray) }
                }
                if display.used {
                    Text(String(format: "%@ $%.2f", router.scope == .account ? "账户累计消耗" : "Key 累计消耗", router.used))
                        .foregroundColor(Theme.subGray)
                }
                if router.scope == .key {
                    if let reset = router.reset {
                        Text("Key 限额重置周期：" + (["daily": "每日", "weekly": "每周", "monthly": "每月"][reset] ?? reset))
                            .foregroundColor(Theme.subGray)
                    }
                    Text("账户总余额需使用管理 Key 查询").foregroundColor(Theme.subGray)
                }
            }
            if let balances = info.balances {
                if display.balance {
                    ForEach(Array(balances.enumerated()), id: \.offset) { _, balance in
                        VStack(alignment: .leading, spacing: 5) {
                            Text("总余额 · \(balance.currency)").foregroundColor(Theme.labelGray)
                            Text(String(format: "%.2f", balance.total))
                                .font(.system(size: 22, weight: .semibold)).foregroundColor(accent)
                            Text(String(format: "充值余额 %.2f · 赠金余额 %.2f", balance.toppedUp, balance.granted))
                                .foregroundColor(Theme.subGray)
                        }
                    }
                }
                if info.isAvailable == false {
                    Text("余额不足，当前不可调用").foregroundColor(Theme.amber)
                } else if !display.balance {
                    Text("余额展示已关闭").foregroundColor(Theme.subGray)
                }
            }
            if let models = info.models {
                Text("密钥查询正常").foregroundColor(accent)
                Text("暂不提供额度查询").foregroundColor(Theme.subGray)
                if display.models {
                    if models.isEmpty {
                        Text("暂无授权模型").foregroundColor(Theme.subGray)
                    } else {
                        Button {
                            withAnimation { expanded.toggle() }
                        } label: {
                            HStack {
                                Text("授权模型 · \(models.count)")
                                Spacer()
                                Image(systemName: expanded ? "chevron.up" : "chevron.down")
                            }.contentShape(Rectangle())
                        }.buttonStyle(.plain).foregroundColor(Theme.labelGray)
                        if expanded {
                            let clampedHeight = min(260, max(24, CGFloat(models.count) * 19 + 4))
                            ScrollView {
                                VStack(alignment: .leading, spacing: 5) {
                                    ForEach(models, id: \.self) { Text($0).textSelection(.enabled) }
                                }.frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .frame(minHeight: clampedHeight, idealHeight: clampedHeight, maxHeight: 260)
                            .foregroundColor(Theme.subGray)
                        }
                    }
                }
            }
        }
        .font(.system(size: 11))
        .fixedSize(horizontal: false, vertical: true)
    }

    private var sharedReset: String? {
        Self.sharedResetLabel(for: info.quotas ?? [], enabled: display.resetCountdown)
    }

    /// 已用比例需要已用量、总量和原始比值都有限且总量为正；
    /// 否则 NaN、无穷或溢出会被钳成 0%／100% 的假进度。
    static func usedPercent(for quota: EnvironmentQuota) -> Double? {
        guard quota.used.isFinite, quota.total.isFinite, quota.total > 0 else { return nil }
        let raw = quota.used / quota.total * 100
        guard raw.isFinite else { return nil }
        return quota.percent
    }

    private static func parseReset(_ raw: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: raw) { return date }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: raw)
    }

    static func resetLabel(_ raw: String) -> String {
        parseReset(raw).map { TimeFmt.resetLabel($0) } ?? raw
    }

    /// 只有恰好两个池、且解析后的重置时刻相等时才共用一行；其余情况各池保留自己的行。
    static func sharedResetLabel(for quotas: [EnvironmentQuota], enabled: Bool) -> String? {
        guard enabled, quotas.count == 2,
              let first = parseReset(quotas[0].resetsAt),
              let second = parseReset(quotas[1].resetsAt),
              first == second else { return nil }
        return resetLabel(quotas[0].resetsAt)
    }
}
