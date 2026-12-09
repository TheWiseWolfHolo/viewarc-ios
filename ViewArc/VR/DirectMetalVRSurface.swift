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
                clock: playback.clock, viewport: playback.viewport, edrActivated: { [weak view] in
                    view?.refreshEDRHeadroom()
                }) { [weak controller, weak playback] event in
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
        view.stopObservingDisplay()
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
        private var displayObservers: [NSObjectProtocol] = []
        private var sceneGeometryObservation: NSKeyValueObservation?
        private var orientationRefresh: Task<Void, Never>?
        private var edrRefresh: Task<Void, Never>?

        deinit {
            orientationRefresh?.cancel()
            edrRefresh?.cancel()
            for observer in displayObservers { NotificationCenter.default.removeObserver(observer) }
            if !displayObservers.isEmpty {
                Task { @MainActor in UIDevice.current.endGeneratingDeviceOrientationNotifications() }
            }
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            publishConfiguration()
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            stopObservingDisplay()
            if let scene = window?.windowScene {
                let center = NotificationCenter.default
                displayObservers = [
                    center.addObserver(forName: UIDevice.orientationDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
                        MainActor.assumeIsolated { self?.deviceOrientationChanged() }
                    },
                    center.addObserver(forName: UIScreen.brightnessDidChangeNotification, object: scene.screen, queue: .main) { [weak self] _ in
                        MainActor.assumeIsolated { self?.refreshEDRHeadroom() }
                    },
                    center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
                        MainActor.assumeIsolated { self?.refreshEDRHeadroom() }
                    }
                ]
                UIDevice.current.beginGeneratingDeviceOrientationNotifications()
                if #available(iOS 26, *) {
                    sceneGeometryObservation = scene.observe(\.effectiveGeometry) { [weak self] _, _ in
                        Task { @MainActor in self?.publishConfiguration() }
                    }
                }
            }
            publishConfiguration()
        }

        func stopObservingDisplay() {
            if !displayObservers.isEmpty {
                for observer in displayObservers { NotificationCenter.default.removeObserver(observer) }
                displayObservers.removeAll()
                UIDevice.current.endGeneratingDeviceOrientationNotifications()
            }
            sceneGeometryObservation = nil
            orientationRefresh?.cancel()
            edrRefresh?.cancel()
        }

        private func deviceOrientationChanged() {
            publishConfiguration()
            if #available(iOS 26, *) { return }
            // The device notification can arrive before the interface finishes rotating.
            orientationRefresh?.cancel()
            orientationRefresh = Task { @MainActor [weak self] in
                do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
                self?.publishConfiguration()
            }
        }

        func refreshEDRHeadroom() {
            publishConfiguration()
            edrRefresh?.cancel()
            guard window != nil, metalLayer.wantsExtendedDynamicRangeContent else { return }
            edrRefresh = Task { @MainActor [weak self] in
                // Relative delays cover the ramp over the first two seconds.
                for delay in [100, 150, 250, 500, 1_000] {
                    do { try await Task.sleep(for: .milliseconds(delay)) } catch { return }
                    guard let self, self.window != nil, self.metalLayer.wantsExtendedDynamicRangeContent else { return }
                    self.publishConfiguration()
                }
            }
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
