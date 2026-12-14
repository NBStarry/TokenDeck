import SwiftUI

struct DisplaySettingsView: View {
    @EnvironmentObject var store: UsageStore
    var showsRelayPanel = true

    @State private var keychainExpanded = false
    @State private var codexExpanded = false
    @State private var openRouterExpanded = false
    @State private var relayExpanded = false
    @State private var alertsExpanded = false

    private var showRoutingCardBinding: Binding<Bool> {
        Binding(
            get: { store.config.display.showRoutingCard },
            set: { store.setShowRoutingCard($0) }
        )
    }

    // 手机中转面板内容：显示地址 + 二维码，供手机扫码配置（仅展开时构建）。
    private var relayPanelContent: some View {
        let s = RelayConfigStore.loadOrCreate()
        let ipOpt = TailscaleAddress.current()
        let isDetected = ipOpt != nil
        let ip = ipOpt ?? "（未检测到 Tailscale）"
        let url = isDetected ? "http://\(ip):\(s.port)" : ip
        let payload = "{\"url\":\"http://\(ip):\(s.port)\",\"secret\":\"\(s.secret)\"}"
        return VStack(alignment: .leading, spacing: 8) {
            Text(url)
                .font(.system(size: 11))
                .foregroundColor(.white.opacity(0.8))
                .textSelection(.enabled)
            if isDetected, let img = qrImage(payload) {
                Image(nsImage: img)
                    .resizable()
                    .interpolation(.none)
                    .frame(width: 140, height: 140)
            }
            Text("手机端扫码配置（需同一 Tailscale 网络）")
                .font(.system(size: 10))
                .foregroundColor(.white.opacity(0.55))
        }
    }

    private var keychainSummaryBadge: String? {
        if store.isAuthorizingKeychain { return "授权中" }
        if store.keychainNotice != nil { return "有提示" }
        return "按需"
    }

    private var codexSummaryBadge: String? {
        let count = store.config.codexAccounts.count
        return count > 0 ? "\(count) 个账号" : nil
    }

    private var alertsSummaryBadge: String {
        store.config.alerts.enabled ? "已开启" : "已关闭"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            // 智能分流建议开关
            VStack(alignment: .leading, spacing: 4) {
                Toggle(isOn: showRoutingCardBinding) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("显示智能分流建议")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundColor(.white.opacity(0.96))
                        Text("在主面板顶部显示三池水位与任务分流建议")
                            .font(.system(size: 10))
                            .foregroundColor(Theme.subGray)
                    }
                }
                .toggleStyle(.checkbox)
                .accessibilityIdentifier("show-routing-card-toggle")
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(10)
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(Color.black.opacity(0.24))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8)
                            .stroke(Color.white.opacity(0.16), lineWidth: 1)
                    )
            )

            // 钥匙串访问授权（默认折叠，有提示或授权中时自动展开）
            CollapsibleSettingsGroup(
                title: "钥匙串访问授权",
                badge: keychainSummaryBadge,
                expanded: Binding(
                    get: { keychainExpanded || store.isAuthorizingKeychain || store.keychainNotice != nil },
                    set: { keychainExpanded = $0 }
                )
            ) {
                VStack(alignment: .leading, spacing: 6) {
                    Button(store.isAuthorizingKeychain ? "正在等待系统授权…" : "授权钥匙串访问") {
                        Task { await store.authorizeKeychain() }
                    }
                    .disabled(store.isAuthorizingKeychain)
                    Text("首次使用凭证助手时选择“始终允许”。主应用更新复用同一助手；助手自身升级时可能需重新授权。")
                        .font(.system(size: 10))
                        .foregroundColor(Theme.subGray)
                        .fixedSize(horizontal: false, vertical: true)
                    if let notice = store.keychainNotice {
                        Text(notice)
                            .font(.system(size: 10))
                            .foregroundColor(Theme.labelGray)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }

            CollapsibleSettingsGroup(
                title: "Codex 多账户",
                badge: codexSummaryBadge,
                expanded: $codexExpanded
            ) {
                CodexAccountSettingsView()
            }

            CollapsibleSettingsGroup(
                title: "OpenRouter API Key",
                badge: nil,
                expanded: $openRouterExpanded
            ) {
                OpenRouterSettingsView()
            }

            if showsRelayPanel {
                CollapsibleSettingsGroup(
                    title: "手机中转",
                    badge: nil,
                    expanded: $relayExpanded
                ) {
                    relayPanelContent
                }
            }

            CollapsibleSettingsGroup(
                title: "订阅号告警",
                badge: alertsSummaryBadge,
                expanded: $alertsExpanded
            ) {
                AlertSettingsView()
            }

            Text("上移或下移渠道将清除手动卡片顺序，恢复渠道排序。")
                .font(.system(size: 10)).foregroundColor(Theme.subGray)

            Text("渠道商")
                .font(.system(size: 12, weight: .semibold))
                .foregroundColor(.white.opacity(0.92))

            VStack(alignment: .leading, spacing: 10) {
                ForEach(Array(store.config.services.enumerated()), id: \.element.id) { index, cfg in
                    ServiceDisplaySettingsRow(config: cfg, index: index,
                                              count: store.config.services.count)
                }
            }
            .padding(.trailing, 2)

            if let error = store.configSaveError {
                Text(error)
                    .font(.system(size: 10))
                    .foregroundColor(Theme.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Text("保存到 ~/.config/usage-bar/config.json")
                .font(.system(size: 10))
                .foregroundColor(Theme.footGray)
        }
    }
}

private struct CollapsibleSettingsGroup<Content: View>: View {
    let title: String
    let badge: String?
    @Binding var expanded: Bool
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: expanded ? 8 : 0) {
            Button {
                withAnimation(.easeInOut(duration: 0.16)) {
                    expanded.toggle()
                }
            } label: {
                HStack(spacing: 6) {
                    Text(title)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(.white.opacity(0.94))
                    if let badge {
                        Text(badge)
                            .font(.system(size: 9.5, weight: .medium))
                            .foregroundColor(Theme.labelGray)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                            .background(Capsule().fill(Color.white.opacity(0.09)))
                    }
                    Spacer(minLength: 0)
                    Image(systemName: expanded ? "chevron.up" : "chevron.down")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundColor(Theme.subGray)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(expanded ? "已展开" : "已折叠")

            if expanded {
                content()
            }
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(Color.black.opacity(0.24))
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .stroke(Color.white.opacity(0.16), lineWidth: 1)
                )
        )
    }
}

private struct AlertSettingsView: View {
    @EnvironmentObject var store: UsageStore

    private var enabledBinding: Binding<Bool> {
        Binding(
            get: { store.config.alerts.enabled },
            set: { store.setAlertsEnabled($0) }
        )
    }

    private var cooldownBinding: Binding<Int> {
        Binding(
            get: { max(1, store.config.alerts.cooldownSeconds / 60) },
            set: { store.setAlertCooldownMinutes($0) }
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            Toggle(isOn: enabledBinding) {
                Text("订阅号告警")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(.white.opacity(0.96))
            }
            .toggleStyle(.checkbox)

            VStack(alignment: .leading, spacing: 10) {
                // 5h 与周额度各自独立阈值 / 规则;颜色对应角标严重度(红 / 橙)。
                WindowAlertGroup(kind: .fiveHour)
                WindowAlertGroup(kind: .weekly)

                Stepper(value: cooldownBinding, in: 1...240, step: 5) {
                    Text("冷却 \(max(1, store.config.alerts.cooldownSeconds / 60)) 分钟")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(.white.opacity(0.86))
                }
                .disabled(!store.config.alerts.enabled)
            }
            .opacity(store.config.alerts.enabled ? 1 : 0.55)
        }
    }
}

// 单个窗口(5 小时 / 周额度)的告警设置:开关 + 阈值 + 规则。
private struct WindowAlertGroup: View {
    @EnvironmentObject var store: UsageStore
    let kind: WindowKind

    private var wcfg: WindowAlertConfig { store.config.alerts.config(for: kind) }
    private var alertsEnabled: Bool { store.config.alerts.enabled }

    private var enabledBinding: Binding<Bool> {
        Binding(
            get: { store.config.alerts.config(for: kind).enabled },
            set: { store.setWindowAlertEnabled(kind, enabled: $0) }
        )
    }

    private var thresholdBinding: Binding<Double> {
        Binding(
            get: { store.config.alerts.config(for: kind).threshold },
            set: { store.setWindowAlertThreshold(kind, pct: $0) }
        )
    }

    private var ruleBinding: Binding<UsageAlertRule> {
        Binding(
            get: { store.config.alerts.config(for: kind).rule },
            set: { store.setWindowAlertRule(kind, rule: $0) }
        )
    }

    private var rowEnabled: Bool { alertsEnabled && wcfg.enabled }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Toggle(isOn: enabledBinding) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(Theme.severityColor(.forWindow(kind)))
                        .frame(width: 8, height: 8)
                    Text(kind.settingsTitle)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundColor(.white.opacity(0.92))
                }
            }
            .toggleStyle(.checkbox)
            .disabled(!alertsEnabled)

            HStack {
                Text("阈值")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(.white.opacity(0.82))
                Spacer()
                Text("\(Int(wcfg.threshold.rounded()))%")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(.white.opacity(0.9))
            }
            Slider(value: thresholdBinding, in: 0...100, step: 5)
                .disabled(!rowEnabled)

            Picker("规则", selection: ruleBinding) {
                ForEach(UsageAlertRule.allCases) { rule in
                    Text(rule.title).tag(rule)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .disabled(!rowEnabled)
        }
        .opacity(rowEnabled ? 1 : 0.55)
        .padding(8)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(Color.white.opacity(0.05))
        )
    }
}

private struct ServiceDisplaySettingsRow: View {
    @EnvironmentObject var store: UsageStore
    let config: ServiceConfig
    let index: Int
    let count: Int

    private var enabledBinding: Binding<Bool> {
        Binding(
            get: {
                store.config.services.first(where: { $0.id == config.id })?.enabled ?? config.enabled
            },
            set: { store.setServiceEnabled(config.id, enabled: $0) }
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Toggle(isOn: enabledBinding) {
                    HStack(spacing: 7) {
                        Circle()
                            .fill(Theme.accessibleAccent(for: config))
                            .frame(width: 8, height: 8)
                        Text(config.title)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundColor(.white.opacity(enabledBinding.wrappedValue ? 0.96 : 0.58))
                        Text(config.category.title)
                            .font(.system(size: 9, weight: .medium))
                            .foregroundColor(.white.opacity(enabledBinding.wrappedValue ? 0.72 : 0.38))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Capsule().fill(Color.white.opacity(0.09)))
                    }
                }
                .toggleStyle(.checkbox)

                Spacer(minLength: 0)

                Button {
                    store.moveService(config.id, by: -1)
                } label: {
                    Image(systemName: "chevron.up")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundColor(.white.opacity(index == 0 ? 0.28 : 0.86))
                }
                .buttonStyle(.plain)
                .disabled(index == 0)
                .help("上移")

                Button {
                    store.moveService(config.id, by: 1)
                } label: {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundColor(.white.opacity(index == count - 1 ? 0.28 : 0.86))
                }
                .buttonStyle(.plain)
                .disabled(index == count - 1)
                .help("下移")
            }

            LazyVGrid(columns: [GridItem(.adaptive(minimum: 86), alignment: .leading)],
                      alignment: .leading, spacing: 6) {
                ForEach(DisplayContent.options(for: config)) { item in
                    Toggle(isOn: Binding(
                        get: { store.displayContentIsEnabled(item, for: config.id) },
                        set: { store.setDisplayContent(item, for: config.id, enabled: $0) }
                    )) {
                        Text(item.title)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundColor(.white.opacity(enabledBinding.wrappedValue ? 0.86 : 0.42))
                    }
                    .toggleStyle(.checkbox)
                    .disabled(!enabledBinding.wrappedValue)
                }
            }
            .padding(.leading, 18)
            .opacity(enabledBinding.wrappedValue ? 1 : 0.68)
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(Color.black.opacity(0.24))
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .stroke(Color.white.opacity(0.16), lineWidth: 1)
                )
        )
    }
}
