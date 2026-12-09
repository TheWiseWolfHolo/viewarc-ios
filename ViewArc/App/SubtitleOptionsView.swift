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
            ZStack {
                LinearGradient(colors: [Color(hex: 0x161B26), Color(hex: 0x0C0F17)],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
                SubtitleCaptionLabel(
                    text: "字幕预览 · Subtitle Preview",
                    fontSize: 17 * preferences.textScale,
                    color: subtitleUIColor(for: preferences.color),
                    outline: max(0, preferences.outline),
                    shadow: max(0, preferences.shadow),
                    maxLines: 2
                )
                .padding(.horizontal, 12).padding(.vertical, 5)
                .background(.black.opacity(min(max(preferences.backgroundOpacity, 0), 0.9)),
                            in: RoundedRectangle(cornerRadius: ArcRadius.xs, style: .continuous))
                .padding(.horizontal, 12).padding(.vertical, 8)
            }
            .frame(maxWidth: .infinity, minHeight: headset == nil ? 58 : 48)
            .clipShape(RoundedRectangle(cornerRadius: ArcRadius.sm, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: ArcRadius.sm, style: .continuous)
                    .strokeBorder(ArcTheme.strokeHairline, lineWidth: 0.5)
                    .allowsHitTesting(false)
            }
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
