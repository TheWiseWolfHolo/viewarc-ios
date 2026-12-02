import AVFoundation
import MetalKit
import SwiftUI
import UIKit

struct PlaybackSurface: View {
    let controller: PlaybackController
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        ZStack(alignment: .bottom) {
            Color.black
            if controller.vrSettings.usesMetal {
                MetalPlaybackView(controller: controller, active: scenePhase == .active,
                                  output: controller.videoOutput, settings: controller.vrSettings,
                                  wantsEDR: controller.wantsEDR, resetGeneration: controller.resetGeneration,
                                  outputGeneration: controller.videoOutputGeneration)
                if !controller.subtitleText.isEmpty {
                    Text(controller.subtitleText)
                        .font(.body.weight(.semibold))
                        .foregroundStyle(.white)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 5)
                        .background(.black.opacity(0.8), in: RoundedRectangle(cornerRadius: 6))
                        .padding(.bottom, 68)
                        .padding(.horizontal, 20)
                        .allowsHitTesting(false)
                }
            } else {
                NativePlaybackView(player: controller.player)
            }
        }
    }
}

private struct NativePlaybackView: UIViewRepresentable {
    let player: AVPlayer

    func makeUIView(context: Context) -> NativeVideoView {
        let view = NativeVideoView()
        view.videoLayer.player = player
        view.videoLayer.videoGravity = .resizeAspect
        return view
    }

    func updateUIView(_ view: NativeVideoView, context: Context) {
        if view.videoLayer.player !== player { view.videoLayer.player = player }
    }

    static func dismantleUIView(_ view: NativeVideoView, coordinator: ()) { view.videoLayer.player = nil }
}

private final class NativeVideoView: UIView {
    override class var layerClass: AnyClass { AVPlayerLayer.self }
    var videoLayer: AVPlayerLayer { layer as! AVPlayerLayer }
}

private struct MetalPlaybackView: UIViewRepresentable {
    let controller: PlaybackController
    let active: Bool
    let output: AVPlayerItemVideoOutput?
    let settings: VRSettings
    let wantsEDR: Bool
    let resetGeneration: Int
    let outputGeneration: Int

    func makeCoordinator() -> Coordinator { Coordinator(controller: controller) }

    func makeUIView(context: Context) -> MTKView {
        let device = MTLCreateSystemDefaultDevice()
        let view = MTKView(frame: .zero, device: device)
        view.clearColor = MTLClearColorMake(0, 0, 0, 1)
        view.backgroundColor = .black
        view.preferredFramesPerSecond = 60
        view.isPaused = true
        if let device, let renderer = PanoramaRenderer(device: device, onEvent: { [weak controller] event, generation in
            controller?.panoramaEvent(event, generation: generation)
        }) {
            context.coordinator.renderer = renderer
            view.delegate = renderer
            context.coordinator.installGestures(in: view)
        }
        return view
    }

    func updateUIView(_ view: MTKView, context: Context) {
        if let renderer = context.coordinator.renderer {
            renderer.configure(view, output: output, settings: settings, extendedRange: wantsEDR,
                               active: active, resetGeneration: resetGeneration, outputGeneration: outputGeneration)
        } else {
            context.coordinator.reportUnavailable(generation: outputGeneration)
        }
    }

    static func dismantleUIView(_ view: MTKView, coordinator: Coordinator) {
        view.isPaused = true
        view.delegate = nil
        coordinator.renderer?.stop()
        coordinator.renderer = nil
    }

    @MainActor
    final class Coordinator: NSObject {
        private let controller: PlaybackController
        var renderer: PanoramaRenderer?
        private var unavailableGeneration: Int?

        init(controller: PlaybackController) { self.controller = controller }

        func installGestures(in view: MTKView) {
            let pan = UIPanGestureRecognizer(target: self, action: #selector(pan(_:)))
            pan.maximumNumberOfTouches = 1
            pan.allowedScrollTypesMask = .continuous
            let pinch = UIPinchGestureRecognizer(target: self, action: #selector(pinch(_:)))
            view.addGestureRecognizer(pan)
            view.addGestureRecognizer(pinch)
        }

        func reportUnavailable(generation: Int) {
            guard unavailableGeneration != generation else { return }
            unavailableGeneration = generation
            Task { @MainActor [weak controller] in controller?.panoramaEvent(.issue(.metalUnavailable), generation: generation) }
        }

        @objc private func pan(_ gesture: UIPanGestureRecognizer) {
            guard gesture.state == .changed, let view = gesture.view, view.bounds.height > 0,
                  controller.vrSettings.projection != .flat else { return }
            let delta = gesture.translation(in: view)
            gesture.setTranslation(.zero, in: view)
            var settings = controller.vrSettings
            let factor = settings.constrainedFieldOfView * .pi / 180 * settings.constrainedSensitivity / Double(view.bounds.height)
            settings.yaw = (settings.constrainedYaw - Double(delta.x) * factor).remainder(dividingBy: 2 * .pi)
            settings.pitch = min(max(settings.constrainedPitch + Double(delta.y) * factor, -.pi / 2), .pi / 2)
            controller.vrSettings = settings
        }

        @objc private func pinch(_ gesture: UIPinchGestureRecognizer) {
            guard gesture.state == .changed, gesture.scale.isFinite, gesture.scale > 0,
                  controller.vrSettings.projection != .flat else { return }
            var settings = controller.vrSettings
            let tangent = tan(settings.constrainedFieldOfView * .pi / 360)
            let degrees = 360 / .pi * atan(tangent / Double(gesture.scale))
            gesture.scale = 1
            settings.fieldOfView = min(max(35, degrees), 115)
            controller.vrSettings = settings
        }
    }
}
