import Metal
import QuartzCore
import SwiftUI
import UIKit

struct DirectMetalVRSurface: UIViewRepresentable {
    let playback: NativeVRPlayback
    let controller: PlaybackController
    let generation: Int
    let active: Bool
    let settings: VRSettings
    let audioDelay: Double
    let caption: (String, SubtitlePreferences, Bool)?

    func makeUIView(context: Context) -> Surface {
        let view = Surface()
        let layer = view.metalLayer
        layer.maximumDrawableCount = 3
        layer.framebufferOnly = true
        layer.presentsWithTransaction = false
        layer.isOpaque = true
        layer.backgroundColor = UIColor.black.cgColor
        if let device = MTLCreateSystemDefaultDevice() {
            layer.device = device
            view.renderer = DirectMetalVRRenderer(layer: layer, device: device, worker: playback.worker,
                clock: playback.clock, viewport: playback.viewport) { [weak controller, weak playback] event in
                    guard let playback else { return }
                    controller?.directMetalEvent(event, playback: playback, generation: generation)
                }
        }
        if let renderer = view.renderer {
            renderer.start()
        } else {
            Task { @MainActor [weak controller, weak playback] in
                guard let playback else { return }
                controller?.directMetalEvent(.issue(.metalUnavailable), playback: playback, generation: generation)
            }
        }
        return view
    }

    func updateUIView(_ view: Surface, context: Context) {
        view.active = active
        view.settings = settings
        view.audioDelay = audioDelay.isFinite ? audioDelay : 0
        view.publishConfiguration()
        if let (text, preferences, italic) = caption {
            view.renderer?.setCaption(text, preferences: preferences, italic: italic)
        } else {
            view.renderer?.setCaption("", preferences: controller.subtitles.preferences, italic: false)
        }
    }

    static func dismantleUIView(_ view: Surface, coordinator: ()) {
        view.renderer?.stop()
        view.renderer = nil
    }

    final class Surface: UIView {
        override class var layerClass: AnyClass { CAMetalLayer.self }
        var metalLayer: CAMetalLayer { layer as! CAMetalLayer }
        var renderer: DirectMetalVRRenderer?
        var active = false
        var settings = VRSettings()
        var audioDelay = 0.0

        override func layoutSubviews() {
            super.layoutSubviews()
            publishConfiguration()
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            publishConfiguration()
        }

        func publishConfiguration() {
            let scene = window?.windowScene
            let orientation: UIInterfaceOrientation
            if let scene {
                if #available(iOS 26, *) { orientation = scene.effectiveGeometry.interfaceOrientation }
                else { orientation = scene.interfaceOrientation }
            } else {
                orientation = .unknown
            }
            let screen = scene?.screen
            let scale = screen?.nativeScale ?? traitCollection.displayScale
            let size = CGSize(width: (bounds.width * scale).rounded(), height: (bounds.height * scale).rounded())
            renderer?.configure(.init(active: active && window != nil, drawableSize: size,
                orientation: orientation, supportsEDR: (screen?.potentialEDRHeadroom ?? 1) > 1,
                wideGamut: traitCollection.displayGamut == .P3, edrHeadroom: Float(screen?.currentEDRHeadroom ?? 1),
                settings: settings, audioDelay: audioDelay))
        }
    }
}
