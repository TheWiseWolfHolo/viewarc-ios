import SwiftUI
import UIKit

struct SubtitleOptionsView: View {
    @Binding var preferences: SubtitlePreferences

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Picker("字幕模式", selection: $preferences.presentation) {
                ForEach(VRSubtitlePresentationMode.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            Text("字幕预览")
                .font(.system(size: preferences.fontSize, weight: .semibold))
                .foregroundStyle(preferences.color.previewColor)
                .padding(.horizontal, 8).padding(.vertical, 4)
                .background(.black.opacity(preferences.backgroundOpacity), in: .rect(cornerRadius: 6))
                .frame(maxWidth: .infinity, minHeight: 48)
            VStack(alignment: .leading, spacing: 0) {
                Text("字号 \(Int(preferences.fontSize))").font(.caption).monospacedDigit()
                Slider(value: $preferences.fontSize, in: 14...44, step: 1).accessibilityLabel("字幕字号")
            }
            Slider(value: $preferences.bottomFraction, in: 0.04...0.35) { Text("底部位置") }
            Slider(value: $preferences.backgroundOpacity, in: 0...0.9) { Text("背景透明度") }
            Picker("文字颜色", selection: $preferences.color) {
                ForEach(SubtitleColor.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            Slider(value: $preferences.outline, in: 0...5) { Text("描边") }
            Slider(value: $preferences.shadow, in: 0...5) { Text("阴影") }
            Stepper("字幕延迟 \(preferences.delaySeconds, specifier: "%.1f") 秒", value: $preferences.delaySeconds,
                    in: -10...10, step: 0.1).monospacedDigit()
            Picker("字幕编码", selection: $preferences.encoding) {
                ForEach(SubtitleEncoding.allCases, id: \.self) { Text($0.displayName).tag($0) }
            }
            Toggle("使用统一字幕样式", isOn: $preferences.forceStyle)
            if preferences.presentation == .world {
                Slider(value: $preferences.worldPitchDegrees, in: -35...15) { Text("空间仰角") }
                Slider(value: $preferences.worldDistance, in: 1.5...4) { Text("字幕距离") }
                Slider(value: $preferences.worldScale, in: 0.5...2) { Text("空间缩放") }
            }
            if preferences.presentation == .binocular {
                Slider(value: $preferences.stereoDepthParallax, in: 0...0.04) { Text("立体字幕深度") }
            }
        }
        .font(.subheadline)
    }
}

private extension SubtitleColor {
    var previewColor: Color {
        switch self {
        case .white: .white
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
