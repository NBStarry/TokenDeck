import SwiftUI

/// 主面板顶部的三池实时分流建议卡片（不参与拖拽，状态来自 SSOT QuotaRoutingSnapshot）。
struct RoutingCardView: View {
    let snapshot: QuotaRoutingSnapshot
    let collapsed: Bool
    var isSwitchingAccount: Bool = false
    var canSwitchAccount: (String) -> Bool = { _ in false }
    var onToggleCollapse: (Bool) -> Void = { _ in }
    var onSwitchAccount: (String) -> Void = { _ in }
    var now: Date = Date()

    @State private var drawerExpanded: Bool
    @State private var switchingServiceID: String?

    init(
        snapshot: QuotaRoutingSnapshot,
        collapsed: Bool,
        isSwitchingAccount: Bool = false,
        initialDrawerExpanded: Bool = false,
        canSwitchAccount: @escaping (String) -> Bool = { _ in false },
        onToggleCollapse: @escaping (Bool) -> Void = { _ in },
        onSwitchAccount: @escaping (String) -> Void = { _ in },
        now: Date = Date()
    ) {
        self.snapshot = snapshot
        self.collapsed = collapsed
        self.isSwitchingAccount = isSwitchingAccount
        self._drawerExpanded = State(initialValue: initialDrawerExpanded)
        self.canSwitchAccount = canSwitchAccount
        self.onToggleCollapse = onToggleCollapse
        self.onSwitchAccount = onSwitchAccount
        self.now = now
    }

    private struct PoolTileItem: Identifiable {
        let id: String
        let name: String
        let short: String
        let accent: Color
        let pool: RoutingPoolStatus
        let detailTooltip: String?
    }

    private var poolItems: [PoolTileItem] {
        let codex = snapshot.pools.codex
        let codexTooltip: String? = {
            var parts: [String] = []
            if let primary = codex.primary {
                parts.append("主耗 #\(primary.shortId)")
                if primary.resetCreditsApplicable > 0 {
                    parts.append("可用重置券 x\(primary.resetCreditsApplicable)")
                }
            }
            if let backup = codex.bestBackup {
                parts.append("备用 #\(backup.shortId) 周剩\(Self.roundedPercent(backup.remWk))%")
            }
            return parts.isEmpty ? nil : parts.joined(separator: " · ")
        }()
        return [
            PoolTileItem(
                id: "gemini",
                name: "Gemini",
                short: "Gem",
                accent: Theme.gemini,
                pool: snapshot.pools.gemini,
                detailTooltip: nil
            ),
            PoolTileItem(
                id: "claude",
                name: "Claude",
                short: "Cla",
                accent: Theme.agyClaude,
                pool: snapshot.pools.claude,
                detailTooltip: nil
            ),
            PoolTileItem(
                id: "codex",
                name: "Codex",
                short: "Cdx",
                accent: Theme.codex,
                pool: codex.asPoolStatus,
                detailTooltip: codexTooltip
            ),
        ]
    }

    private var staleBadgeText: String? {
        guard let mins = snapshot.staleAgeMinutes(at: now) else { return nil }
        return "缓存 \(mins)m"
    }

    private var hoverTooltip: String {
        let summary = snapshot.routing.summary.trimmingCharacters(in: .whitespacesAndNewlines)
        if summary.isEmpty || summary == snapshot.routing.headline {
            return snapshot.routing.headline
        }
        return "\(snapshot.routing.headline)\n\(summary)"
    }

    var body: some View {
        if snapshot.hasAnyAvailablePool {
            Group {
                if collapsed {
                    collapsedView
                } else {
                    expandedView
                }
            }
            .background(
                RoundedRectangle(cornerRadius: 14)
                    .fill(Theme.cardBg)
                    .overlay(
                        RoundedRectangle(cornerRadius: 14)
                            .stroke(Color.white.opacity(0.08), lineWidth: 1)
                    )
            )
            .onChange(of: isSwitchingAccount) { switching in
                if !switching { switchingServiceID = nil }
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("routing-card")
        }
    }

    // ─── 折叠态：36pt 单行，整行可点展开 ───
    private var collapsedView: some View {
        HStack(spacing: 6) {
            HStack(spacing: 5) {
                ForEach(poolItems) { item in
                    HStack(spacing: 3) {
                        Circle()
                            .fill(Self.dotColor(for: item.pool))
                            .frame(width: 7, height: 7)
                        Text(item.short)
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundColor(item.pool.available ? Theme.labelGray : Theme.footGray)
                    }
                    .opacity(item.pool.available ? 1 : 0.5)
                    .fixedSize()
                }
            }
            .fixedSize()

            Text(snapshot.routing.headline)
                .font(.system(size: 11))
                .foregroundColor(Theme.labelGray)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)

            if let stale = staleBadgeText {
                stalePill(stale)
            }

            Image(systemName: "chevron.down")
                .font(.system(size: 11, weight: .medium))
                .foregroundColor(Theme.subGray)
                .frame(width: 20, height: 20)
        }
        .padding(.horizontal, 12)
        .frame(minHeight: 36)
        .contentShape(Rectangle())
        .onTapGesture {
            withAnimation(.easeInOut(duration: 0.16)) {
                onToggleCollapse(false)
            }
        }
        .help(hoverTooltip)
        .accessibilityLabel("智能分流建议，已折叠：\(snapshot.routing.headline)")
        .accessibilityAddTraits(.isButton)
    }

    // ─── 展开态：三池磁贴 + 行动建议 + 可展开 T1–T7 抽屉 ───
    private var expandedView: some View {
        VStack(alignment: .leading, spacing: 8) {
            expandedHeader
            poolGrid
            adviceBar
            if !snapshot.routing.tasks.isEmpty {
                tasksDrawer
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }

    private var expandedHeader: some View {
        HStack(spacing: 6) {
            HStack(spacing: 6) {
                Text("智能分流")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundColor(.white)
                if let stale = staleBadgeText {
                    stalePill(stale)
                }
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
            .onTapGesture {
                withAnimation(.easeInOut(duration: 0.16)) {
                    onToggleCollapse(true)
                }
            }
            .help(hoverTooltip)

            Button {
                withAnimation(.easeInOut(duration: 0.16)) {
                    onToggleCollapse(true)
                }
            } label: {
                Image(systemName: "chevron.up")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(Theme.subGray)
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("折叠智能分流")
            .accessibilityLabel("折叠智能分流")
        }
    }

    // 三池等宽 3 列磁贴
    private var poolGrid: some View {
        HStack(alignment: .top, spacing: 6) {
            ForEach(poolItems) { item in
                poolTile(item)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder
    private func poolTile(_ item: PoolTileItem) -> some View {
        if !item.pool.available {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 4) {
                    Circle()
                        .fill(Color(hex: "#58585E"))
                        .frame(width: 7, height: 7)
                    Text(item.name)
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundColor(Theme.footGray)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
                Text("未接入")
                    .font(.system(size: 10.5))
                    .foregroundColor(Theme.footGray)
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(Color.white.opacity(0.02))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8)
                            .strokeBorder(
                                Color.white.opacity(0.18),
                                style: StrokeStyle(lineWidth: 1, dash: [4, 3])
                            )
                    )
            )
        } else {
            let tierColor = Theme.tierColor(item.pool.tier)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 4) {
                    Circle()
                        .fill(tierColor)
                        .frame(width: 7, height: 7)
                    Text(item.name)
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundColor(item.accent)
                        .lineLimit(1)
                }

                HStack(alignment: .firstTextBaseline, spacing: 2) {
                    Text(item.pool.tier.displayLabel)
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundColor(tierColor)
                        .lineLimit(1)
                    Spacer(minLength: 0)
                    if let pace = Self.formatPace(item.pool.paceRatio) {
                        Text(pace)
                            .font(.system(size: 9.5).monospacedDigit())
                            .foregroundColor(Theme.subGray)
                            .lineLimit(1)
                    }
                }

                VStack(alignment: .leading, spacing: 1) {
                    Text(Self.formatFiveHourText(item.pool))
                        .font(.system(size: 9.5).monospacedDigit())
                        .foregroundColor(item.pool.unstarted5h || item.pool.rem5h == nil ? Theme.footGray : Theme.labelGray)
                        .lineLimit(1)
                    Text(Self.formatWeeklyText(item.pool))
                        .font(.system(size: 9.5).monospacedDigit())
                        .foregroundColor(item.pool.remWk == nil ? Theme.footGray : Theme.labelGray)
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(Color.white.opacity(0.04))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8)
                            .stroke(Color.white.opacity(0.08), lineWidth: 1)
                    )
            )
            .help(item.detailTooltip ?? "\(item.name) · \(item.pool.tier.displayLabel)")
        }
    }

    // 行动建议条 + 本机已存账号一键切号按钮
    private var adviceBar: some View {
        let switchableActions = snapshot.routing.actions.filter { action in
            guard let targetID = action.targetServiceId, !targetID.isEmpty else { return false }
            return canSwitchAccount(targetID)
        }
        let passiveActions = snapshot.routing.actions.filter { action in
            guard let targetID = action.targetServiceId, !targetID.isEmpty else { return true }
            return !canSwitchAccount(targetID)
        }

        return VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .center, spacing: 6) {
                Text(snapshot.routing.headline)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundColor(.white.opacity(0.92))
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)

                if let primarySwitch = switchableActions.first,
                   let targetID = primarySwitch.targetServiceId {
                    switchAccountButton(action: primarySwitch, serviceID: targetID)
                }
            }

            if switchableActions.count > 1 {
                HStack(spacing: 6) {
                    ForEach(Array(switchableActions.dropFirst())) { action in
                        if let targetID = action.targetServiceId {
                            switchAccountButton(action: action, serviceID: targetID)
                        }
                    }
                }
            }

            if !passiveActions.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(passiveActions.prefix(2)) { action in
                        HStack(spacing: 5) {
                            Circle()
                                .fill(Theme.blue)
                                .frame(width: 4.5, height: 4.5)
                            Text(action.label)
                                .font(.system(size: 9.5))
                                .foregroundColor(Theme.labelGray)
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(Color.white.opacity(0.035))
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .stroke(Color.white.opacity(0.07), lineWidth: 1)
                )
        )
        .help(hoverTooltip)
    }

    private func switchAccountButton(action: RoutingAction, serviceID: String) -> some View {
        let shortID = Self.shortID(for: action, serviceID: serviceID)
        let busy = isSwitchingAccount || switchingServiceID == serviceID
        return Button {
            guard !isSwitchingAccount else { return }
            switchingServiceID = serviceID
            onSwitchAccount(serviceID)
        } label: {
            HStack(spacing: 4) {
                if busy {
                    ProgressView()
                        .controlSize(.mini)
                        .scaleEffect(0.75)
                }
                Text("切 #\(shortID) →")
                    .font(.system(size: 10, weight: .semibold).monospacedDigit())
                    .lineLimit(1)
            }
            .foregroundColor(Theme.green)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(
                Capsule()
                    .fill(Theme.green.opacity(0.16))
                    .overlay(
                        Capsule().stroke(Theme.green.opacity(0.38), lineWidth: 0.8)
                    )
            )
        }
        .buttonStyle(.plain)
        .disabled(isSwitchingAccount)
        .fixedSize()
        .help(action.label)
        .accessibilityLabel("切换到备用账号 \(shortID)")
    }

    // 默认收起的可展开 T1–T7 任务路由抽屉（完全数据驱动）
    private var tasksDrawer: some View {
        VStack(alignment: .leading, spacing: 6) {
            Divider().overlay(Color.white.opacity(0.08))

            Button {
                withAnimation(.easeInOut(duration: 0.16)) {
                    drawerExpanded.toggle()
                }
            } label: {
                HStack(spacing: 6) {
                    Text("任务分流建议（T1–T\(snapshot.routing.tasks.count)）")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundColor(Theme.subGray)
                    Spacer(minLength: 0)
                    Image(systemName: drawerExpanded ? "chevron.up" : "chevron.down")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundColor(Theme.subGray)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("routing-tasks-toggle")
            .accessibilityValue(drawerExpanded ? "已展开" : "已折叠")

            if drawerExpanded {
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(snapshot.routing.tasks) { task in
                        taskRow(task)
                    }
                }
            }
        }
    }

    private func taskRow(_ task: RoutingTask) -> some View {
        let poolDotColor = Self.poolDotColor(for: task.pool, pools: snapshot.pools)
        return VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 5) {
                Text(task.id)
                    .font(.system(size: 9.5, weight: .bold).monospacedDigit())
                    .foregroundColor(Theme.labelGray)
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1)
                    .background(RoundedRectangle(cornerRadius: 4).fill(Color.white.opacity(0.09)))
                    .fixedSize()

                Text(task.label)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundColor(.white.opacity(0.9))
                    .lineLimit(1)
                    .truncationMode(.tail)

                Spacer(minLength: 4)

                HStack(spacing: 4) {
                    Circle()
                        .fill(poolDotColor)
                        .frame(width: 6, height: 6)
                    Text(task.model)
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundColor(Theme.labelGray)
                        .lineLimit(1)
                    Text(task.effort)
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundColor(Theme.labelGray)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(
                            Capsule()
                                .fill(Color.white.opacity(0.10))
                                .overlay(Capsule().stroke(Color.white.opacity(0.14), lineWidth: 0.75))
                        )
                }
                .fixedSize()
            }

            let sub = Self.taskSubtitle(task)
            if !sub.isEmpty {
                Text(sub)
                    .font(.system(size: 9.5))
                    .foregroundColor(Theme.footGray)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 5)
        .background(
            RoundedRectangle(cornerRadius: 7)
                .fill(Color.white.opacity(0.03))
        )
    }

    private func stalePill(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 9.5, weight: .semibold).monospacedDigit())
            .foregroundColor(Theme.amber)
            .padding(.horizontal, 6)
            .padding(.vertical, 1.5)
            .background(
                Capsule()
                    .fill(Theme.amber.opacity(0.14))
                    .overlay(Capsule().stroke(Theme.amber.opacity(0.32), lineWidth: 0.8))
            )
            .fixedSize()
    }

    // ─── 纯函数格式化（方便单测覆盖） ───
    static func roundedPercent(_ value: Double) -> Int {
        guard value.isFinite else { return 0 }
        return Int(min(100, max(0, value)).rounded())
    }

    static func formatFiveHourText(_ pool: RoutingPoolStatus) -> String {
        if pool.unstarted5h { return "5h未启" }
        guard let rem = pool.rem5h, rem.isFinite else { return "5h --" }
        return "5h剩\(roundedPercent(rem))%"
    }

    static func formatWeeklyText(_ pool: RoutingPoolStatus) -> String {
        guard let rem = pool.remWk, rem.isFinite else { return "周 --" }
        return "周剩\(roundedPercent(rem))%"
    }

    static func formatPace(_ paceRatio: Double?) -> String? {
        guard let paceRatio, paceRatio.isFinite else { return nil }
        return String(format: "%.1fx", paceRatio)
    }

    static func dotColor(for pool: RoutingPoolStatus) -> Color {
        pool.available ? Theme.tierColor(pool.tier) : Color(hex: "#58585E")
    }

    static func poolDotColor(for poolKey: String, pools: RoutingPools) -> Color {
        switch poolKey.lowercased() {
        case "gemini": return dotColor(for: pools.gemini)
        case "claude": return dotColor(for: pools.claude)
        case "codex":  return dotColor(for: pools.codex.asPoolStatus)
        default:       return Theme.footGray
        }
    }

    static func shortID(for action: RoutingAction, serviceID: String) -> String {
        if let short = action.targetShortId, !short.isEmpty { return short }
        return String(serviceID.suffix(4))
    }

    static func taskSubtitle(_ task: RoutingTask) -> String {
        var parts: [String] = []
        let overflow = task.overflow.trimmingCharacters(in: .whitespacesAndNewlines)
        let note = task.note.trimmingCharacters(in: .whitespacesAndNewlines)
        if !overflow.isEmpty { parts.append("溢出: \(overflow)") }
        if !note.isEmpty { parts.append(note) }
        return parts.joined(separator: " · ")
    }
}
