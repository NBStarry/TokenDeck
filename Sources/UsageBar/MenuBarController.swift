import AppKit
import Combine
import SwiftUI

@MainActor
final class MenuBarController: NSObject, NSPopoverDelegate {
    private let statusItem: NSStatusItem
    private let popover = NSPopover()
    private let host: NSHostingController<PopoverContent>
    private let store: UsageStore
    private let previewHeight: CGFloat?
    private var cancellables = Set<AnyCancellable>()

    // 手机中转服务
    private var relayServer: RelayServer?
    // 按版本号懒序列化的线程安全快照缓存：状态变更只递增版本号，无手机拉取时零编码。
    private var relaySnapshotCache: RelaySnapshotCache?

    // 菜单栏首卡表针：投影、当前显示角度与动画状态。
    private var indicator: MenuBarQuotaIndicator.Indicator?
    private var displayedFraction: Double?
    private var animation: (timer: Timer, from: Double, to: Double, start: Date)?
    private var reduceMotionOverride: Bool?
    private var appearanceObservation: NSKeyValueObservation?
    private var reduceMotion: Bool {
        reduceMotionOverride ?? NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    private struct PopoverContent: View {
        let store: UsageStore
        var height: CGFloat
        let showsRelayPanel: Bool

        var body: some View {
            PopoverRootView(availableHeight: height, showsRelayPanel: showsRelayPanel).environmentObject(store)
        }
    }

    init(store: UsageStore, previewHeight: CGFloat? = nil) {
        self.store = store
        self.previewHeight = previewHeight
        host = NSHostingController(rootView: PopoverContent(store: store, height: previewHeight ?? 680,
                                                          showsRelayPanel: previewHeight == nil))
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        super.init()

        if let button = statusItem.button {
            button.action = #selector(handleClick(_:))
            button.target = self
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            // 告警图不是模板图，外观切换后需按新外观重新解析颜色。
            appearanceObservation = button.observe(\.effectiveAppearance) { [weak self] _, _ in
                MainActor.assumeIsolated { self?.redrawStatusIcon() }
            }
        }
        NSWorkspace.shared.notificationCenter
            .publisher(for: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.reduceMotionChanged() }
            .store(in: &cancellables)

        // @Published 在 willSet 时发射：只用闭包传入的新值，不回读 store；告警 cardID 错配由投影按 0 处理。
        let alert = store.$activeAlertCardID.combineLatest(store.$activeAlertCount, store.$highestActiveSeverity)
            .map { MenuBarQuotaIndicator.Alert(cardID: $0, count: $1, severity: $2) }
        store.$states.combineLatest(store.$refreshingServiceIDs, store.$config, alert)
            .map { states, refreshing, _, alert in
                MenuBarQuotaIndicator.project(first: states.first, refreshingServiceIDs: refreshing, alert: alert)
            }
            .removeDuplicates()
            .sink { [weak self] in self?.show($0) }
            .store(in: &cancellables)

        popover.behavior = .transient
        popover.animates = true
        popover.delegate = self
        // 让 popover 随 SwiftUI 内容(如展开模型列表)自动调整大小,否则内容会被截断。
        host.sizingOptions = [.preferredContentSize]
        popover.contentViewController = host

        // 手机中转服务：启动 RelayServer，按版本号懒序列化（无请求时不编码）。
        guard previewHeight == nil else { return }
        let relaySettings = RelayConfigStore.loadOrCreate()
        let cache = RelaySnapshotCache(initial: .init(
            states: store.states,
            lastUpdated: store.lastUpdated,
            config: store.config,
            routing: store.routingSnapshot
        ))
        relaySnapshotCache = cache
        store.$states
            .combineLatest(store.$lastUpdated, store.$config, store.$routingSnapshot)
            .sink { states, lastUpdated, config, routing in
                cache.update(states: states, lastUpdated: lastUpdated, config: config, routing: routing)
            }
            .store(in: &cancellables)
        relayServer = RelayServer(settings: relaySettings, snapshotProvider: { [weak cache] in
            cache?.data()
        })
        relayServer?.start()
    }

    @objc private func handleClick(_ sender: Any?) {
        guard let event = NSApp.currentEvent else { togglePopover(); return }
        if event.type == .rightMouseUp {
            showMenu()
        } else {
            togglePopover()
        }
    }

    func togglePopover(relativeTo previewAnchor: NSView? = nil) {
        guard let button = statusItem.button else { return }
        if popover.isShown {
            popover.performClose(nil)
        } else {
            let accountChanged = store.synchronizeCurrentAccount()
            let height = previewHeight ?? max(160, (button.window?.screen?.visibleFrame.height ?? 720) - 32)
            if host.rootView.height != height { host.rootView.height = height }
            let anchor = previewAnchor ?? button
            popover.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .minY)
            popover.contentViewController?.view.window?.makeKey()
            Task { await store.refreshOnPopoverOpen(accountChanged: accountChanged) }
        }
    }

    // 右键菜单:刷新 / 开机自启 / 退出。
    private func showMenu() {
        let menu = NSMenu()

        let refresh = NSMenuItem(title: "立即刷新", action: #selector(menuRefresh), keyEquivalent: "r")
        refresh.target = self
        menu.addItem(refresh)

        let launch = NSMenuItem(title: "开机自启", action: #selector(menuToggleLaunch), keyEquivalent: "")
        launch.target = self
        launch.state = LaunchAtLogin.isEnabled ? .on : .off
        // 隔离预览不得改动真实登录项：去掉 action 让菜单自动禁用该项。
        if previewHeight != nil {
            launch.title = "开机自启（预览中已禁用）"
            launch.action = nil
        }
        menu.addItem(launch)

        menu.addItem(.separator())

        let quit = NSMenuItem(title: "退出", action: #selector(menuQuit), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)

        // 临时挂上菜单弹出,弹完即摘,保证左键仍能 toggle popover。
        statusItem.menu = menu
        statusItem.button?.performClick(nil)
        statusItem.menu = nil
    }

    @objc private func menuRefresh() { Task { await store.refresh() } }

    @objc private func menuToggleLaunch(_ sender: NSMenuItem) {
        guard previewHeight == nil else { return }
        LaunchAtLogin.set(!LaunchAtLogin.isEnabled)
    }

    @objc private func menuQuit() { NSApp.terminate(nil) }

    // 仅供隔离预览合成“减少动态效果”和外观，不改系统设置；nil 表示跟随系统。
    func setPreviewOverrides(reduceMotion: Bool?, appearance: NSAppearance?) {
        guard previewHeight != nil else { return }
        reduceMotionOverride = reduceMotion
        statusItem.button?.appearance = appearance
        reduceMotionChanged()
    }

    private func reduceMotionChanged() {
        guard reduceMotion, animation != nil else { return }
        stopAnimation()
        displayedFraction = indicator.flatMap(Self.needleFraction)
        redrawStatusIcon()
    }

    private func show(_ next: MenuBarQuotaIndicator.Indicator) {
        let previous = indicator
        indicator = next
        let target = Self.needleFraction(next)
        switch MenuBarQuotaIndicator.transition(prev: previous, next: next, animating: animation != nil,
                                                reduceMotion: reduceMotion) {
        case .keep:
            break
        case .animate:
            let from = displayedFraction ?? previous.flatMap(Self.needleFraction) ?? target ?? 0
            startAnimation(from: from, to: target ?? from)
        case .jump:
            stopAnimation()
            displayedFraction = target
        }
        if let button = statusItem.button {
            button.toolTip = next.tooltip
            button.setAccessibilityLabel(next.accessibilityText)
        }
        redrawStatusIcon()
    }

    private func startAnimation(from: Double, to: Double) {
        stopAnimation()
        displayedFraction = from
        let timer = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tickAnimation() }
        }
        RunLoop.main.add(timer, forMode: .common)
        animation = (timer, from, to, Date())
    }

    private func tickAnimation() {
        guard let animation else { return }
        let progress = min(1, Date().timeIntervalSince(animation.start) / 0.18)
        let eased = 1 - pow(1 - progress, 3)
        displayedFraction = animation.from + (animation.to - animation.from) * eased
        if progress >= 1 { stopAnimation() }
        redrawStatusIcon()
    }

    private func stopAnimation() {
        animation?.timer.invalidate()
        animation = nil
    }

    private func redrawStatusIcon() {
        guard let button = statusItem.button, let indicator else { return }
        button.image = Self.statusImage(indicator, fraction: displayedFraction)
    }

    nonisolated private static func needleFraction(_ indicator: MenuBarQuotaIndicator.Indicator) -> Double? {
        if case .needle(let fraction, _) = indicator.kind { return fraction }
        return nil
    }

    nonisolated private static func badgeColor(_ severity: AlertSeverity) -> NSColor {
        switch severity {
        case .critical: return .systemRed
        case .warning:  return .systemOrange
        }
    }

    // 无告警 18×18 模板图；有告警 24×18 彩色图。颜色在绘制时解析，跟随当前外观。
    static func statusImage(_ indicator: MenuBarQuotaIndicator.Indicator, fraction: Double?,
                            flipped: Bool = false) -> NSImage {
        let alert = indicator.alertCount > 0
        let severity = indicator.severity ?? .critical
        let kind = indicator.kind
        let cached: Bool
        if case .cached = indicator.freshness { cached = true } else { cached = false }
        let image = NSImage(size: NSSize(width: alert ? 24 : 18, height: 18), flipped: flipped) { _ in
            // 坐标按自上而下的设计稿给出；表盘本体整体上移 1.5pt，角标保持原位。
            func y(_ topDown: CGFloat) -> CGFloat { flipped ? topDown : 18 - topDown }
            let dy: CGFloat = flipped ? -1.5 : 1.5
            let pivot = NSPoint(x: 8.5, y: y(13.5) + dy)
            let ink = alert ? NSColor.labelColor.withAlphaComponent(0.9) : NSColor.black
            ink.set()

            let arc = NSBezierPath()
            arc.appendArc(withCenter: pivot, radius: 7, startAngle: 180, endAngle: 0, clockwise: !flipped)
            arc.lineWidth = 1.7
            arc.lineCapStyle = .round
            if cached { arc.setLineDash([2.2, 1.4], count: 2, phase: 0) }
            arc.stroke()

            switch kind {
            case .needle:
                let angle = CGFloat.pi * (1 - CGFloat(min(1, max(0, fraction ?? 0))))
                let needle = NSBezierPath()
                needle.move(to: pivot)
                needle.line(to: NSPoint(x: pivot.x + 5.5 * cos(angle),
                                        y: pivot.y + (flipped ? -1 : 1) * 5.5 * sin(angle)))
                needle.lineWidth = 1.7
                needle.lineCapStyle = .round
                needle.stroke()
                NSBezierPath(ovalIn: NSRect(x: pivot.x - 1.5, y: pivot.y - 1.5, width: 3, height: 3)).fill()
            case .dash:
                let dash = NSBezierPath()
                dash.move(to: NSPoint(x: 5.5, y: y(10.5) + dy))
                dash.line(to: NSPoint(x: 11.5, y: y(10.5) + dy))
                dash.lineWidth = 1.8
                dash.lineCapStyle = .round
                dash.stroke()
            case .none:
                break
            }

            guard alert else { return true }
            let badgeRect = NSRect(x: 13, y: flipped ? 1 : 7, width: 10, height: 10)
            badgeColor(severity).setFill()
            NSBezierPath(ovalIn: badgeRect).fill()
            let paragraph = NSMutableParagraphStyle()
            paragraph.alignment = .center
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 8, weight: .bold),
                .foregroundColor: NSColor.white,
                .paragraphStyle: paragraph,
            ]
            NSString(string: "!").draw(in: NSRect(x: 13, y: flipped ? 1.8 : 6.2, width: 10, height: 10),
                                       withAttributes: attrs)
            return true
        }
        image.isTemplate = !alert
        image.accessibilityDescription = indicator.accessibilityText
        return image
    }
}
