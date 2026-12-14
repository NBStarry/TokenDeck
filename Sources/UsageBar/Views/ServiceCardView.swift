import SwiftUI

struct ServiceCardView: View {
    let runtime: ServiceRuntime
    var refreshing = false
    var refreshEnabled = true
    var onRefresh: (() -> Void)? = nil

    var dragProvider: (() -> NSItemProvider)?

    @AppStorage private var collapsed: Bool

    init(runtime: ServiceRuntime, refreshing: Bool = false, refreshEnabled: Bool = true, onRefresh: (() -> Void)? = nil, dragProvider: (() -> NSItemProvider)? = nil, defaults: UserDefaults? = nil) {
        self.dragProvider = dragProvider
        self.runtime = runtime
        self.refreshing = refreshing
        self.refreshEnabled = refreshEnabled
        self.onRefresh = onRefresh
        _collapsed = AppStorage(wrappedValue: false, "cardCollapsed." + runtime.config.id, store: defaults)
    }

    private var accent: Color { Theme.accessibleAccent(hex: runtime.config.accent, serviceID: runtime.config.id) }
    private var brand: String {
        switch runtime.config.fetcher {
        case .codexWham: return "Codex"
        case .phanthyCode: return "Phanthy Code"
        default: return runtime.config.title
        }
    }
    private var display: ServiceDisplayOptions { runtime.config.display }

    @ViewBuilder var body: some View {
        if let dragProvider {
            card.onDrag(dragProvider)
        } else {
            card
        }
    }

    private var card: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            if !collapsed {
                content.padding(.horizontal, 4)
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, 10)
        .padding(.bottom, collapsed ? 10 : 14)
        .background(
            RoundedRectangle(cornerRadius: 14)
                .fill(Theme.cardBg)
                .overlay(RoundedRectangle(cornerRadius: 14)
                    .stroke(Color.white.opacity(0.08), lineWidth: 1))
        )
        .contentShape(RoundedRectangle(cornerRadius: 14))
    }

    // ─── 十月统一卡片头部：品牌色标题 + 紧凑当前胶囊 + 竖线分隔语义色摘要 + 整行可点折叠（排除按钮区防误触） ───
    private var header: some View {
        HStack(spacing: 1) {
            HStack(spacing: 1) {
                Text(collapsed && runtime.config.fetcher != .codexWham ? brand : runtime.config.title)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(Theme.brandColor(
                        runtime.config.fetcher,
                        fallback: runtime.config.accent,
                        isPhanRouter: runtime.config.id == "phanrouter" || runtime.config.title.caseInsensitiveCompare("PhanRouter") == .orderedSame,
                        serviceID: runtime.config.id
                    ))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .help(runtime.config.title)
                    .accessibilityLabel(runtime.config.title)
                    .layoutPriority(2)
                    .fixedSize(horizontal: collapsed && runtime.config.fetcher == .phanthyCode, vertical: true)
                    .frame(maxWidth: collapsed ? .infinity : nil, alignment: .leading)
                if runtime.isCurrentAccount {
                    currentAccountPill
                }
                if collapsed {
                    HStack(spacing: 2) {
                        let parts = Self.collapsedQuotaBriefs(runtime.status, display: display, detectUnstarted: true)
                        if parts.isEmpty {
                            Self.summaryText(Self.summarySegments(runtime.status, display: display, accent: accent)).lineLimit(1)
                        } else {
                            ForEach(Array(parts.enumerated()), id: \.offset) { index, part in
                                if index > 0 { Rectangle().fill(Color.white.opacity(0.16)).frame(width: 1, height: 12) }
                                HStack(spacing: 1) {
                                    Text(part.label)
                                    Text(part.valueText == "比例不可用" ? "未知" : part.valueText)
                                        .fontWeight(.semibold).monospacedDigit().foregroundColor(part.valueColor)
                                }.fixedSize()
                                    .help(part.label + " " + part.valueText)
                                    .accessibilityElement(children: .ignore)
                                    .accessibilityLabel(part.label + " " + part.valueText)
                            }
                        }
                    }
                    .font(.system(size: 11)).foregroundColor(.white)
                    .fixedSize(horizontal: true, vertical: false)
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 11)).foregroundColor(warningColor)
                        .opacity(warning == nil ? 0 : 1).frame(width: 12)
                        .help(warning ?? "").accessibilityHidden(warning == nil)
                        .accessibilityLabel(warning ?? "")
                }
                if !collapsed { Spacer(minLength: 0) }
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
            .frame(height: 22)
            .contentShape(Rectangle())
            .onTapGesture {
                withAnimation(.easeInOut(duration: 0.16)) {
                    collapsed.toggle()
                }
            }

            HStack(spacing: 2) {
                if let onRefresh {
                    Button(action: onRefresh) {
                        if refreshing { ProgressView().controlSize(.mini) }
                        else { Image(systemName: "arrow.clockwise").font(.system(size: 12)) }
                    }
                    .buttonStyle(.plain)
                    .foregroundColor(Theme.subGray)
                    .frame(width: 20, height: 20)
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
                        .font(.system(size: 12)).frame(width: 20, height: 20)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundColor(Theme.subGray)
                .help(collapsed ? "展开" : "折叠")
                .accessibilityLabel((collapsed ? "展开 " : "折叠 ") + runtime.config.title)
                .accessibilityValue(collapsed ? "已折叠" : "已展开")
                .fixedSize()
            }.fixedSize()
        }
        .frame(height: 22)
        .padding(.bottom, collapsed ? 0 : 12)
    }

    private var currentAccountPill: some View {
        Text("当前")
            .font(.system(size: collapsed ? 8.5 : 9, weight: .semibold))
            .foregroundColor(Theme.green)
            .padding(.horizontal, collapsed ? 1.5 : 5)
            .padding(.vertical, collapsed ? 0.5 : 1.5)
            .background(
                Capsule()
                    .fill(Theme.green.opacity(0.16))
                    .overlay(Capsule().stroke(Theme.green.opacity(0.35), lineWidth: 0.75))
            )
            .padding(.leading, collapsed ? 0 : 4)
            .fixedSize()
            .accessibilityLabel("当前使用")
    }

    private var warningColor: Color {
        if case .error = runtime.status { return Theme.red }
        return Theme.amber
    }

    struct CollapsedQuotaBrief {
        let label: String
        let valueText: String
        let valueColor: Color
    }

    struct SummarySegment {
        let text: String
        let fontSize: CGFloat
        let weight: Font.Weight
        let color: Color
    }

    static func quotaBriefs(_ status: ServiceStatus, display: ServiceDisplayOptions) -> [(String, String)] {
        collapsedQuotaBriefs(status, display: display).map { ($0.label, $0.valueText) }
    }

    static func collapsedQuotaBriefs(_ status: ServiceStatus, display: ServiceDisplayOptions, detectUnstarted: Bool = false) -> [CollapsedQuotaBrief] {
        let usage: Usage
        switch status {
        case .ok(let value, _), .stale(let value, _, _): usage = value
        default: return []
        }
        if let quotas = usage.apiInfo?.quotas {
            guard display.used else { return [] }
            return quotas.map { quota in
                let name = quota.id == "cloud_desktop" ? "云" : quota.id == "non_cloud" ? "本地" : quota.name
                let percent = ProviderAPICardBody.usedPercent(for: quota)
                return CollapsedQuotaBrief(label: name, valueText: percent.map(Self.percentLabel) ?? "比例不可用",
                                           valueColor: percent.map(Theme.barColor) ?? Theme.subGray)
            }
        }
        return usage.windows.filter { $0.kind == .fiveHour ? display.fiveHour : display.weekly }.map { w in
            if detectUnstarted && w.isUnstartedFiveHour {
                return CollapsedQuotaBrief(label: "5时", valueText: "未启", valueColor: Theme.subGray)
            }
            return CollapsedQuotaBrief(
                label: w.kind == .fiveHour ? "5时" : "周",
                valueText: w.pct.isFinite ? Self.integerPercentLabel(w.pct) : "比例不可用",
                valueColor: w.pct.isFinite ? Theme.barColor(w.pct) : Theme.subGray
            )
        }
    }

    static func percentLabel(_ percent: Double) -> String {
        percent.formatted(.number.precision(.fractionLength(0...1))) + "%"
    }

    /// 订阅窗口统一按四舍五入整数百分比展示（无小数位）。
    static func integerPercentLabel(_ percent: Double) -> String {
        let clamped = min(100, max(0, percent.isFinite ? percent : 0))
        return "\(Int(clamped.rounded()))%"
    }

    private var warning: String? {
        switch runtime.status {
        case .stale(_, _, let error): return "缓存 · " + error
        case .error(let error): return error
        default: return nil
        }
    }

    static func summary(_ status: ServiceStatus, display: ServiceDisplayOptions, isCodex: Bool = false) -> String {
        summarySegments(status, display: display, accent: .white, isCodex: isCodex).map(\.text).joined()
    }

    static func summarySegments(_ status: ServiceStatus, display: ServiceDisplayOptions,
                                accent: Color, isCodex: Bool = false) -> [SummarySegment] {
        switch status {
        case .loading:
            return [SummarySegment(text: "加载中…", fontSize: 12, weight: .regular, color: Theme.subGray)]
        case .error:
            return [SummarySegment(text: "加载失败", fontSize: 12, weight: .regular, color: Theme.red)]
        case .ok(let usage, _):
            return usageSummarySegments(usage, display: display, accent: accent, isCodex: isCodex)
        case .stale(let usage, _, _):
            return [SummarySegment(text: "缓存 · ", fontSize: 11, weight: .regular, color: Theme.amber)]
                + usageSummarySegments(usage, display: display, accent: accent, isCodex: isCodex)
        }
    }

    private static func summaryText(_ segments: [SummarySegment]) -> Text {
        segments.reduce(Text("")) { text, segment in
            text + Text(segment.text).font(.system(size: segment.fontSize, weight: segment.weight)).foregroundColor(segment.color)
        }
    }

    private static func usageSummarySegments(_ usage: Usage, display: ServiceDisplayOptions,
                                             accent: Color, isCodex: Bool) -> [SummarySegment] {
        func number(_ value: Double) -> String { value.formatted(.number.notation(.compactName).precision(.fractionLength(0...1))) }
        func money(_ value: Double) -> String { String(format: "%.2f", value) }
        func part(_ text: String, color: Color = .white, size: CGFloat = 11, weight: Font.Weight = .regular) -> SummarySegment {
            SummarySegment(text: text, fontSize: size, weight: weight, color: color)
        }
        func joined(_ groups: [[SummarySegment]], separator: String) -> [SummarySegment] {
            groups.enumerated().flatMap { index, group in
                (index == 0 ? [] : [part(separator)]) + group
            }
        }
        if let info = usage.apiInfo {
            if let quotas = info.quotas {
                let groups = quotas.compactMap { quota -> [SummarySegment]? in
                    guard display.used else { return nil }
                    let name = quota.id == "cloud_desktop" ? "云" : quota.id == "non_cloud" ? "本地" : quota.name
                    let percent = ProviderAPICardBody.usedPercent(for: quota)
                    // The legacy summary keeps one decimal; the header brief uses percentLabel instead.
                    return [part(name + " "), part(percent.map { String(format: "%.1f%%", $0) } ?? "比例不可用",
                        color: percent.map(Theme.barColor) ?? Theme.subGray, weight: .semibold)]
                }
                return groups.isEmpty ? [part("额度已隐藏", color: Theme.subGray)] : joined(groups, separator: " · ")
            }
            if let router = info.openRouter {
                let scope = router.scope == .account ? "账户" : "Key"
                if display.balance {
                    if let remaining = router.remaining { return [part(scope + "余$"), part(money(remaining), color: accent)] }
                    return [part(scope), part(router.limit == nil ? "未设限额" : "额度未知", color: Theme.subGray)]
                }
                return display.used ? [part(scope + "用$"), part(money(router.used), color: Theme.subGray)]
                    : [part("额度已隐藏", color: Theme.subGray)]
            }
            if let balances = info.balances {
                let amounts = joined(balances.map { [part($0.currency + " "), part(money($0.total), color: accent)] }, separator: " / ")
                let amount = display.balance ? (amounts.isEmpty ? [part("余额未知", color: Theme.subGray)] : amounts)
                    : [part("余额已隐藏", color: Theme.subGray)]
                return (info.isAvailable == false ? [part("不可用 · ", color: Theme.amber)] : []) + amount
            }
            if info.models != nil { return [part("暂无额度查询", color: Theme.subGray)] }
        }
        if let balance = usage.balance {
            return display.balance ? [part("余" + balance.currency), part(money(balance.balance), color: accent)]
                : [part("余额已隐藏", color: Theme.subGray, size: 12)]
        }
        if usage.neutralNotice != nil && usage.windows.isEmpty {
            return [part("未检测到快照", color: Theme.subGray)]
        }
        let windows = usage.windows.filter { $0.kind == .fiveHour ? display.fiveHour : display.weekly }
        if windows.isEmpty {
            if let credits = usage.resetCredits {
                return [part("重置券 \(credits.availableCount)次", color: Theme.labelGray)]
            }
            return [part("无可展示内容", color: Theme.subGray, size: 12)]
        }
        let groups = windows.map { window -> [SummarySegment] in
            if window.isUnstartedFiveHour {
                return [part("5时 "), part("未启", color: Theme.subGray, weight: .medium)]
            }
            return [part(window.label + " "), part(window.pct.isFinite ? Self.integerPercentLabel(window.pct) : "比例不可用",
                color: window.pct.isFinite ? Theme.barColor(window.pct) : Theme.subGray, weight: .semibold)]
        }
        return joined(groups, separator: " / ")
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
        // Antigravity 卡片不展示模型名（如 Neon/Carbon）
        if runtime.config.fetcher == .antigravityLocal { return nil }
        switch runtime.status {
        case .ok(let u, _): return u.plan
        case .stale(let u, _, _): return u.plan
        default: return nil
        }
    }

    // 按数据形态选择渲染:API 额度/余额、中性提示(Antigravity 缺快照)或用量窗口型(Claude/Codex/Gemini)。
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
            let inlineCredits = runtime.config.fetcher == .codexWham && display.balance
                ? (usage.codexCredits ?? CodexCredits(balance: nil, unlimited: false))
                : nil
            if !visible.isEmpty || !hasCreditsSection {
                windows(visible, credits: inlineCredits)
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

    private func windows(_ visible: [UsageWindow], credits: CodexCredits?) -> some View {
        VStack(alignment: .leading, spacing: 11) {
            if visible.isEmpty {
                Text("无可展示内容")
                    .lineLimit(1).truncationMode(.tail)
                    .font(.system(size: 12))
                    .foregroundColor(Theme.subGray)
            }
            ForEach(visible) { w in
                let safePct = w.pct.isFinite ? w.pct : 0
                let pct = min(100, max(0, safePct))
                VStack(alignment: .leading, spacing: 5) {
                    HStack {
                        Text(w.label).font(.system(size: 11)).foregroundColor(.white).fixedSize()
                        if w.id == visible.first?.id, let credits {
                            Text(credits.inlineText)
                                .font(.system(size: 10)).foregroundColor(Theme.subGray)
                                .lineLimit(1).truncationMode(.tail)
                                .frame(maxWidth: .infinity)
                                .help(credits.displayText).accessibilityLabel(credits.displayText)
                        } else { Spacer() }
                        if w.isUnstartedFiveHour {
                            Text("未启动")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundColor(Theme.subGray)
                                .fixedSize()
                        } else {
                            Text("已用 " + Self.integerPercentLabel(pct))
                                .font(.system(size: 11, weight: .semibold).monospacedDigit())
                                .foregroundColor(Theme.barColor(pct)).fixedSize()
                        }
                    }
                    ProgressBarView(pct: pct, unstarted: w.isUnstartedFiveHour)
                    if display.resetCountdown {
                        if w.isUnstartedFiveHour {
                            Text("首次请求后启动 5 小时计时窗口")
                                .font(.system(size: 10))
                                .foregroundColor(Theme.subGray)
                        } else if !sharedWindowReset(visible), let reset = w.resetAt {
                            Text(TimeFmt.resetLabel(reset))
                                .font(.system(size: 10).monospacedDigit())
                                .foregroundColor(Theme.subGray)
                        }
                    }
                }
            }
            if display.resetCountdown, sharedWindowReset(visible), let reset = visible.first?.resetAt {
                Text(TimeFmt.resetLabel(reset))
                    .font(.system(size: 10).monospacedDigit())
                    .foregroundColor(Theme.subGray)
            }
        }
    }

    private func sharedWindowReset(_ windows: [UsageWindow]) -> Bool {
        windows.count == 2 && windows[0].resetAt != nil && windows[0].resetAt == windows[1].resetAt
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
