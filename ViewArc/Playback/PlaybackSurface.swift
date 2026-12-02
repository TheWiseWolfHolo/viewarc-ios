import AVFoundation
import CoreVideo
import MetalKit
import QuartzCore
import SwiftUI
import UIKit

struct PlaybackSurface: View {
    let controller: PlaybackController
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        ZStack(alignment: .bottom) {
            Color.black
            if !controller.isExternalPlayback {
                NativePlaybackView(player: controller.player, generation: controller.transportGeneration) { [weak controller] ready, generation in
                    controller?.nativeVideoLayerReady(ready, generation: generation)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            if controller.isExternalPlayback || controller.showsPanoramaSurface {
                MetalPlaybackView(controller: controller, active: scenePhase == .active,
                                  output: controller.videoOutput, usesExternalFrames: controller.isExternalPlayback,
                                  settings: controller.vrSettings,
                                  wantsEDR: controller.wantsEDR, resetGeneration: controller.resetGeneration,
                                  outputGeneration: controller.videoOutputGeneration,
                                  mediaGeneration: controller.transportGeneration)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                if controller.panoramaPresentation == .displayed, !controller.subtitleText.isEmpty {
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
            }
        }
    }
}

private struct NativePlaybackView: UIViewRepresentable {
    let player: AVPlayer
    let generation: Int
    let onReady: @MainActor (Bool, Int) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onReady: onReady) }

    func makeUIView(context: Context) -> NativeVideoView {
        let view = NativeVideoView()
        view.videoLayer.player = player
        view.videoLayer.videoGravity = .resizeAspect
        return view
    }

    func updateUIView(_ view: NativeVideoView, context: Context) {
        if view.videoLayer.player !== player { view.videoLayer.player = player }
        context.coordinator.observe(view.videoLayer, generation: generation)
    }

    static func dismantleUIView(_ view: NativeVideoView, coordinator: Coordinator) {
        coordinator.stop()
        view.videoLayer.player = nil
    }

    @MainActor
    final class Coordinator {
        private let onReady: @MainActor (Bool, Int) -> Void
        private var token: NSKeyValueObservation?
        private var generation: Int?

        init(onReady: @escaping @MainActor (Bool, Int) -> Void) { self.onReady = onReady }

        func observe(_ layer: AVPlayerLayer, generation: Int) {
            guard self.generation != generation else { return }
            self.generation = generation
            token = layer.observe(\.isReadyForDisplay, options: [.initial, .new]) { [weak self] _, change in
                guard let ready = change.newValue else { return }
                Task { @MainActor in
                    guard let self, self.generation == generation else { return }
                    self.onReady(ready, generation)
                }
            }
        }

        func stop() {
            token = nil
            generation = nil
        }
    }
}

private final class NativeVideoView: UIView {
    override class var layerClass: AnyClass { AVPlayerLayer.self }
    var videoLayer: AVPlayerLayer { layer as! AVPlayerLayer }
}

private struct MetalPlaybackView: UIViewRepresentable {
    let controller: PlaybackController
    let active: Bool
    let output: AVPlayerItemVideoOutput?
    let usesExternalFrames: Bool
    let settings: VRSettings
    let wantsEDR: Bool
    let resetGeneration: Int
    let outputGeneration: Int
    let mediaGeneration: Int

    func makeCoordinator() -> Coordinator { Coordinator(controller: controller) }

    func makeUIView(context: Context) -> MTKView {
        let device = MTLCreateSystemDefaultDevice()
        let view = MTKView(frame: .zero, device: device)
        view.clearColor = MTLClearColorMake(0, 0, 0, 0)
        view.backgroundColor = .clear
        view.isOpaque = false
        view.layer.isOpaque = false
        view.enableSetNeedsDisplay = false
        view.isPaused = true
        if let device, let renderer = PanoramaRenderer(device: device, onEvent: { [weak controller] event, generation in
            controller?.panoramaEvent(event, generation: generation)
        }) {
            context.coordinator.renderer = renderer
            context.coordinator.view = view
            view.delegate = renderer
            context.coordinator.installGestures(in: view)
        }
        return view
    }

    func updateUIView(_ view: MTKView, context: Context) {
        if let renderer = context.coordinator.renderer {
            let frameProvider: (@MainActor () -> CVPixelBuffer?)?
            if usesExternalFrames {
                frameProvider = { [weak controller, mediaGeneration, outputGeneration] in
                    guard let controller, controller.isExternalPlayback,
                          controller.transportGeneration == mediaGeneration,
                          controller.videoOutputGeneration == outputGeneration else { return nil }
                    return controller.externalVideoFrame()
                }
            } else {
                frameProvider = nil
            }
            renderer.configure(view, output: output, settings: settings, extendedRange: wantsEDR,
                               active: active, resetGeneration: resetGeneration, outputGeneration: outputGeneration,
                               mediaGeneration: mediaGeneration, externalFrameProvider: frameProvider)
            context.coordinator.setActive(active)
        } else {
            context.coordinator.reportUnavailable(generation: outputGeneration)
        }
    }

    static func dismantleUIView(_ view: MTKView, coordinator: Coordinator) {
        view.isPaused = true
        view.delegate = nil
        coordinator.stopDisplayLink()
        coordinator.renderer?.stop()
        coordinator.renderer = nil
    }

    @MainActor
    final class Coordinator: NSObject {
        private let controller: PlaybackController
        var renderer: PanoramaRenderer?
        weak var view: MTKView?
        private var displayLink: CADisplayLink?
        private var unavailableGeneration: Int?

        init(controller: PlaybackController) { self.controller = controller }

        func setActive(_ active: Bool) {
            if active, displayLink == nil {
                let link = CADisplayLink(target: self, selector: #selector(draw(_:)))
                link.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
                link.add(to: .main, forMode: .common)
                displayLink = link
            }
            displayLink?.isPaused = !active
        }

        func stopDisplayLink() {
            displayLink?.invalidate()
            displayLink = nil
        }

        @objc private func draw(_ link: CADisplayLink) {
            guard let view, let renderer else { return }
            if controller.isExternalPlayback {
                renderer.displayTick(in: view, hostTime: link.targetTimestamp, playerTime: .invalid, playerAdvances: false)
                return
            }
            let player = controller.player
            renderer.displayTick(in: view, hostTime: link.targetTimestamp, playerTime: player.currentTime(),
                                 playerAdvances: player.timeControlStatus == .playing)
        }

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
