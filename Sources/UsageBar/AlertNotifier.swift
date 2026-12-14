import Foundation
import UserNotifications

enum AlertNotifier {
    /// 冷却键时间桶粒度（5 分钟），吸收服务端 resetAt 的秒级抖动防止重复告警。
    static let resetBucketSeconds: TimeInterval = 300

    static func alertKey(serviceID: String, window: UsageWindow, rule: UsageAlertRule) -> String {
        let bucket: Int
        if let resetAt = window.resetAt {
            let epoch = resetAt.timeIntervalSince1970
            bucket = epoch.isFinite ? Int((epoch / resetBucketSeconds).rounded()) : 0
        } else {
            bucket = 0
        }
        return "\(serviceID):\(window.kind.rawValue):\(bucket):\(rule.rawValue)"
    }

    /// 跳过已过期窗口（尤其是 .stale 缓存里的旧周期窗口），避免重置后仍发假告警。
    static func isWindowExpired(
        _ window: UsageWindow,
        observedAt: Date?,
        isStale: Bool,
        now: Date
    ) -> Bool {
        guard let resetAt = window.resetAt else { return false }
        guard resetAt <= now else { return false }
        if let observedAt {
            return observedAt < resetAt
        }
        return isStale
    }

    static func requestAuthorizationIfNeeded() {
        UNUserNotificationCenter.current().getNotificationSettings { settings in
            guard settings.authorizationStatus == .notDetermined else { return }
            UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
        }
    }

    static func send(title: String, body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default

        let request = UNNotificationRequest(
            identifier: "token-usage-dashboard-\(UUID().uuidString)",
            content: content,
            trigger: nil
        )
        UNUserNotificationCenter.current().add(request)
    }
}
