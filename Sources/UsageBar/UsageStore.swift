import Foundation
import Combine

@MainActor
final class UsageStore: ObservableObject {
    @Published private(set) var states: [ServiceRuntime]
    @Published private(set) var lastUpdated: Date?
    @Published private(set) var isRefreshing = false
    @Published private(set) var refreshingServiceIDs: Set<String> = []
    @Published private(set) var config: AppConfig
    @Published private(set) var configSaveError: String?
    @Published private(set) var activeAlertCount = 0
    @Published private(set) var activeAlertSummary: String?
    @Published private(set) var highestActiveSeverity: AlertSeverity?
    @Published private(set) var routingSnapshot: QuotaRoutingSnapshot?
    // 告警计数所属的首卡；订阅方据此丢弃 willSet 期间与 states 不一致的中间值。
    @Published private(set) var activeAlertCardID: String?

    private var timer: Timer?
    private(set) var refreshTimerResetCount = 0
    private var lastAlertAtByKey: [String: Date] = [:]
    // service id → (告警 key → 严重度)
    private var activeAlertsByService: [String: [String: AlertSeverity]] = [:]

    @Published private(set) var currentAccountID: String?
    @Published private(set) var accountError: String?
    @Published private(set) var accountNotice: String?
    private var currentCredentials: CredentialStore.CodexCreds?
    private var identityTimer: Timer?
    private var antigravityWatchTimer: Timer?
    private let dependencies: UsageDependencies
    private let usesDefaultDependencies: Bool
    private let antigravitySnapshotURL: URL?
    private let routingStatusURL: URL?
    private let asyncSavedCredentials: (@Sendable (String) async -> CredentialStore.CodexCreds?)?
    private let codexAuthFingerprintProvider: (() -> FileFingerprint)?
    private let now: @Sendable () -> Date
    private var lastCodexAuthFingerprint: FileFingerprint?
    private var lastAntigravityFingerprint: FileFingerprint?
    private var lastNetworkRefreshAt: Date?
    private var previousRoutingState: QuotaRouter.PreviousState?
    private var generations: [String: UUID] = [:]
    private var refreshAgain = false
    @Published private(set) var isSwitchingAccount = false
    @Published private(set) var isAuthorizingKeychain = false
    @Published private(set) var keychainNotice: String?

    func authorizeKeychain() async {
        guard !isAuthorizingKeychain else { return }
        isAuthorizingKeychain = true
        keychainNotice = nil
        let notice = await KeychainAuthorization.request()
        isAuthorizingKeychain = false
        keychainNotice = notice
        await refresh()
    }

    func needsCLILogin(_ id: String) -> Bool {
        dependencies.savedCredentials(id)?.canLoginToCLI != true
    }

    /// 判断给定 serviceID 是否是本机已存且非当前的 Codex 账号（供分流卡一键切号按钮判断）。
    func canSwitchAccount(_ serviceID: String) -> Bool {
        serviceID != currentAccountID && config.codexAccounts.contains(where: { $0.id == serviceID })
    }

    @discardableResult
    func switchCLIAccount(_ id: String) -> Bool {
        guard !isSwitchingAccount, config.codexAccounts.contains(where: { $0.id == id }) else { return false }
        accountNotice = nil
        accountError = nil
        guard let creds = dependencies.savedCredentials(id), creds.canLoginToCLI else {
            accountError = "请先重新登录该账号以补齐 CLI 登录信息"
            return false
        }
        isSwitchingAccount = true
        defer { isSwitchingAccount = false }
        do {
            try dependencies.switchCredentials(creds)
            synchronizeCurrentAccount()
            guard currentAccountID == id else { throw CodexAccountSwitcher.SwitchError.changed }
            let orderNotice = accountNotice
            accountNotice = "已切换。请新开或重新打开 Codex CLI 会话使用该账号。" + (orderNotice.map { " " + $0 } ?? "")
            recomputeRouting(persist: true)
            Task { await refresh() }
            return true
        } catch {
            synchronizeCurrentAccount()
            recomputeRouting(persist: true)
            accountError = error.localizedDescription
            return false
        }
    }

    init(
        config: AppConfig,
        dependencies: UsageDependencies? = nil,
        antigravitySnapshotURL: URL? = nil,
        routingStatusURL: URL? = nil,
        asyncSavedCredentials: (@Sendable (String) async -> CredentialStore.CodexCreds?)? = nil,
        codexAuthFingerprint: (() -> FileFingerprint)? = nil,
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        let isRunningTests = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
        let hasCustomDependencies = (dependencies != nil)

        self.config = config
        self.dependencies = dependencies ?? UsageDependencies()
        self.usesDefaultDependencies = !hasCustomDependencies
        self.antigravitySnapshotURL = antigravitySnapshotURL
            ?? ((!hasCustomDependencies && !isRunningTests) ? AntigravityQuotaFetcher.defaultSnapshotURL : nil)
        self.routingStatusURL = routingStatusURL
            ?? ((!hasCustomDependencies && !isRunningTests) ? QuotaRouter.defaultStatusURL : nil)
        self.asyncSavedCredentials = asyncSavedCredentials
            ?? (!hasCustomDependencies ? { @Sendable id in
                await Task.detached(priority: .userInitiated) {
                    CredentialStore.savedCodexCredentials(id)
                }.value
            } : nil)
        self.codexAuthFingerprintProvider = codexAuthFingerprint
            ?? (!hasCustomDependencies ? { CredentialStore.codexAuthFingerprint() } : nil)
        self.now = now
        self.states = []

        // 重启恢复既有 routing-status.json 滞回基态（不覆写尚未刷新完的旧快照）。
        if let statusURL = self.routingStatusURL,
           let persisted = QuotaRouter.loadPersisted(from: statusURL) {
            self.previousRoutingState = QuotaRouter.PreviousState(snapshot: persisted)
            self.routingSnapshot = persisted
        }

        if let agURL = self.antigravitySnapshotURL {
            self.lastAntigravityFingerprint = FileFingerprint.measure(at: agURL)
        }
        if let fpProvider = self.codexAuthFingerprintProvider {
            self.lastCodexAuthFingerprint = fpProvider()
        }

        synchronizeCurrentAccount()
        rebuildStates()
        self.config = configWithCardOrder(config.cardOrder)
        refreshActiveAlertsFromCurrentStates()
        recomputeRouting(persist: false)
    }

    @discardableResult
    func synchronizeCurrentAccount() -> Bool {
        if let fpProvider = codexAuthFingerprintProvider {
            lastCodexAuthFingerprint = fpProvider()
        }
        let next: CredentialStore.CodexCreds?
        if case .ok(let creds) = dependencies.currentCredentials() { next = creds } else { next = nil }
        guard next != currentCredentials else { return false }
        let previous = currentAccountID
        currentCredentials = next
        currentAccountID = next?.identity
        for id in [previous, currentAccountID].compactMap({ $0 }) { generations[id] = UUID() }
        rebuildStates()
        refreshActiveAlertsFromCurrentStates()
        // Only a confirmed A→B identity change reorders; token renewal and unreadable credentials never do.
        if let previous, let current = currentAccountID, previous != current {
            promoteCurrentAccountCard(current)
        }
        recomputeRouting(persist: true)
        return true
    }

    private func promoteCurrentAccountCard(_ id: String) {
        guard states.contains(where: { $0.id == id }) else {
            accountNotice = "当前账号卡未展示：Codex 渠道已停用，未自动启用。"
            return
        }
        guard states.first?.id != id || !config.cardOrder.contains(id) else { return }
        var seen = Set<String>()
        var order = (config.cardOrder + states.map(\.id)).filter { seen.insert($0).inserted }
        order.removeAll { $0 == id }
        order.insert(id, at: 0)
        if !applyConfig(configWithCardOrder(order)) {
            accountNotice = "已切换为 \(accountName(id))，但卡片顺序未保存。"
        }
    }

    /// 5s 身份轮询快路径：先 stat() 校验 ~/.codex/auth.json 的 mtime/size/inode，未变化时直接跳过读盘与 JWT 解码。
    @discardableResult
    func pollCurrentAccountIfChanged() -> Bool {
        if let fpProvider = codexAuthFingerprintProvider {
            let currentFP = fpProvider()
            if currentFP == lastCodexAuthFingerprint {
                return false
            }
            lastCodexAuthFingerprint = currentFP
        }
        return synchronizeCurrentAccount()
    }

    func addCurrentAccount() {
        accountNotice = nil
        synchronizeCurrentAccount()
        guard let creds = currentCredentials else {
            accountError = "未找到可识别的 Codex 登录，请先登录订阅账号"
            return
        }
        saveAccount(creds)
    }

    func importAccount(from url: URL) {
        accountNotice = nil
        accountError = nil
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        switch dependencies.importCredentials(url) {
        case .ok(let creds): saveAccount(creds)
        case .missingFile: accountError = "所选目录未找到 auth.json，请先在该目录完成 Codex 登录"
        case .parseError: accountError = "无法读取登录文件，请选择 Codex 登录目录或有效的 auth.json"
        case .incomplete: accountError = "登录文件缺少订阅账号身份，请使用 ChatGPT 账号登录后重试"
        }
    }

    @discardableResult
    func saveAccount(_ creds: CredentialStore.CodexCreds, expectedID: String? = nil) -> Bool {
        accountNotice = nil
        if let expectedID, expectedID != creds.identity {
            accountError = "登录的账号不匹配，请选择原账号重新登录"
            return false
        }
        accountError = nil
        let previous = dependencies.savedCredentials(creds.identity)
        do {
            try dependencies.saveCredentials(creds)
            var next = config
            if !next.codexAccounts.contains(where: { $0.id == creds.identity }) {
                next.codexAccounts.append(CodexAccount(id: creds.identity, name: creds.displayName))
            }
            if let index = next.codexAccounts.firstIndex(where: { $0.id == creds.identity }) {
                next.codexAccounts[index].name = creds.displayName
            }
            guard applyConfig(next) else {
                if let previous { try dependencies.saveCredentials(previous) }
                else { try dependencies.removeCredentials(creds.identity) }
                accountError = configSaveError
                return false
            }
            generations[creds.identity] = UUID()
            accountError = nil
            accountNotice = "账号已添加／更新"
            Task { await refresh() }
            return true
        } catch { accountError = error.localizedDescription; return false }
    }

    func accountName(_ id: String) -> String {
        if id == currentAccountID, let currentCredentials { return currentCredentials.displayName }
        if let name = config.codexAccounts.first(where: { $0.id == id })?.name, !name.isEmpty { return name }
        return "Codex 账号 " + id.suffix(6)
    }

    func removeAccount(_ id: String) {
        accountNotice = nil
        guard config.codexAccounts.contains(where: { $0.id == id }) else { return }
        var next = config
        next.codexAccounts.removeAll { $0.id == id }
        next.cardOrder.removeAll { $0 == id }
        do {
            // Persist first: a failed config write must never erase the saved login.
            try dependencies.saveConfig(next)
        } catch {
            accountError = error.localizedDescription
            return
        }
        do {
            try dependencies.removeCredentials(id)
            accountError = nil
            accountNotice = "账号已移除"
        } catch {
            accountError = "账号已移除，但钥匙串旧副本清理失败（\(error.localizedDescription)）"
        }
        config = next
        configSaveError = nil
        generations[id] = UUID()
        rebuildStates()
        config = configWithCardOrder(config.cardOrder)
        refreshActiveAlertsFromCurrentStates()
        recomputeRouting(persist: true)
    }

    func start() {
        if config.alerts.enabled { dependencies.requestNotificationAuthorization() }
        Task { await refresh() }
        scheduleTimer()

        let idTimer = Timer(timeInterval: 5, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.pollCurrentAccountIfChanged() else { return }
                await self.refresh()
            }
        }
        idTimer.tolerance = 1.0
        RunLoop.main.add(idTimer, forMode: .common)
        identityTimer = idTimer

        // 轻量 30s stat() 监听 quota-snapshots.json mtime 变化，零网络秒刷本地 Antigravity 与 SSOT。
        let agTimer = Timer(timeInterval: 30, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.checkAntigravitySnapshotChange()
            }
        }
        agTimer.tolerance = 5.0
        RunLoop.main.add(agTimer, forMode: .common)
        antigravityWatchTimer = agTimer
    }

    func setShowRoutingCard(_ show: Bool) {
        guard config.display.showRoutingCard != show else { return }
        var next = config
        next.display.showRoutingCard = show
        applyConfig(next)
    }

    func setRoutingCardCollapsed(_ collapsed: Bool) {
        guard config.routingCardCollapsed != collapsed else { return }
        var next = config
        next.routingCardCollapsed = collapsed
        applyConfig(next)
    }

    func setServiceEnabled(_ id: String, enabled: Bool) {
        var next = config
        guard let idx = next.services.firstIndex(where: { $0.id == id }) else { return }
        next.services[idx].enabled = enabled
        guard applyConfig(next) else { return }
        if enabled {
            config = configWithCardOrder(config.cardOrder)
            Task { await refresh() }
        }
    }

    func moveService(_ id: String, by delta: Int) {
        var next = config
        guard let idx = next.services.firstIndex(where: { $0.id == id }) else { return }
        let newIndex = max(0, min(next.services.count - 1, idx + delta))
        guard newIndex != idx else { return }
        let item = next.services.remove(at: idx)
        next.services.insert(item, at: newIndex)

        // 已停用的 Codex 没有可见卡片，仍按原卡序保留账号；未排序的账号按当前账号优先补齐。
        let accounts = [currentAccountID].compactMap { $0 } + config.codexAccounts.map(\.id)
        var remaining = Set(accounts)
        let codexIDs = (config.cardOrder + accounts).filter { remaining.remove($0) != nil }
        next.cardOrder = next.services.flatMap { service in
            guard service.fetcher == .codexWham else { return [service.id] }
            return codexIDs.isEmpty ? ["codex-unavailable"] : codexIDs
        }
        applyConfig(next)
    }

    private func configWithCardOrder(_ order: [String]) -> AppConfig {
        var next = config
        next.cardOrder = order
        // 只按实际可见卡片的首次出现给渠道排序；旧配置可能缺卡或含已删除的账号。
        var channel: [String: String] = [:]
        for card in states {
            channel[card.id] = card.config.fetcher == .codexWham ? "codex" : card.id
        }
        var rank: [String: Int] = [:]
        for cardID in order + states.map(\.id) {
            if let id = channel[cardID], rank[id] == nil { rank[id] = rank.count }
        }
        let slots = config.services.indices.filter { config.services[$0].enabled }
        let sorted = slots.map { config.services[$0] }.sorted {
            rank[$0.id, default: .max] < rank[$1.id, default: .max]
        }
        for (slot, service) in zip(slots, sorted) { next.services[slot] = service }
        return next
    }

    func moveCard(_ id: String, to targetID: String) {
        let visible = states.map(\.id)
        guard let source = visible.firstIndex(of: id),
              let target = visible.firstIndex(of: targetID), source != target else { return }
        var seen = Set<String>()
        var order = (config.cardOrder + visible).filter { seen.insert($0).inserted }
        order.removeAll { $0 == id }
        guard let destination = order.firstIndex(of: targetID) else { return }
        order.insert(id, at: destination + (source < target ? 1 : 0))
        applyConfig(configWithCardOrder(order))
    }

    func moveCard(_ id: String, by delta: Int) {
        guard let source = states.firstIndex(where: { $0.id == id }),
              states.indices.contains(source + delta) else { return }
        moveCard(id, to: states[source + delta].id)
    }

    func setDisplayContent(_ item: DisplayContent, for id: String, enabled: Bool) {
        var next = config
        guard let idx = next.services.firstIndex(where: { $0.id == id }) else { return }
        next.services[idx].display.set(item, enabled: enabled)
        applyConfig(next)
    }

    func displayContentIsEnabled(_ item: DisplayContent, for id: String) -> Bool {
        config.services.first(where: { $0.id == id })?.display.isEnabled(item) ?? true
    }

    func setAlertsEnabled(_ enabled: Bool) {
        var next = config
        next.alerts.enabled = enabled
        guard applyConfig(next) else { return }
        if !enabled { clearActiveAlerts() }
        if enabled {
            dependencies.requestNotificationAuthorization()
            refreshActiveAlertsFromCurrentStates()
        }
    }

    func setWindowAlertEnabled(_ kind: WindowKind, enabled: Bool) {
        var next = config
        var wcfg = next.alerts.config(for: kind)
        wcfg.enabled = enabled
        next.alerts.setConfig(wcfg, for: kind)
        applyConfig(next)
        refreshActiveAlertsFromCurrentStates()
    }

    func setWindowAlertThreshold(_ kind: WindowKind, pct: Double) {
        var next = config
        var wcfg = next.alerts.config(for: kind)
        wcfg.threshold = min(100, max(0, pct))
        next.alerts.setConfig(wcfg, for: kind)
        applyConfig(next)
        refreshActiveAlertsFromCurrentStates()
    }

    func setWindowAlertRule(_ kind: WindowKind, rule: UsageAlertRule) {
        var next = config
        var wcfg = next.alerts.config(for: kind)
        wcfg.rule = rule
        next.alerts.setConfig(wcfg, for: kind)
        applyConfig(next)
        refreshActiveAlertsFromCurrentStates()
    }

    func setAlertCooldownMinutes(_ minutes: Int) {
        var next = config
        next.alerts.cooldownSeconds = max(60, minutes * 60)
        applyConfig(next)
    }

    func setRefreshSeconds(_ seconds: Int) {
        var next = config
        next.refreshSeconds = max(60, seconds)
        applyConfig(next)
    }

    private func scheduleTimer() {
        timer?.invalidate()
        let interval = TimeInterval(max(60, config.refreshSeconds))
        let t = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor in await self.refresh() }
        }
        t.tolerance = min(30, interval * 0.1)
        RunLoop.main.add(t, forMode: .common)
        timer = t
        refreshTimerResetCount += 1
    }

    @discardableResult
    private func applyConfig(_ next: AppConfig) -> Bool {
        do {
            try dependencies.saveConfig(next)
            let refreshIntervalChanged = config.refreshSeconds != next.refreshSeconds
            config = next
            rebuildStates()
            refreshActiveAlertsFromCurrentStates()
            if timer != nil && refreshIntervalChanged {
                scheduleTimer()
            }
            configSaveError = nil
            return true
        } catch {
            configSaveError = "配置保存失败:\(error.localizedDescription)"
            return false
        }
    }

    private func rebuildStates() {
        var existing: [String: ServiceStatus] = [:]
        for rt in states { existing[rt.id] = rt.status }
        var configs: [ServiceConfig] = []
        for cfg in config.services where cfg.enabled {
            guard cfg.fetcher == .codexWham else { configs.append(cfg); continue }
            // Codex is a channel template; account cards have identity-specific IDs.
            guard !configs.contains(where: { $0.fetcher == .codexWham }) else { continue }
            var accounts = config.codexAccounts
            if let id = currentAccountID, !accounts.contains(where: { $0.id == id }) {
                accounts.append(CodexAccount(id: id, name: accountName(id)))
            }
            if accounts.isEmpty {
                configs.append(ServiceConfig(id: "codex-unavailable", title: "Codex", accent: cfg.accent,
                                             category: .subscription, fetcher: .codexWham, display: cfg.display))
            }
            let names = Dictionary(uniqueKeysWithValues: Set(accounts.map(\.id)).map { ($0, accountName($0)) })
            var seen = Set<String>()
            for account in accounts where seen.insert(account.id).inserted {
                let name = names[account.id]!
                let duplicate = names.values.filter { $0 == name }.count > 1
                let suffix = duplicate ? " · " + account.id.suffix(6) : ""
                let unsaved = config.codexAccounts.contains { $0.id == account.id } ? "" : "（未保存）"
                configs.append(ServiceConfig(id: account.id, title: "Codex · " + name + suffix + unsaved, accent: cfg.accent,
                                             category: .subscription, fetcher: .codexWham, display: cfg.display))
            }
        }
        if let index = configs.firstIndex(where: { $0.id == currentAccountID }) {
            configs.insert(configs.remove(at: index), at: 0)
        }
        if !config.cardOrder.isEmpty {
            var remaining = Dictionary(configs.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            let ordered = config.cardOrder.compactMap { remaining.removeValue(forKey: $0) }
            configs = ordered + configs.filter { remaining[$0.id] != nil }
        }
        let ids = Set(configs.map(\.id))
        generations = generations.filter { ids.contains($0.key) }
        states = configs.map { cfg in
            if generations[cfg.id] == nil { generations[cfg.id] = UUID() }
            let status: ServiceStatus
            if let old = existing[cfg.id] { status = old }
            else if let cached = dependencies.readCache(cfg.id) {
                status = .stale(cached.usage, cachedAt: cached.ts, error: "加载中…")
            } else { status = .loading }
            return ServiceRuntime(config: cfg, status: status, isCurrentAccount: cfg.id == currentAccountID)
        }
        activeAlertsByService = activeAlertsByService.filter { ids.contains($0.key) }
        publishActiveAlerts()
    }

    func canRefreshService(_ id: String) -> Bool {
        !isRefreshing && !refreshingServiceIDs.contains(id) && refreshingServiceIDs.count < 4
            && states.contains { $0.id == id }
    }

    func refreshService(_ id: String) async {
        synchronizeCurrentAccount()
        guard canRefreshService(id), let runtime = states.first(where: { $0.id == id }),
              let generation = generations[id] else { return }
        refreshingServiceIDs.insert(id)
        defer {
            refreshingServiceIDs.remove(id)
            if refreshingServiceIDs.isEmpty && refreshAgain {
                Task { await refresh() }
            }
        }
        let credentials: CredentialStore.CodexCreds?
        if runtime.config.fetcher == .codexWham {
            if id == currentAccountID {
                credentials = currentCredentials
            } else if let bgLoader = asyncSavedCredentials {
                credentials = await bgLoader(id)
            } else {
                credentials = dependencies.savedCredentials(id)
            }
        } else {
            credentials = nil
        }
        let outcome = await executeFetch(config: runtime.config, credentials: credentials)
        if synchronizeCurrentAccount() { refreshAgain = true }
        guard generations[id] == generation else { return }
        apply(outcome, to: id)
        lastUpdated = now()
        recomputeRouting(persist: true)
    }

    @discardableResult
    func configureOpenRouter(_ key: String) -> Bool {
        var next = config
        do {
            try ProviderAPIImport.apply(["openrouter": key], config: &next, saveKey: dependencies.saveAPIKey)
            guard applyConfig(next) else { return false }
            generations["openrouter"] = UUID()
            if isRefreshing || !refreshingServiceIDs.isEmpty {
                refreshAgain = true
            } else {
                Task { await refreshService("openrouter") }
            }
            return true
        } catch {
            configSaveError = "OpenRouter 保存失败，请检查 Key 或钥匙串权限后重试"
            return false
        }
    }

    /// 弹窗打开时的轻量刷新：
    /// - 总是零网络秒刷本地 Antigravity 快照并更新路由状态；
    /// - 在 20s 冷却期内且无错误/无切号时跳过网络全刷。
    func refreshOnPopoverOpen(accountChanged: Bool = false, cooldownSeconds: TimeInterval = 20) async {
        refreshLocalAntigravity(force: true)
        if shouldPerformNetworkRefreshOnPopoverOpen(accountChanged: accountChanged, cooldownSeconds: cooldownSeconds) {
            await refresh()
        }
    }

    func shouldPerformNetworkRefreshOnPopoverOpen(accountChanged: Bool, cooldownSeconds: TimeInterval = 20) -> Bool {
        if accountChanged { return true }
        guard let lastNetworkRefreshAt else { return true }
        if now().timeIntervalSince(lastNetworkRefreshAt) >= cooldownSeconds { return true }
        return states.contains { rt in
            guard rt.config.fetcher != .antigravityLocal else { return false }
            switch rt.status {
            case .error, .loading:
                return true
            case .stale(_, _, let err):
                return err != "加载中…"
            case .ok:
                return false
            }
        }
    }

    /// 轻量 stat() 检查 quota-snapshots.json mtime 变化；仅变化时重刷本地 Antigravity 与 SSOT。
    @discardableResult
    func checkAntigravitySnapshotChange() -> Bool {
        guard let url = antigravitySnapshotURL else { return false }
        let fp = FileFingerprint.measure(at: url)
        guard fp != lastAntigravityFingerprint else { return false }
        lastAntigravityFingerprint = fp
        refreshLocalAntigravity(force: true)
        return true
    }

    /// 零网络秒刷本地 Antigravity 卡片并重算 SSOT。
    func refreshLocalAntigravity(force: Bool = false) {
        guard let url = antigravitySnapshotURL else { return }
        let fp = FileFingerprint.measure(at: url)
        if !force && fp == lastAntigravityFingerprint { return }
        lastAntigravityFingerprint = fp

        let clock = now
        var touchedCard = false
        for rt in states where rt.config.fetcher == .antigravityLocal {
            let outcome = AntigravityQuotaFetcher(serviceID: rt.id, snapshotURL: url, now: clock).fetchSync()
            apply(outcome, to: rt.id)
            touchedCard = true
        }
        if touchedCard {
            lastUpdated = now()
        }
        recomputeRouting(persist: true)
    }

    func refresh() async {
        synchronizeCurrentAccount()
        guard !isRefreshing, refreshingServiceIDs.isEmpty else { refreshAgain = true; return }
        isRefreshing = true
        defer { isRefreshing = false }
        repeat {
            refreshAgain = false
            let fetch = dependencies.fetch
            let bgLoader = asyncSavedCredentials
            let agURL = antigravitySnapshotURL
            let useDirectAG = usesDefaultDependencies
            let clock = now

            let jobs = states.map { rt -> (ServiceConfig, CredentialStore.CodexCreds?, Bool, UUID) in
                if rt.config.fetcher == .codexWham {
                    if rt.id == currentAccountID {
                        return (rt.config, currentCredentials, false, generations[rt.id]!)
                    }
                    if bgLoader != nil {
                        return (rt.config, nil, true, generations[rt.id]!)
                    }
                    return (rt.config, dependencies.savedCredentials(rt.id), false, generations[rt.id]!)
                }
                return (rt.config, nil, false, generations[rt.id]!)
            }
            refreshingServiceIDs = Set(jobs.map { $0.0.id })
            await withTaskGroup(of: (String, UUID, FetchOutcome).self) { group in
                var iterator = jobs.makeIterator()
                func enqueue() {
                    guard let (cfg, preloadedCreds, needsBgCreds, generation) = iterator.next() else { return }
                    group.addTask {
                        let creds: CredentialStore.CodexCreds?
                        if needsBgCreds, let bgLoader {
                            creds = await bgLoader(cfg.id)
                        } else {
                            creds = preloadedCreds
                        }
                        let outcome: FetchOutcome
                        if cfg.fetcher == .antigravityLocal, let agURL, useDirectAG {
                            outcome = await AntigravityQuotaFetcher(serviceID: cfg.id, snapshotURL: agURL, now: clock).fetch()
                        } else {
                            outcome = await fetch(cfg, creds)
                        }
                        return (cfg.id, generation, outcome)
                    }
                }
                for _ in 0..<min(4, jobs.count) { enqueue() }
                for await (id, generation, outcome) in group {
                    refreshingServiceIDs.remove(id)
                    if synchronizeCurrentAccount() { refreshAgain = true }
                    if generations[id] == generation { apply(outcome, to: id) }
                    enqueue()
                }
            }
            if let agURL {
                lastAntigravityFingerprint = FileFingerprint.measure(at: agURL)
            }
            let finishedAt = now()
            lastUpdated = finishedAt
            lastNetworkRefreshAt = finishedAt
            recomputeRouting(persist: true)
        } while refreshAgain
    }

    private func executeFetch(config: ServiceConfig, credentials: CredentialStore.CodexCreds?) async -> FetchOutcome {
        if config.fetcher == .antigravityLocal, let agURL = antigravitySnapshotURL, usesDefaultDependencies {
            return await AntigravityQuotaFetcher(serviceID: config.id, snapshotURL: agURL, now: now).fetch()
        }
        return await dependencies.fetch(config, credentials)
    }

    private func apply(_ outcome: FetchOutcome, to id: String) {
        guard let idx = states.firstIndex(where: { $0.id == id }) else { return }
        switch outcome {
        case .success(let usage):
            if let staleMsg = usage.staleMessage {
                dependencies.writeCache(usage, id)
                states[idx].status = .stale(usage, cachedAt: usage.observedAt, error: staleMsg)
                updateAlerts(for: states[idx].config, usage: usage,
                             observedAt: usage.observedAt, isStale: true, sendNotifications: false)
            } else {
                dependencies.writeCache(usage, id)
                let timestamp = usage.observedAt ?? now()
                states[idx].status = .ok(usage, fetchedAt: timestamp)
                if usage.neutralNotice == nil {
                    updateAlerts(for: states[idx].config, usage: usage,
                                 observedAt: usage.observedAt ?? timestamp, isStale: false,
                                 sendNotifications: states.first?.id == id)
                } else {
                    activeAlertsByService[id] = [:]
                    publishActiveAlerts()
                }
            }
        case .failure(let msg):
            if let cached = dependencies.readCache(id) {
                states[idx].status = .stale(cached.usage, cachedAt: cached.ts, error: msg)
            } else {
                states[idx].status = .error(msg)
            }
            refreshActiveAlertsFromCurrentStates()
        }
    }

    /// 重算三池路由 SSOT 快照，并按需原子落盘到 ~/.cache/usage-dashboard/routing-status.json。
    /// 即使 UI 隐藏 Antigravity 卡片，仍直接只读 quota-snapshots.json 计算 SSOT。
    func recomputeRouting(persist: Bool = true) {
        let currentNow = now()
        let agInput = resolveAntigravityInput(now: currentNow)
        let codexInputs = QuotaRouter.extractCodexInputs(from: states, now: currentNow)

        let snapshot = QuotaRouter.evaluate(
            antigravity: agInput,
            codexAccounts: codexInputs,
            currentAccountID: currentAccountID,
            previous: previousRoutingState,
            now: currentNow
        )

        // 启动初期尚未有任何可用数据时，保留磁盘恢复的既有快照与滞回基态，不覆写为全 UNKNOWN。
        if !persist && !snapshot.hasAnyAvailablePool && routingSnapshot != nil {
            return
        }

        if snapshot.hasAnyAvailablePool {
            previousRoutingState = QuotaRouter.PreviousState(snapshot: snapshot)
        }
        routingSnapshot = snapshot

        if persist, let url = routingStatusURL {
            try? QuotaRouter.persist(snapshot, to: url)
        }
    }

    private func resolveAntigravityInput(now: Date) -> QuotaRouter.AntigravityInput? {
        // 优先直接只读本地 quota-snapshots.json：即使 UI 隐藏了 Antigravity 卡，SSOT 依然完整准确。
        if let url = antigravitySnapshotURL,
           case .loaded(let local) = AntigravityQuotaFetcher.loadSnapshot(from: url, now: now) {
            return QuotaRouter.AntigravityInput(snapshot: local)
        }

        // 测试/模拟模式下（未注入本地文件 URL），从当前运行态提取 antigravity-gemini / antigravity-claude。
        var geminiPool: AntigravityPoolSnapshot?
        var claudePool: AntigravityPoolSnapshot?
        var observedAt: Date?
        var anyStale = false

        for rt in states where rt.config.fetcher == .antigravityLocal {
            guard let groupKey = AntigravityQuotaFetcher.groupKey(for: rt.id) else { continue }
            let usage: Usage
            switch rt.status {
            case .ok(let u, let at):
                usage = u
                observedAt = observedAt ?? u.observedAt ?? at
            case .stale(let u, let at, _):
                usage = u
                observedAt = observedAt ?? u.observedAt ?? at
                anyStale = true
            case .loading, .error:
                continue
            }
            guard !usage.windows.isEmpty else { continue }
            var fh: AntigravityPoolBucket?
            var wk: AntigravityPoolBucket?
            for w in usage.windows where w.pct.isFinite {
                let rem = QuotaRouter.clamp(((100.0 - w.pct) * 10.0).rounded() / 10.0, lo: 0.0, hi: 100.0)
                let bucket = AntigravityPoolBucket(remainingPercent: rem, resetAt: w.resetAt)
                if w.kind == .fiveHour { fh = bucket } else { wk = bucket }
            }
            let pool = AntigravityPoolSnapshot(groupKey: groupKey, fiveHour: fh, weekly: wk)
            if groupKey == "gemini" { geminiPool = pool } else { claudePool = pool }
        }

        guard geminiPool != nil || claudePool != nil else { return nil }
        return QuotaRouter.AntigravityInput(
            observedAt: observedAt,
            isStale: anyStale,
            gemini: geminiPool,
            claude: claudePool
        )
    }

    private func updateAlerts(
        for service: ServiceConfig,
        usage: Usage,
        observedAt: Date?,
        isStale: Bool,
        sendNotifications: Bool
    ) {
        let alerts = config.alerts
        guard alerts.enabled, service.category == .subscription else {
            activeAlertsByService[service.id] = [:]
            publishActiveAlerts()
            return
        }
        if let serviceIDs = alerts.serviceIDs, !serviceIDs.contains(service.id),
           !(service.fetcher == .codexWham && serviceIDs.contains("codex")) {
            activeAlertsByService[service.id] = [:]
            publishActiveAlerts()
            return
        }

        let currentNow = now()
        var active: [String: AlertSeverity] = [:]
        for window in usage.windows {
            // NaN 经 min/max 后会在 Int(...) 文案转换处崩溃。
            guard window.pct.isFinite else { continue }
            if window.isUnstartedFiveHour { continue }
            if AlertNotifier.isWindowExpired(window, observedAt: observedAt, isStale: isStale, now: currentNow) {
                continue
            }
            // 每个窗口用各自独立的阈值 / 规则 / 开关。
            let wcfg = alerts.config(for: window.kind)
            guard wcfg.enabled else { continue }
            let usagePct = min(100, max(0, window.pct.isFinite ? window.pct : 0))
            guard usagePct >= wcfg.threshold else { continue }

            let elapsedPct = elapsedWindowPercent(for: window, now: currentNow)
            guard alertRuleMatches(wcfg.rule, usagePct: usagePct, elapsedPct: elapsedPct,
                                   paceMultiplier: wcfg.paceMultiplier) else { continue }

            let key = AlertNotifier.alertKey(serviceID: service.id, window: window, rule: wcfg.rule)
            active[key] = AlertSeverity.forWindow(window.kind)
            guard sendNotifications else { continue }
            if let last = lastAlertAtByKey[key],
               currentNow.timeIntervalSince(last) < TimeInterval(max(60, alerts.cooldownSeconds)) {
                continue
            }
            lastAlertAtByKey[key] = currentNow
            dependencies.notify("\(service.title) 用量提醒", alertBody(service: service, window: window,
                                               usagePct: usagePct, elapsedPct: elapsedPct,
                                               windowConfig: wcfg))
        }
        activeAlertsByService[service.id] = active
        publishActiveAlerts()
    }

    private func refreshActiveAlertsFromCurrentStates() {
        guard config.alerts.enabled else {
            clearActiveAlerts()
            return
        }
        for rt in states {
            switch rt.status {
            case .ok(let usage, let fetchedAt):
                updateAlerts(for: rt.config, usage: usage,
                             observedAt: usage.observedAt ?? fetchedAt, isStale: false, sendNotifications: false)
            case .stale(let usage, let cachedAt, _):
                updateAlerts(for: rt.config, usage: usage,
                             observedAt: usage.observedAt ?? cachedAt, isStale: true, sendNotifications: false)
            case .loading, .error:
                activeAlertsByService[rt.id] = [:]
            }
        }
        publishActiveAlerts()
    }

    private func clearActiveAlerts() {
        activeAlertsByService.removeAll()
        publishActiveAlerts()
    }

    private func publishActiveAlerts() {
        // 菜单栏角标只反映首卡；其他卡片的命中保留在字典中供换卡后即时重算。
        let firstID = states.first?.id
        let severities = firstID.map { Array((activeAlertsByService[$0] ?? [:]).values) } ?? []
        activeAlertCount = severities.count
        activeAlertSummary = severities.isEmpty ? nil : "\(severities.count) 个用量告警"
        highestActiveSeverity = severities.max()
        // 最后发布：订阅方看到 cardID 匹配时，计数与严重度已是该卡的值。
        activeAlertCardID = firstID
    }

    private func alertRuleMatches(_ rule: UsageAlertRule, usagePct: Double,
                                  elapsedPct: Double?, paceMultiplier: Double) -> Bool {
        switch rule {
        case .usageExceedsThresholdOnly:
            return true
        case .usageExceedsElapsedWindowPercent:
            guard let elapsedPct else { return false }
            let target = min(100, max(0, elapsedPct * max(0.1, paceMultiplier)))
            return usagePct > target
        }
    }

    private func elapsedWindowPercent(for window: UsageWindow, now: Date) -> Double? {
        guard let resetAt = window.resetAt else { return nil }
        let duration = window.kind.durationSeconds
        let remaining = resetAt.timeIntervalSince(now)
        let elapsed = duration - remaining
        return min(100, max(0, elapsed / duration * 100))
    }

    private func alertBody(service: ServiceConfig, window: UsageWindow, usagePct: Double,
                           elapsedPct: Double?, windowConfig: WindowAlertConfig) -> String {
        let usageText = "\(Int(usagePct.rounded()))%"
        let thresholdText = "\(Int(windowConfig.threshold.rounded()))%"
        switch windowConfig.rule {
        case .usageExceedsThresholdOnly:
            return "\(service.title) \(window.label) 用量 \(usageText),已超过 \(thresholdText) 阈值。"
        case .usageExceedsElapsedWindowPercent:
            let elapsedText = elapsedPct.map { "\(Int($0.rounded()))%" } ?? "未知"
            return "\(service.title) \(window.label) 用量 \(usageText),窗口时间进度 \(elapsedText),已超过 \(thresholdText) 阈值。"
        }
    }
}
