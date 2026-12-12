import AVFoundation
import CoreVideo
import MetalKit
import QuartzCore
import SwiftUI
import UIKit

struct PlaybackSurface: View {
    let controller: PlaybackController
    var nativeLayer: (@MainActor (AVPlayerLayer?) -> Void)? = nil
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        ZStack(alignment: .bottom) {
            Color.black
            if let playback = controller.directMetalPlayback {
                DirectMetalVRSurface(playback: playback, controller: controller, generation: controller.transportGeneration,
                    active: scenePhase != .background, settings: controller.vrSettings, audioDelay: controller.audioDelay,
                    caption: worldSubtitle)
                    .id(controller.transportGeneration)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if controller.isExternalPlayback {
                MPVPlaybackSurface(controller: controller, active: scenePhase == .active,
                                   generation: controller.transportGeneration, settings: controller.vrSettings,
                                   resetGeneration: controller.resetGeneration)
                    .id(controller.transportGeneration)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                NativePlaybackView(player: controller.allowsNativeVideoSurface ? controller.player : nil,
                                   fill: controller.vrSettings.flatFill,
                                   generation: controller.transportGeneration, onLayer: nativeLayer) { [weak controller] ready, generation in
                    controller?.nativeVideoLayerReady(ready, generation: generation)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            if !controller.isExternalPlayback, !controller.hasDirectMetalPlayback, controller.showsPanoramaSurface {
                MetalPlaybackView(controller: controller, active: scenePhase != .background,
                                  output: controller.videoOutput,
                                  settings: controller.vrSettings,
                                  wantsEDR: controller.wantsEDR, resetGeneration: controller.resetGeneration,
                                  outputGeneration: controller.videoOutputGeneration,
                                  mediaGeneration: controller.transportGeneration,
                                  worldSubtitle: worldSubtitle)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private var drawsWorldSubtitle: Bool {
        controller.vrSettings.projection != .flat && controller.vrSettings.display != .headset
            && controller.subtitles.preferences.presentation == .world
    }

    private var worldSubtitle: (String, SubtitlePreferences, Bool)? {
        drawsWorldSubtitle ? (controller.displayedSubtitleText, controller.subtitles.preferences, controller.displayedSubtitleIsItalic) : nil
    }
}

private struct NativePlaybackView: UIViewRepresentable {
    let player: AVPlayer?
    let fill: VRFlatFill
    private var gravity: AVLayerVideoGravity {
        switch fill {
        case .fill: .resizeAspectFill
        case .stretch: .resize
        default: .resizeAspect
        }
    }
    let generation: Int
    let onLayer: (@MainActor (AVPlayerLayer?) -> Void)?
    let onReady: @MainActor (Bool, Int) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onReady: onReady, onLayer: onLayer) }

    func makeUIView(context: Context) -> NativeVideoView {
        let view = NativeVideoView()
        view.videoLayer.player = player
        view.videoLayer.videoGravity = gravity
        return view
    }

    func updateUIView(_ view: NativeVideoView, context: Context) {
        if view.videoLayer.videoGravity != gravity { view.videoLayer.videoGravity = gravity }
        if view.videoLayer.player !== player { view.videoLayer.player = player }
        context.coordinator.observe(view.videoLayer, generation: generation)
        context.coordinator.onLayer?(view.videoLayer)
    }

    static func dismantleUIView(_ view: NativeVideoView, coordinator: Coordinator) {
        coordinator.stop()
        coordinator.onLayer?(nil)
        view.videoLayer.player = nil
    }

    @MainActor
    final class Coordinator {
        private let onReady: @MainActor (Bool, Int) -> Void
        let onLayer: (@MainActor (AVPlayerLayer?) -> Void)?
        private var token: NSKeyValueObservation?
        private var generation: Int?

        init(onReady: @escaping @MainActor (Bool, Int) -> Void, onLayer: (@MainActor (AVPlayerLayer?) -> Void)?) {
            self.onReady = onReady
            self.onLayer = onLayer
        }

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
    let settings: VRSettings
    let wantsEDR: Bool
    let resetGeneration: Int
    let outputGeneration: Int
    let mediaGeneration: Int
    let worldSubtitle: (String, SubtitlePreferences, Bool)?

    func makeCoordinator() -> Coordinator { Coordinator(controller: controller) }

    func makeUIView(context: Context) -> MTKView {
        let device = MTLCreateSystemDefaultDevice()
        let view = MTKView(frame: .zero, device: device)
        view.clearColor = MTLClearColorMake(0, 0, 0, 1)
        view.backgroundColor = .black
        view.isOpaque = true
        view.layer.isOpaque = true
        view.enableSetNeedsDisplay = false
        view.isPaused = true
        if let device, let renderer = PanoramaRenderer(device: device, onEvent: { [weak controller] event, generation in
            controller?.panoramaEvent(event, generation: generation)
        }) {
            context.coordinator.renderer = renderer
            context.coordinator.view = view
            view.delegate = renderer
        }
        return view
    }

    func updateUIView(_ view: MTKView, context: Context) {
        if let renderer = context.coordinator.renderer {
            renderer.configure(view, output: output, settings: settings, extendedRange: wantsEDR,
                               active: active, resetGeneration: resetGeneration, outputGeneration: outputGeneration,
                               mediaGeneration: mediaGeneration, worldSubtitle: worldSubtitle)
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
        private var previousTimestamp: CFTimeInterval?
        private var unavailableGeneration: Int?

        init(controller: PlaybackController) {
            self.controller = controller
        }

        func setActive(_ active: Bool) {
            if active, displayLink == nil {
                let link = CADisplayLink(target: self, selector: #selector(draw(_:)))
                link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
                link.add(to: .main, forMode: .common)
                displayLink = link
            }
            displayLink?.isPaused = !active
            if !active { previousTimestamp = nil }
        }

        func stopDisplayLink() {
            displayLink?.invalidate()
            displayLink = nil
            previousTimestamp = nil
        }

        @objc private func draw(_ link: CADisplayLink) {
            guard let view, let renderer else { return }
            let player = controller.player
            let frameInterval = previousTimestamp.map { link.timestamp - $0 } ?? (link.targetTimestamp - link.timestamp)
            previousTimestamp = link.timestamp
            renderer.displayTick(in: view, hostTime: link.targetTimestamp, frameInterval: frameInterval, player: player)
        }

        func reportUnavailable(generation: Int) {
            guard unavailableGeneration != generation else { return }
            unavailableGeneration = generation
            Task { @MainActor [weak controller] in controller?.panoramaEvent(.issue(.metalUnavailable), generation: generation) }
        }
    }
}
