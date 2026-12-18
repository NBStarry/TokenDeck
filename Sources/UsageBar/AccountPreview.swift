import AppKit
import SwiftUI

// Interactive QA uses the production views with isolated, synthetic IO.
@MainActor
enum AccountPreview {
    static func run() {
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        let scenario = PreviewScenario()
        let store = UsageStore(config: scenario.initialConfig(), dependencies: scenario.dependencies())
        let controller = MenuBarController(store: store, previewHeight: 480)
        scenario.store = store
        scenario.controller = controller
        store.start()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 780, height: 720),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = "TokenDeck 隔离验收"
        window.contentView = NSHostingView(rootView: HStack(alignment: .top, spacing: 12) {
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    Text("十个模拟账号 · 480 点高度 · 不读取真实凭证")
                    Button("打开／关闭菜单栏面板") { controller.togglePopover(relativeTo: window.contentView) }
                    PreviewControls(scenario: scenario, store: store)
                }.frame(maxWidth: .infinity, alignment: .leading)
            }.frame(width: 360)
            PopoverRootView(availableHeight: 480, showsRelayPanel: false).environmentObject(store)
        }.padding(10).frame(width: 780, height: 720))
        window.center()
        window.makeKeyAndOrderFront(nil)
        app.activate(ignoringOtherApps: true)
        withExtendedLifetime((controller, window, scenario)) { app.run() }
    }
}

// 合成后端：凭证、切换、配置保存、缓存、取数和通知都只读写这里的内存值。
@MainActor
final class PreviewScenario: ObservableObject {
    enum CardKind: String, CaseIterable, Identifiable {
        case subscription = "订阅", phanthy = "Phanthy", routerKey = "OpenRouter Key", routerAccount = "OpenRouter 账户"
        var id: String { rawValue }
        var cardID: String {
            switch self {
            case .subscription: return "claude"
            case .phanthy: return "phanthy-code"
            case .routerKey, .routerAccount: return "openrouter"
            }
        }
    }

    enum DataState: String, CaseIterable, Identifiable {
        case ok = "最新", stale = "缓存", loading = "加载中", error = "失败", refreshing = "刷新中"
        var id: String { rawValue }
    }

    enum Choice: String, CaseIterable, Identifiable {
        case system = "跟随系统", on = "开", off = "关"
        var id: String { rawValue }
    }

    private struct SaveFailure: LocalizedError { var errorDescription: String? { "合成保存失败" } }

    let creds = (0..<10).map {
        CredentialStore.CodexCreds(accessToken: "preview", accountId: "preview", userId: "preview-\($0)",
                                   idToken: "preview", refreshToken: "preview")
    }
    private var saved: [String: CredentialStore.CodexCreds] = [:]
    private var cache: [String: UsageCache.Cached] = [:]
    private var failing = false
    private var delay: UInt64 = 0
    private var redirectSwitch = false
    @Published var currentIndex: Int? = 2
    @Published var kind = CardKind.subscription
    @Published var state = DataState.ok
    @Published var percent = 65.0
    @Published var nan = false
    @Published var hidden = false
    @Published var empty = false
    @Published var failSave = false
    @Published var notifications = 0
    @Published var reduceMotion = Choice.system
    @Published var dark = Choice.system
    var store: UsageStore!
    var controller: MenuBarController!

    func initialConfig() -> AppConfig {
        saved = Dictionary(uniqueKeysWithValues: creds.map { ($0.identity, $0) })
        var config = AppConfig.default
        config.alerts.enabled = false
        config.alerts.fiveHour.rule = .usageExceedsThresholdOnly
        config.codexAccounts = creds.enumerated().map { CodexAccount(id: $0.element.identity, name: "演示账号 \($0.offset + 1)") }
        config.services += [
            ServiceConfig(id: "phanthy-code", title: "Phanthy Code", accent: "#7C5CFC", category: .apiUsage, fetcher: .phanthyCode),
            ServiceConfig(id: "openrouter", title: "OpenRouter", accent: "#A78BFA", category: .apiUsage, fetcher: .openRouter),
        ]
        return config
    }

    func dependencies() -> UsageDependencies {
        var dependencies = UsageDependencies()
        dependencies.currentCredentials = { self.currentIndex.map { .ok(self.creds[$0]) } ?? .missingFile }
        dependencies.importCredentials = { _ in .missingFile }
        dependencies.savedCredentials = { self.saved[$0] }
        dependencies.saveCredentials = { self.saved[$0.identity] = $0 }
        dependencies.removeCredentials = { self.saved[$0] = nil }
        dependencies.switchCredentials = { target, _ in
            guard let index = self.creds.firstIndex(of: target) else { return }
            self.currentIndex = self.redirectSwitch ? (index + 1) % self.creds.count : index
            self.redirectSwitch = false
        }
        dependencies.saveAPIKey = { _, _ in throw SaveFailure() }
        dependencies.saveConfig = { _ in if self.failSave { throw SaveFailure() } }
        dependencies.readCache = { self.cache[$0] }
        dependencies.writeCache = { self.cache[$1] = .init(usage: $0, ts: Date()) }
        dependencies.requestNotificationAuthorization = {}
        dependencies.notify = { _, _ in self.notifications += 1 }
        dependencies.fetch = { cfg, _ in await self.fetch(cfg) }
        return dependencies
    }

    private func fetch(_ cfg: ServiceConfig) async -> FetchOutcome {
        if delay > 0 { try? await Task.sleep(nanoseconds: delay) }
        return failing ? .failure("合成失败") : outcome(cfg)
    }

    private func outcome(_ cfg: ServiceConfig) -> FetchOutcome {
        let value = nan ? Double.nan : percent
        let reset = "2026-10-23T00:00:00Z"
        switch cfg.fetcher {
        case .phanthyCode:
            return .success(Usage(apiInfo: APIInfo(balances: nil, isAvailable: nil, models: nil, quotas: [
                EnvironmentQuota(id: "cloud_desktop", name: "云桌面／服务器", used: value, remaining: 100 - value, total: 100, resetsAt: reset),
                EnvironmentQuota(id: "non_cloud", name: "非云端", used: 10, remaining: 90, total: 100, resetsAt: reset)])))
        case .openRouter:
            let account = kind == .routerAccount
            return .success(Usage(apiInfo: APIInfo(balances: nil, isAvailable: nil, models: nil,
                openRouter: OpenRouterInfo(scope: account ? .account : .key, used: 999,
                                           remaining: account ? value : 100 - value, limit: account ? nil : 100,
                                           reset: account ? nil : "monthly"))))
        case .newAPI:
            return .success(Usage(balance: BalanceInfo(balance: 42, used: 12, currency: "$", requestCount: 100,
                models: (0..<20).map { ModelEntry(name: "演示模型 \($0)", vendor: "演示") })))
        default:
            return .success(Usage(plan: "Plus", windows: [
                UsageWindow(label: "5 小时", pct: value, resetAt: Date().addingTimeInterval(3600)),
                UsageWindow(label: "周", pct: 35, resetAt: Date().addingTimeInterval(86400))]))
        }
    }

    private var first: ServiceRuntime? { store.states.first }
    private func serviceID(_ runtime: ServiceRuntime) -> String {
        runtime.config.fetcher == .codexWham ? "codex" : runtime.id
    }

    func refresh() { Task { await store.refresh() } }

    func selectKind(_ next: CardKind) {
        kind = next
        if let first, first.id != next.cardID { store.moveCard(next.cardID, to: first.id) }
        refresh()
    }

    func applyState(_ next: DataState) {
        state = next
        guard let first else { return }
        failing = next == .stale || next == .error
        delay = next == .loading || next == .refreshing ? 6_000_000_000 : 0
        switch next {
        case .stale:
            if case .success(let usage) = outcome(first.config) {
                cache[first.id] = .init(usage: usage, ts: Date().addingTimeInterval(-600))
            }
        case .error, .loading: cache[first.id] = nil
        case .ok, .refreshing: break
        }
        guard next == .loading else { return refresh() }
        // 停用再启用让首卡在无缓存时回到加载中，并由 setServiceEnabled 触发刷新。
        store.setServiceEnabled(serviceID(first), enabled: false)
        store.setServiceEnabled(serviceID(first), enabled: true)
    }

    func setHidden(_ value: Bool) {
        hidden = value
        guard let first else { return }
        for item in [DisplayContent.fiveHour, .weekly, .balance, .used] {
            store.setDisplayContent(item, for: serviceID(first), enabled: !value)
        }
    }

    func setEmpty(_ value: Bool) {
        empty = value
        for service in store.config.services { store.setServiceEnabled(service.id, enabled: !value) }
    }

    func externalSwitch() {
        currentIndex = ((currentIndex ?? -1) + 1) % creds.count
        store.synchronizeCurrentAccount()
        refresh()
    }

    func appSwitch(redirect: Bool) {
        let target = ((currentIndex ?? -1) + 1) % creds.count
        Task {
            redirectSwitch = redirect
            await store.switchCLIAccount(creds[target].identity)
            redirectSwitch = false
        }
    }

    func unreadable() {
        currentIndex = nil
        store.synchronizeCurrentAccount()
    }

    func applyOverrides() {
        let appearance: NSAppearance? = switch dark {
        case .system: nil
        case .on: NSAppearance(named: .darkAqua)
        case .off: NSAppearance(named: .aqua)
        }
        controller.setPreviewOverrides(reduceMotion: reduceMotion == .system ? nil : reduceMotion == .on,
                                       appearance: appearance)
    }
}

private struct PreviewControls: View {
    @ObservedObject var scenario: PreviewScenario
    @ObservedObject var store: UsageStore

    var body: some View {
        let first = store.states.first
        let indicator = MenuBarQuotaIndicator.project(
            first: first, refreshingServiceIDs: store.refreshingServiceIDs,
            alert: .init(cardID: store.activeAlertCardID, count: store.activeAlertCount, severity: store.highestActiveSeverity))
        VStack(alignment: .leading, spacing: 8) {
            Text("禁止操作：添加账号、重新登录、导入、钥匙串授权、API Key 配置。右侧面板中这些入口未隔离。")
                .foregroundColor(.red).fixedSize(horizontal: false, vertical: true)
            Picker("首卡类型", selection: Binding(get: { scenario.kind }, set: { scenario.selectKind($0) })) {
                ForEach(PreviewScenario.CardKind.allCases) { Text($0.rawValue).tag($0) }
            }
            Picker("首卡状态", selection: Binding(get: { scenario.state }, set: { scenario.applyState($0) })) {
                ForEach(PreviewScenario.DataState.allCases) { Text($0.rawValue).tag($0) }
            }
            Text("加载中／刷新中：合成取数延迟 6 秒；缓存／失败：全部合成取数失败。").font(.caption)
            HStack {
                Text("已用 \(Int(scenario.percent))%")
                Slider(value: $scenario.percent, in: -20...150, step: 1) { editing in
                    if !editing { scenario.refresh() }
                }
            }
            Toggle("首项数值为 NaN", isOn: Binding(get: { scenario.nan }, set: { scenario.nan = $0; scenario.refresh() }))
            Toggle("隐藏首卡全部额度", isOn: Binding(get: { scenario.hidden }, set: { scenario.setHidden($0) }))
            Toggle("空列表（停用全部渠道）", isOn: Binding(get: { scenario.empty }, set: { scenario.setEmpty($0) }))
            Toggle("用量告警", isOn: Binding(get: { store.config.alerts.enabled }, set: { store.setAlertsEnabled($0) }))
            ForEach([WindowKind.fiveHour, .weekly]) { kind in
                HStack {
                    Text("\(kind.settingsTitle)阈值 \(Int(store.config.alerts.config(for: kind).threshold))%")
                    Slider(value: Binding(get: { store.config.alerts.config(for: kind).threshold },
                                          set: { store.setWindowAlertThreshold(kind, pct: $0) }), in: 0...100, step: 5)
                }
            }
            Toggle("配置保存失败", isOn: $scenario.failSave)
            HStack {
                Button("应用外 A→B") { scenario.externalSwitch() }
                Button("应用内切换") { scenario.appSwitch(redirect: false) }
            }
            HStack {
                Button("切换但回读第三账号") { scenario.appSwitch(redirect: true) }
                Button("凭证不可读") { scenario.unreadable() }
            }
            Picker("减少动态效果", selection: Binding(get: { scenario.reduceMotion },
                                                set: { scenario.reduceMotion = $0; scenario.applyOverrides() })) {
                ForEach(PreviewScenario.Choice.allCases) { Text($0.rawValue).tag($0) }
            }
            Picker("深色外观", selection: Binding(get: { scenario.dark },
                                              set: { scenario.dark = $0; scenario.applyOverrides() })) {
                ForEach(PreviewScenario.Choice.allCases) { Text($0.rawValue).tag($0) }
            }
            Text("合成通知 \(scenario.notifications) 次（未发送系统通知）")
            Text("当前账号：" + (scenario.currentIndex.map { "演示账号 \($0 + 1)" } ?? "不可读"))
            ForEach([store.accountNotice, store.accountError, store.configSaveError].compactMap { $0 }, id: \.self) {
                Text($0).foregroundColor(.orange).fixedSize(horizontal: false, vertical: true)
            }
            Text(indicator.tooltip).font(.system(size: 10, design: .monospaced))
                .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
        }
        .pickerStyle(.menu)
        .font(.system(size: 11))
    }
}
