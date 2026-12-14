import SwiftUI

struct ProgressBarView: View {
    let pct: Double   // 0–100
    var unstarted: Bool = false

    var body: some View {
        if unstarted {
            RoundedRectangle(cornerRadius: 4)
                .fill(Color.white.opacity(0.05))
                .overlay(
                    RoundedRectangle(cornerRadius: 4)
                        .strokeBorder(
                            Color.white.opacity(0.24),
                            style: StrokeStyle(lineWidth: 1, dash: [4, 3])
                        )
                )
                .frame(height: 7)
                .accessibilityLabel("5 小时窗口未启动")
        } else {
            let safePct = pct.isFinite ? pct : 0
            let clamped = min(100, max(0, safePct))
            let color = Theme.barColor(clamped)
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 4)
                        .fill(Color.white.opacity(0.12))
                    RoundedRectangle(cornerRadius: 4)
                        .fill(color)
                        .frame(width: geo.size.width * clamped / 100)
                        .animation(.easeOut(duration: 0.4), value: clamped)
                }
            }
            .frame(height: 7)
        }
    }
}
