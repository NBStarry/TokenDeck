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
    private let dependencies: UsageDependencies
    private let antigravityLoader: @Sendable (_ forceRefresh: Bool) async -> AntigravityLoadResult
    private var latestAntigravity: AntigravityLocalSnapshot?
    private let routingStatusURL: URL?
    private let asyncSavedCredentials: (@Sendable (String) async -> CredentialStore.CodexCreds?)?
    private let syncCurrentCredentials: (@MainActor (CredentialStore.CodexCreds) async throws -> Bool)?
    private let codexAuthFingerprintProvider: (() -> FileFingerprint)?
    private let now: @Sendable () -> Date
    private var lastCodexAuthFingerprint: FileFingerprint?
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

    private func loadSavedCredentials(_ id: String) async -> CredentialStore.CodexCreds? {
        if let asyncSavedCredentials { return await asyncSavedCredentials(id) }
        return dependencies.savedCredentials(id)
    }

    /// 判断给定 serviceID 是否是本机已存且非当前的 Codex 账号（供分流卡一键切号按钮判断）。
    func canSwitchAccount(_ serviceID: String) -> Bool {
        serviceID != currentAccountID && config.codexAccounts.contains(where: { $0.id == serviceID })
    }

    @discardableResult
    func switchCLIAccount(_ id: String, using target: CredentialStore.CodexCreds? = nil,
                          onNeedsLogin: (() -> Void)? = nil) async -> Bool {
        guard !isSwitchingAccount, config.codexAccounts.contains(where: { $0.id == id }) else { return false }
        isSwitchingAccount = true
        var needsLogin = false
        defer {
            isSwitchingAccount = false
            if needsLogin { onNeedsLogin?() }
        }
        accountNotice = nil
        accountError = nil
        let loaded: CredentialStore.CodexCreds? = if let target { target } else { await loadSavedCredentials(id) }
        guard let creds = loaded, creds.identity == id, creds.canLoginToCLI else {
            needsLogin = true
            if onNeedsLogin == nil { accountError = "请先重新登录该账号以补齐 CLI 登录信息" }
            return false
        }
        do {
            try await dependencies.switchCredentials(creds, Set(config.codexAccounts.map(\.id)))
            synchronizeCurrentAccount(force: true)
            guard currentAccountID == id else { throw CodexAccountSwitcher.SwitchError.changed }
            let orderNotice = accountNotice
            accountNotice = "已切换。请新开或重新打开 Codex CLI 会话使用该账号。" + (orderNotice.map { " " + $0 } ?? "")
            recomputeRouting(persist: true)
            Task { await refresh() }
            return true
        } catch {
            synchronizeCurrentAccount(force: true)
            recomputeRouting(persist: true)
            accountError = error.localizedDescription
            return false
        }
    }

    init(
        config: AppConfig,
        dependencies: UsageDependencies? = nil,
        antigravityLoader: (@Sendable (Bool) async -> AntigravityLoadResult)? = nil,
        routingStatusURL: URL? = nil,
        asyncSavedCredentials: (@Sendable (String) async -> CredentialStore.CodexCreds?)? = nil,
        codexAuthFingerprint: (() -> FileFingerprint)? = nil,
        syncCurrentCredentials: (@MainActor (CredentialStore.CodexCreds) async throws -> Bool)? = nil,
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        let isRunningTests = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
            || ProcessInfo.processInfo.processName == "xctest"
        let hasCustomDependencies = (dependencies != nil)

        self.config = config
        self.dependencies = dependencies ?? UsageDependencies()
        self.antigravityLoader = antigravityLoader ?? { forceRefresh in
            guard !hasCustomDependencies, !isRunningTests else { return .missingCLI }
            return await AntigravityQuotaClient.shared.load(forceRefresh: forceRefresh)
        }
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
        if hasCustomDependencies || isRunningTests || syncCurrentCredentials != nil {
            self.syncCurrentCredentials = syncCurrentCredentials
        } else {
            self.syncCurrentCredentials = { creds in
                try await Task.detached(priority: .userInitiated) {
                    try CodexAccountSwitcher().refreshCurrentAccountIfMatching(creds)
                }.value
            }
        }
        self.now = now
        self.states = []

        // 重启恢复既有 routing-status.json 滞回基态（不覆写尚未刷新完的旧快照）。
        if let statusURL = self.routingStatusURL,
           let persisted = QuotaRouter.loadPersisted(from: statusURL) {
            self.previousRoutingState = QuotaRouter.PreviousState(snapshot: persisted)
            self.routingSnapshot = persisted
        }

        synchronizeCurrentAccount(force: true)
        rebuildStates()
        self.config = configWithCardOrder(config.cardOrder)
        refreshActiveAlertsFromCurrentStates()
        recomputeRouting(persist: false)
    }

    @discardableResult
    func synchronizeCurrentAccount(force: Bool = false) -> Bool {
        if let fpProvider = codexAuthFingerprintProvider {
            let fingerprint = fpProvider()
            if !force && fingerprint == lastCodexAuthFingerprint { return false }
            lastCodexAuthFingerprint = fingerprint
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
        guard !isSwitchingAccount else { return false }
        return synchronizeCurrentAccount()
    }

    func addCurrentAccount() async {
        guard !isSwitchingAccount else { return }
        accountNotice = nil
        synchronizeCurrentAccount(force: true)
        guard let creds = currentCredentials else {
            accountError = "未找到可识别的 Codex 登录，请先登录订阅账号"
            return
        }
        await saveAccount(creds)
    }

    func importAccount(from url: URL) async {
        guard !isSwitchingAccount else { return }
        accountNotice = nil
        accountError = nil
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        switch dependencies.importCredentials(url) {
        case .ok(let creds): await saveAccount(creds)
        case .missingFile: accountError = "所选目录未找到 auth.json，请先在该目录完成 Codex 登录"
        case .parseError: accountError = "无法读取登录文件，请选择 Codex 登录目录或有效的 auth.json"
        case .incomplete: accountError = "登录文件缺少订阅账号身份，请使用 ChatGPT 账号登录后重试"
        }
    }

    @discardableResult
    func saveAccount(_ creds: CredentialStore.CodexCreds, expectedID: String? = nil) async -> Bool {
        guard !isSwitchingAccount else { return false }
        isSwitchingAccount = true
        defer { isSwitchingAccount = false }
        accountNotice = nil
        if let expectedID, expectedID != creds.identity {
            accountError = "登录的账号不匹配，请选择原账号重新登录"
            return false
        }
        if let expectedID, !config.codexAccounts.contains(where: { $0.id == expectedID }) {
            accountError = "账号已移除，请重新添加"
            return false
        }
        accountError = nil
        let previous = await loadSavedCredentials(creds.identity)
        do {
            try await dependencies.saveCredentials(creds)
            var next = config
            if !next.codexAccounts.contains(where: { $0.id == creds.identity }) {
                next.codexAccounts.append(CodexAccount(id: creds.identity, name: creds.displayName))
            }
            if let index = next.codexAccounts.firstIndex(where: { $0.id == creds.identity }) {
                next.codexAccounts[index].name = creds.displayName
            }
            guard applyConfig(next) else {
                let failure = configSaveError
                if let previous { try await dependencies.saveCredentials(previous) }
                else { try await dependencies.removeCredentials(creds.identity) }
                accountError = failure
                return false
            }
            generations[creds.identity] = UUID()
            // Keychain and configuration are already committed; CLI sync is best-effort.
            if creds.identity == currentAccountID, creds.canLoginToCLI,
               (try? await syncCurrentCredentials?(creds)) == true {
                synchronizeCurrentAccount(force: true)
            }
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

    func removeAccount(_ id: String) async {
        guard !isSwitchingAccount, config.codexAccounts.contains(where: { $0.id == id }) else { return }
        isSwitchingAccount = true
        defer { isSwitchingAccount = false }
        accountNotice = nil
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
        config = next
        configSaveError = nil
        generations[id] = UUID()
        rebuildStates()
        config = configWithCardOrder(config.cardOrder)
        refreshActiveAlertsFromCurrentStates()
        recomputeRouting(persist: true)
        do {
            try await dependencies.removeCredentials(id)
            accountError = nil
            accountNotice = "账号已移除"
        } catch {
            accountError = "账号已移除，但钥匙串旧副本清理失败（\(error.localizedDescription)）"
        }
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

    private func credentialSources(for cfg: ServiceConfig) -> (current: CredentialStore.CodexCreds?, loadSaved: Bool) {
        guard cfg.fetcher == .codexWham else { return (nil, false) }
        return (cfg.id == currentAccountID ? currentCredentials : nil, config.codexAccounts.contains { $0.id == cfg.id })
    }

    private nonisolated static func fetchUsage(
        _ cfg: ServiceConfig, current: CredentialStore.CodexCreds?, saved: CredentialStore.CodexCreds?,
        fetch: @Sendable (ServiceConfig, CredentialStore.CodexCreds?) async -> FetchOutcome
    ) async -> FetchOutcome {
        let candidates = CredentialStore.CodexCreds.orderedCandidates(current: current, saved: saved)
        let outcome = await fetch(cfg, candidates.first)
        guard case .failure(CodexFetcher.expiredLoginMessage) = outcome, candidates.count == 2,
              candidates[0].accessToken != candidates[1].accessToken, !Task.isCancelled else { return outcome }
        return await fetch(cfg, candidates[1])
    }

    func refreshService(_ id: String) async {
        synchronizeCurrentAccount()
        guard canRefreshService(id), let runtime = states.first(where: { $0.id == id }),
              let generation = generations[id] else { return }
        let isAntigravity = runtime.config.fetcher == .antigravityLocal
        let targets = isAntigravity ? antigravityCards : [(id: id, generation: generation)]
        refreshingServiceIDs.formUnion(targets.map(\.id))
        defer {
            refreshingServiceIDs.subtract(targets.map(\.id))
            if refreshingServiceIDs.isEmpty && refreshAgain {
                Task { await refresh() }
            }
        }
        if isAntigravity {
            // 单卡强刷同时更新可见兄弟卡，路由始终使用同一次观测的两个池。
            let result = await antigravityLoader(true)
            guard !Task.isCancelled else { return }
            if synchronizeCurrentAccount() { refreshAgain = true }
            applyAntigravity(result, to: targets)
            lastUpdated = now()
            recomputeRouting(persist: true)
            return
        }
        let sources = credentialSources(for: runtime.config)
        let saved = sources.loadSaved ? await loadSavedCredentials(id) : nil
        let outcome = await Self.fetchUsage(runtime.config, current: sources.current, saved: saved, fetch: dependencies.fetch)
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

    /// 在 20s 冷却期内且无错误/无切号时跳过网络全刷。
    func refreshOnPopoverOpen(accountChanged: Bool = false, cooldownSeconds: TimeInterval = 20) async {
        if shouldPerformNetworkRefreshOnPopoverOpen(accountChanged: accountChanged, cooldownSeconds: cooldownSeconds) {
            await refresh()
        }
    }

    func shouldPerformNetworkRefreshOnPopoverOpen(accountChanged: Bool, cooldownSeconds: TimeInterval = 20) -> Bool {
        if accountChanged { return true }
        guard let lastNetworkRefreshAt else { return true }
        if now().timeIntervalSince(lastNetworkRefreshAt) >= cooldownSeconds { return true }
        return states.contains { rt in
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

    private var antigravityCards: [(id: String, generation: UUID)] {
        states.compactMap { runtime in
            guard runtime.config.fetcher == .antigravityLocal, let generation = generations[runtime.id] else { return nil }
            return (runtime.id, generation)
        }
    }

    private func applyAntigravity(_ result: AntigravityLoadResult, to cards: [(id: String, generation: UUID)]) {
        switch result {
        case .loaded(let snapshot): latestAntigravity = snapshot
        case .missingCLI: latestAntigravity = nil
        case .failure: latestAntigravity?.isStale = true
        }
        for (id, generation) in cards where generations[id] == generation {
            apply(AntigravityQuotaFetcher.outcome(for: id, from: result), to: id)
        }
    }

    func refresh() async {
        enum RefreshResult {
            case service(String, UUID, FetchOutcome)
            case antigravity(AntigravityLoadResult)
        }
        synchronizeCurrentAccount()
        guard !isRefreshing, refreshingServiceIDs.isEmpty else { refreshAgain = true; return }
        isRefreshing = true
        defer { isRefreshing = false }
        repeat {
            refreshAgain = false
            let fetch = dependencies.fetch
            let bgLoader = asyncSavedCredentials
            let cards = antigravityCards
            let hasAntigravity = config.services.contains { $0.fetcher == .antigravityLocal }

            let otherServices = states.filter { $0.config.fetcher != .antigravityLocal }
            let jobs = otherServices.map { rt in
                let sources = credentialSources(for: rt.config)
                let preloaded = sources.loadSaved && bgLoader == nil ? dependencies.savedCredentials(rt.id) : nil
                return (rt.config, sources, preloaded, generations[rt.id]!)
            }
            refreshingServiceIDs = Set(states.map(\.id))
            await withTaskGroup(of: RefreshResult.self) { group in
                // 两池共占一个并发槽位，卡片都隐藏时仍为路由取数。
                if hasAntigravity {
                    group.addTask { [antigravityLoader] in .antigravity(await antigravityLoader(false)) }
                }
                var iterator = jobs.makeIterator()
                func enqueue() {
                    guard let (cfg, sources, preloaded, generation) = iterator.next() else { return }
                    group.addTask {
                        let saved = if sources.loadSaved, let bgLoader { await bgLoader(cfg.id) } else { preloaded }
                        let outcome = await Self.fetchUsage(cfg, current: sources.current, saved: saved, fetch: fetch)
                        return .service(cfg.id, generation, outcome)
                    }
                }
                for _ in 0..<min(hasAntigravity ? 3 : 4, jobs.count) { enqueue() }
                for await result in group {
                    if synchronizeCurrentAccount() { refreshAgain = true }
                    switch result {
                    case .antigravity(let outcome):
                        refreshingServiceIDs.subtract(cards.map(\.id))
                        if !Task.isCancelled { applyAntigravity(outcome, to: cards) }
                    case .service(let id, let generation, let outcome):
                        refreshingServiceIDs.remove(id)
                        if generations[id] == generation { apply(outcome, to: id) }
                    }
                    enqueue()
                }
            }
            guard !Task.isCancelled else { return }
            let finishedAt = now()
            lastUpdated = finishedAt
            lastNetworkRefreshAt = finishedAt
            recomputeRouting(persist: true)
        } while refreshAgain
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
        if var snapshot = latestAntigravity {
            if let observed = snapshot.observedAt, now.timeIntervalSince(observed) > QuotaRouter.staleHours * 3600 {
                snapshot.isStale = true
            }
            return QuotaRouter.AntigravityInput(snapshot: snapshot)
        }

        // 首次查询完成前，仍可使用已有卡片缓存，不把取整后的数值覆盖到最新双池观测。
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
