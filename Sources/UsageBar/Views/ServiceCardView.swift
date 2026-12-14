import SwiftUI

struct ServiceCardView: View {
    let runtime: ServiceRuntime
    var refreshing = false
    var refreshEnabled = true
    var onRefresh: (() -> Void)? = nil

    var dragProvider: (() -> NSItemProvider)?

    @AppStorage private var collapsed: Bool

    init(runtime: ServiceRuntime, refreshing: Bool = false, refreshEnabled: Bool = true, onRefresh: (() -> Void)? = nil, dragProvider: (() -> NSItemProvider)? = nil) {
        self.dragProvider = dragProvider
        self.runtime = runtime
        self.refreshing = refreshing
        self.refreshEnabled = refreshEnabled
        self.onRefresh = onRefresh
        _collapsed = AppStorage(wrappedValue: false, "cardCollapsed." + runtime.config.id)
    }

    private var accent: Color { Theme.accessibleAccent(for: runtime.config) }
    private var display: ServiceDisplayOptions { runtime.config.display }
    private var isErrorStatus: Bool {
        if case .error = runtime.status { return true }
        return false
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            if !collapsed {
                content
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .background(
            RoundedRectangle(cornerRadius: 14)
                .fill(Theme.cardBg)
                .overlay(RoundedRectangle(cornerRadius: 14)
                    .stroke(Color.white.opacity(0.08), lineWidth: 1))
        )
    }

    // ─── 头部:拖柄（独立）+ 整行可点折叠区（色点 + 名称 + 当前胶囊 + 摘要/plan）+ 操作按钮区（独立防误触） ───
    private var header: some View {
        HStack(spacing: collapsed ? 4 : 6) {
            if let dragProvider {
                Image(systemName: "line.3.horizontal")
                    .font(.system(size: 11)).foregroundColor(Theme.subGray)
                    .frame(width: 18, height: 24).contentShape(Rectangle())
                    .onDrag(dragProvider)
                    .help("拖动调整顺序；也可使用卡片菜单上移或下移")
                    .accessibilityLabel("拖动 " + runtime.config.title)
            }

            HStack(spacing: collapsed ? 5 : 7) {
                Circle()
                    .fill(accent)
                    .frame(width: 9, height: 9)
                    .shadow(color: accent.opacity(0.65), radius: 3)
                Text(runtime.config.title)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(.white)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .help(runtime.config.title)
                    .frame(minWidth: collapsed ? 45 : 0, alignment: .leading)
                if runtime.isCurrentAccount {
                    currentAccountPill
                }
                if collapsed {
                    Text(Self.summary(runtime.status, display: display))
                        .font(.system(size: 10).monospacedDigit())
                        .foregroundColor(isErrorStatus ? Theme.red : Theme.labelGray)
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                        .layoutPriority(1)
                        .help(Self.summary(runtime.status, display: display))
                    if let warning = warning {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 10))
                            .foregroundColor(isErrorStatus ? Theme.red : Theme.amber)
                            .help(warning)
                            .accessibilityLabel(warning)
                    }
                }
                Spacer(minLength: 0)
                if !collapsed, display.plan, let plan = currentPlan {
                    Text(plan)
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundColor(.white.opacity(0.94))
                        .lineLimit(1)
                        .padding(.horizontal, 7).padding(.vertical, 2)
                        .background(
                            Capsule()
                                .fill(Color.white.opacity(0.10))
                                .overlay(
                                    Capsule().stroke(Color.white.opacity(0.14), lineWidth: 1)
                                )
                        )
                        .fixedSize()
                }
            }
            .frame(minHeight: 24)
            .contentShape(Rectangle())
            .onTapGesture {
                withAnimation(.easeInOut(duration: 0.16)) {
                    collapsed.toggle()
                }
            }

            if let onRefresh {
                Button(action: onRefresh) {
                    if refreshing { ProgressView().controlSize(.mini) }
                    else { Image(systemName: "arrow.clockwise").font(.system(size: 12)) }
                }
                .buttonStyle(.plain)
                .foregroundColor(Theme.subGray)
                .frame(width: 24, height: 24)
                .contentShape(Rectangle())
                .disabled(!refreshEnabled || refreshing)
                .help("刷新此渠道")
                .accessibilityLabel("刷新 " + runtime.config.title)
            }
            Button {
                withAnimation(.easeInOut(duration: 0.16)) {
                    collapsed.toggle()
                }
            } label: {
                Image(systemName: collapsed ? "chevron.down" : "chevron.up")
                    .font(.system(size: 12)).frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundColor(Theme.subGray)
            .help(collapsed ? "展开" : "折叠")
            .accessibilityLabel((collapsed ? "展开 " : "折叠 ") + runtime.config.title)
            .accessibilityValue(collapsed ? "已折叠" : "已展开")
            .fixedSize()
        }
        .padding(.bottom, collapsed ? 0 : 12)
    }

    private var currentAccountPill: some View {
        Text("当前")
            .font(.system(size: 9, weight: .semibold))
            .foregroundColor(Theme.green)
            .padding(.horizontal, 5)
            .padding(.vertical, 1.5)
            .background(
                Capsule()
                    .fill(Theme.green.opacity(0.16))
                    .overlay(Capsule().stroke(Theme.green.opacity(0.35), lineWidth: 0.75))
            )
            .fixedSize()
            .accessibilityLabel("当前使用")
    }

    private var warning: String? {
        switch runtime.status {
        case .stale(_, _, let error): return "缓存 · " + error
        case .error(let error): return error
        default: return nil
        }
    }

    static func summary(_ status: ServiceStatus, display: ServiceDisplayOptions) -> String {
        switch status {
        case .loading: return "加载中…"
        case .error: return "加载失败"
        case .ok(let usage, _): return usageSummary(usage, display: display)
        case .stale(let usage, _, _): return "缓存 · " + usageSummary(usage, display: display)
        }
    }

    private static func usageSummary(_ usage: Usage, display: ServiceDisplayOptions) -> String {
        func number(_ value: Double) -> String { value.formatted(.number.notation(.compactName).precision(.fractionLength(0...1))) }
        func money(_ value: Double) -> String { String(format: "%.2f", value) }
        if let info = usage.apiInfo {
            if let quotas = info.quotas {
                let parts = quotas.compactMap { quota -> String? in
                    let name = quota.id == "cloud_desktop" ? "云" : quota.id == "non_cloud" ? "非云" : quota.name
                    if display.balance { return name + "余" + number(quota.remaining) }
                    if display.used { return name + "用" + number(quota.used) }
                    return nil
                }
                return parts.isEmpty ? "额度已隐藏" : parts.joined(separator: " / ")
            }
            if let router = info.openRouter {
                let scope = router.scope == .account ? "账户" : "Key"
                if display.balance {
                    return scope + (router.remaining.map { "余$" + money($0) } ?? (router.limit == nil ? "未设限额" : "额度未知"))
                }
                return display.used ? scope + "用$" + money(router.used) : "额度已隐藏"
            }
            if let balances = info.balances {
                let amount = display.balance ? balances.map { $0.currency + " " + money($0.total) }.joined(separator: " / ") : "余额已隐藏"
                return (info.isAvailable == false ? "不可用 · " : "") + (amount.isEmpty ? "余额未知" : amount)
            }
            if info.models != nil { return "暂无额度查询" }
        }
        if let balance = usage.balance {
            return display.balance ? "余" + balance.currency + money(balance.balance) : "余额已隐藏"
        }
        if usage.neutralNotice != nil && usage.windows.isEmpty {
            return "未检测到快照"
        }
        let windows = usage.windows.filter { $0.kind == .fiveHour ? display.fiveHour : display.weekly }
        if windows.isEmpty {
            if let credits = usage.resetCredits {
                return "重置券 \(credits.availableCount)次"
            }
            return "无可展示内容"
        }
        return windows.map { w in
            if w.isUnstartedFiveHour {
                return "5时 未启"
            }
            let safePct = w.pct.isFinite ? min(100, max(0, w.pct)) : 0
            return w.label + " " + number(safePct) + "%"
        }.joined(separator: " / ")
    }

    @ViewBuilder
    private var content: some View {
        switch runtime.status {
        case .loading:
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text("加载中…").font(.system(size: 12)).foregroundColor(Theme.subGray)
            }
            .padding(.vertical, 4)

        case .ok(let usage, let fetchedAt):
            usageBody(usage)
            if display.updatedAt { footerOK(fetchedAt) }

        case .stale(let usage, let cachedAt, let error):
            usageBody(usage)
            footerStale(cachedAt)
            Text(error)
                .font(.system(size: 10))
                .foregroundColor(Theme.amber)
                .fixedSize(horizontal: false, vertical: true)

        case .error(let msg):
            Text(msg)
                .font(.system(size: 12))
                .foregroundColor(Theme.red)
                .fixedSize(horizontal: false, vertical: true)
                .lineSpacing(3)
        }
    }

    private var currentPlan: String? {
        switch runtime.status {
        case .ok(let u, _): return u.plan
        case .stale(let u, _, _): return u.plan
        default: return nil
        }
    }

    // 按数据形态选择渲染:余额型(PhanRouter)、中性提示(Antigravity 缺快照)或用量窗口型(Claude/Codex/Gemini)。
    @ViewBuilder
    private func usageBody(_ usage: Usage) -> some View {
        if let info = usage.apiInfo {
            ProviderAPICardBody(info: info, display: display, accent: accent)
        } else if let b = usage.balance {
            BalanceCardBody(info: b, accent: accent, display: display)
        } else if let notice = usage.neutralNotice, usage.windows.isEmpty {
            Text(notice)
                .font(.system(size: 11))
                .foregroundColor(Theme.subGray)
                .fixedSize(horizontal: false, vertical: true)
                .lineSpacing(2)
        } else {
            let visible = usage.windows.filter { windowIsVisible($0) }
            let hasCreditsSection = usage.resetCredits != nil || runtime.config.fetcher == .codexWham
            if !visible.isEmpty {
                windows(visible)
            } else if !hasCreditsSection {
                Text("无可展示内容")
                    .font(.system(size: 12))
                    .foregroundColor(Theme.subGray)
            }
            if let credits = usage.resetCredits {
                resetCreditsBody(credits, topPadding: visible.isEmpty ? 0 : 12)
            } else if runtime.config.fetcher == .codexWham {
                Text("重置机会暂不可用，请稍后刷新")
                    .font(.system(size: 10))
                    .foregroundColor(Theme.subGray)
                    .padding(.top, visible.isEmpty ? 0 : 12)
            }
        }
    }

    private func resetCreditsBody(_ info: ResetCredits, topPadding: CGFloat = 12) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text("额度重置机会 · 剩余 \(info.availableCount) 次")
                .font(.system(size: 11, weight: .semibold))
                .foregroundColor(Theme.labelGray)
            if let count = info.applicableCount, count != info.availableCount {
                Text("当前套餐可用 \(count) 次")
            }
            if let credits = info.credits {
                ForEach(Array(credits.enumerated()), id: \.offset) { index, credit in
                    Text("第 \(index + 1) 次 · " + (credit.expiresAt.map {
                        $0.formatted(.dateTime.year().month().day().hour().minute()) + " 到期"
                    } ?? "到期时间未知") + (credit.applicable ? "" : " · 当前套餐不适用"))
                }
                if credits.count != info.availableCount {
                    Text("部分到期明细暂不可用")
                }
            } else if info.availableCount > 0 {
                Text("到期明细暂不可用，请稍后刷新")
            }
        }
        .font(.system(size: 10))
        .foregroundColor(Theme.subGray)
        .fixedSize(horizontal: false, vertical: true)
        .padding(.top, topPadding)
    }

    private func windows(_ visible: [UsageWindow]) -> some View {
        VStack(alignment: .leading, spacing: 11) {
            ForEach(visible) { w in
                let safePct = w.pct.isFinite ? w.pct : 0
                let pct = min(100, max(0, safePct))
                VStack(alignment: .leading, spacing: 5) {
                    HStack {
                        Text(w.label).font(.system(size: 11)).foregroundColor(Theme.labelGray)
                        Spacer()
                        if w.isUnstartedFiveHour {
                            Text("未启动")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundColor(Theme.subGray)
                        } else {
                            Text("\(Int(pct.rounded()))%")
                                .font(.system(size: 11, weight: .semibold).monospacedDigit())
                                .foregroundColor(Theme.barColor(pct))
                        }
                    }
                    ProgressBarView(pct: pct, unstarted: w.isUnstartedFiveHour)
                    if display.resetCountdown {
                        if w.isUnstartedFiveHour {
                            Text("首次请求后启动 5 小时计时窗口")
                                .font(.system(size: 10))
                                .foregroundColor(Theme.subGray)
                        } else if let reset = TimeFmt.resetCountdown(w.resetAt) {
                            Text(reset)
                                .font(.system(size: 10).monospacedDigit())
                                .foregroundColor(Theme.subGray)
                        }
                    }
                }
            }
        }
    }

    private func windowIsVisible(_ window: UsageWindow) -> Bool {
        switch window.kind {
        case .fiveHour: return display.fiveHour
        case .weekly:   return display.weekly
        }
    }

    static func hasVisibleSubscriptionBody(usage: Usage, display: ServiceDisplayOptions, fetcher: FetcherKind) -> Bool {
        if usage.neutralNotice != nil && usage.windows.isEmpty { return true }
        let hasWindow = usage.windows.contains { $0.kind == .fiveHour ? display.fiveHour : display.weekly }
        return hasWindow || usage.resetCredits != nil || fetcher == .codexWham
    }

    private func footerOK(_ fetchedAt: Date) -> some View {
        HStack {
            Spacer()
            Text("更新于 \(TimeFmt.hm(fetchedAt) ?? "")")
                .font(.system(size: 10)).foregroundColor(Theme.footGray)
        }
        .padding(.top, 8)
    }

    private func footerStale(_ cachedAt: Date?) -> some View {
        let prefix = runtime.config.fetcher == .antigravityLocal
            ? "⚠ 本地快照较旧"
            : "⚠ 刷新失败,显示上次结果"
        return HStack {
            Spacer()
            Text(prefix + (TimeFmt.hm(cachedAt).map { " · \($0)" } ?? ""))
                .font(.system(size: 10)).foregroundColor(Theme.amber)
                .multilineTextAlignment(.trailing)
        }
        .padding(.top, 8)
    }
}
