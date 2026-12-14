import SwiftUI

extension Color {
    // 从 "#RRGGBB" 解析。失败回退灰色。
    init(hex: String) {
        let s = hex.trimmingCharacters(in: CharacterSet(charactersIn: "#")).uppercased()
        var v: UInt64 = 0
        guard s.count == 6, Scanner(string: s).scanHexInt64(&v) else {
            self = Color(white: 0.56); return
        }
        self.init(.sRGB,
                  red: Double((v >> 16) & 0xFF) / 255,
                  green: Double((v >> 8) & 0xFF) / 255,
                  blue: Double(v & 0xFF) / 255)
    }
}

enum Theme {
    static func brandColor(_ fetcher: FetcherKind, fallback: String, isPhanRouter: Bool = false, serviceID: String? = nil) -> Color {
        switch fetcher {
        case .codexWham: return .white
        case .claudeOAuth: return Color(hex: "#D97757")
        case .antigravityLocal:
            let normalizedID = serviceID?.lowercased()
            if normalizedID == "antigravity-claude" { return agyClaude }
            if normalizedID == "antigravity-gemini" { return gemini }
            return Color(hex: fallback)
        case .phanthyCode: return Color(hex: "#27BFAE")
        case .deepseek: return deepseek
        case .openRouter: return openRouter
        case .yicloud: return Color(hex: "#8B5CF6")
        case .yichuan: return Color(hex: "#0EA5E9")
        case .newAPI: return isPhanRouter ? phanRouter : Color(hex: fallback)
        case .unsupported: return Color(hex: fallback)
        }
    }
    // 进度条阈值色:<75 绿 / 75–90 琥珀 / ≥90 红。
    static func barColor(_ pct: Double) -> Color {
        if pct >= 90 { return red }
        if pct >= 75 { return amber }
        return green
    }

    // 告警严重度色:critical(5h)=红,warning(周)=橙。
    static func severityColor(_ severity: AlertSeverity) -> Color {
        switch severity {
        case .critical: return red
        case .warning:  return Color(hex: "#FF9F0A")
        }
    }

    // 分流池水位语义色（矢量圆点与状态词，不用 Emoji）。
    static func tierColor(_ tier: QuotaTier) -> Color {
        switch tier {
        case .surplus:   return green
        case .normal:    return blue
        case .throttled: return amber
        case .critical:  return red
        case .unknown:   return Color(hex: "#58585E")
        }
    }

    // 暗色卡片表面 (#1C1C1E) 下的 WCAG AA 达标品牌色映射，兼容旧 config.json 遗留暗色 hex，保留测试/用户自定义色。
    static func accessibleAccent(hex: String, serviceID: String? = nil) -> Color {
        let normalizedHex = hex.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        let normalizedID = serviceID?.lowercased()
        if normalizedID == "antigravity-gemini" { return gemini }
        if normalizedID == "antigravity-claude" { return agyClaude }
        if normalizedID == "openrouter" || normalizedHex == "#A78BFA" || normalizedHex == "#7624F4" || normalizedHex == "#6467F2" || normalizedHex == "#7F56D9" {
            return openRouter
        }
        if normalizedID == "phanrouter" || normalizedHex == "#7C5CFC" {
            return phanRouter
        }
        if normalizedID == "deepseek" || normalizedHex == "#4D6BFE" || normalizedHex == "#4176E6" {
            return deepseek
        }
        return Color(hex: hex)
    }

    static func accessibleAccent(for config: ServiceConfig) -> Color {
        accessibleAccent(hex: config.accent, serviceID: config.id)
    }

    static let cardBg = Color(.sRGB, red: 28/255, green: 28/255, blue: 30/255, opacity: 0.9)
    static let labelGray = Color(hex: "#D8D8DA")
    static let subGray = Color(hex: "#8E8E93")
    static let footGray = Color(hex: "#86868B")
    static let green = Color(hex: "#3FB950")
    static let blue = Color(hex: "#58A6FF")
    static let amber = Color(hex: "#D29922")
    static let red = Color(hex: "#F85149")

    // WCAG AA 达标品牌色（#1C1C1E 暗色表面）
    static let openRouter = Color(hex: "#B388FF")
    static let phanRouter = Color(hex: "#9B8CFF")
    static let deepseek = Color(hex: "#6CA0FF")
    static let gemini = Color(hex: "#669DF6")
    static let agyClaude = Color(hex: "#E88B6B")
    static let codex = Color(hex: "#10A37F")
}

// 时间格式辅助。
enum TimeFmt {
    static func resetLabel(_ date: Date, now: Date = Date()) -> String {
        let minutes = max(0, Int(date.timeIntervalSince(now) / 60))
        let countdown: String
        if minutes >= 24 * 60 {
            let days = minutes / (24 * 60)
            let hours = (minutes % (24 * 60)) / 60
            countdown = "\(days)天\(hours)小时后"
        } else if minutes >= 60 {
            countdown = "\(minutes / 60)小时\(minutes % 60)分后"
        } else {
            countdown = "\(minutes)分后"
        }
        return "重置 " + date.formatted(.dateTime.month().day().hour().minute()) + " · " + countdown
    }
    static func hm(_ date: Date?) -> String? {
        guard let date else { return nil }
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f.string(from: date)
    }

    // "重置 X天Y小时后" (>=24h) / "重置 Xh Ym 后" / "重置 Ym 后"。
    static func resetCountdown(_ date: Date?, now: Date = Date()) -> String? {
        guard let date else { return nil }
        let secs = max(0, Int(date.timeIntervalSince(now)))
        if secs >= 24 * 3600 {
            let days = secs / 86400
            let hours = (secs % 86400) / 3600
            return "重置 \(days)天\(hours)小时后"
        }
        let h = secs / 3600, m = (secs % 3600) / 60
        return h > 0 ? "重置 \(h)h \(m)m 后" : "重置 \(m)m 后"
    }
}
