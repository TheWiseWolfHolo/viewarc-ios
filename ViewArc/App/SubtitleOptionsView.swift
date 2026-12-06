import SwiftUI
import UIKit

struct SubtitleOptionsView: View {
    @Binding var preferences: SubtitlePreferences
    var headset: Bool? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if headset != true {
                ArcLabeledPicker("字幕模式", selection: Binding(
                    get: { preferences.handheldPresentation }, set: { preferences.presentation = $0 }
                )) {
                    Text(VRSubtitlePresentationMode.hud.title).tag(VRSubtitlePresentationMode.hud)
                    Text(VRSubtitlePresentationMode.world.title).tag(VRSubtitlePresentationMode.world)
                }
            }
            Text("字幕预览")
                .font(.system(size: 18 * preferences.textScale, weight: .semibold))
                .foregroundStyle(preferences.color.previewColor)
                .padding(.horizontal, 12).padding(.vertical, 5)
                .background(.black.opacity(preferences.backgroundOpacity), in: .rect(cornerRadius: 8))
                .frame(maxWidth: .infinity, minHeight: headset == nil ? 48 : 36)
                .background(Color(hex: 0x24252C), in: .rect(cornerRadius: 8))
            ArcLabeledSlider("字幕字号", value: $preferences.fontSize, in: 16.5...35.2) { ($0 / 22).formatted(.percent.precision(.fractionLength(0))) }
            ArcLabeledSlider("底部位置", value: $preferences.bottomFraction, in: 0.04...0.35) { $0.formatted(.percent.precision(.fractionLength(0))) }
            ArcLabeledSlider("背景不透明度", value: $preferences.backgroundOpacity, in: 0...0.9) { $0.formatted(.percent.precision(.fractionLength(0))) }
            ArcLabeledPicker("文字颜色", selection: $preferences.color) {
                ForEach(SubtitleColor.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            ArcLabeledSlider("描边", value: $preferences.outline, in: 0...5)
            ArcLabeledSlider("阴影", value: $preferences.shadow, in: 0...5)
            Stepper("字幕延迟 \(preferences.delaySeconds, specifier: "%.1f") 秒", value: $preferences.delaySeconds,
                    in: -10...10, step: 0.1).monospacedDigit()
            ArcLabeledPicker("字幕编码", selection: $preferences.encoding) {
                ForEach(SubtitleEncoding.allCases, id: \.self) { Text($0.displayName).tag($0) }
            }
            Toggle("使用统一字幕样式", isOn: $preferences.forceStyle)
            if headset != true, preferences.handheldPresentation == .world {
                ArcLabeledSlider("空间仰角", value: $preferences.worldPitchDegrees, in: -35...15, step: 1) { "\(Int($0))°" }
                ArcLabeledSlider("字幕距离", value: $preferences.worldDistance, in: 1.5...4)
                ArcLabeledSlider("空间缩放", value: $preferences.worldScale, in: 0.5...2)
            }
            if headset != false {
                ArcLabeledSlider("立体字幕深度", value: $preferences.stereoDepthParallax, in: 0...0.03) { $0.formatted(.number.precision(.fractionLength(3))) }
            }
        }
        .font(.subheadline)
    }
}

private extension SubtitleColor {
    var previewColor: Color {
        switch self {
        case .white: Color(hex: 0xF5F5F7)
        case .yellow: .yellow
        case .cyan: .cyan
        case .green: .green
        }
    }
}

struct PlayerWindowReader: UIViewRepresentable {
    let onScene: (UIWindowScene?) -> Void

    func makeUIView(context: Context) -> SceneView {
        let view = SceneView()
        view.onScene = onScene
        return view
    }

    func updateUIView(_ view: SceneView, context: Context) { view.onScene = onScene }

    final class SceneView: UIView {
        var onScene: ((UIWindowScene?) -> Void)?
        override func didMoveToWindow() {
            super.didMoveToWindow()
            let scene = window?.windowScene
            Task { @MainActor [weak self] in self?.onScene?(scene) }
        }
    }
}
