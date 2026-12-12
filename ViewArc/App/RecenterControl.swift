import SwiftUI

/// 点击回正。按住时影片继续播放，只有设备跟踪暂时固定。
struct RecenterControl: View {
    @Binding var holding: Bool
    let recenter: () -> Void
    @GestureState private var pressing = false
    @State private var started: Date?

    var body: some View {
        Image(systemName: holding ? "hand.raised.fill" : "scope")
            .font(.system(size: 16, weight: .semibold))
            .frame(width: 44, height: 44)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .updating($pressing) { _, active, _ in active = true }
                .onChanged { point in
                    guard started == nil else { return }
                    started = point.time
                    holding = true
                }
                .onEnded { point in
                    if let started, point.time.timeIntervalSince(started) < 0.3,
                       hypot(point.translation.width, point.translation.height) < 12 { recenter() }
                    finish()
                })
            .onChange(of: pressing) { _, active in if !active { finish() } }
            .onDisappear { finish() }
            .sensoryFeedback(.selection, trigger: holding)
            .accessibilityElement()
            .accessibilityLabel("回正")
            .accessibilityHint("按住可以调整握姿，松开后保持取景")
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { recenter() }
            .accessibilityAction(named: Text(holding ? "恢复跟踪" : "固定视角")) { holding.toggle() }
    }

    private func finish() {
        started = nil
        holding = false
    }
}
