import QuartzCore
import simd
import SwiftUI
import UIKit

struct MPVProjection {
    static func options(settings: VRSettings, rotation: simd_quatf, aspect: Float) -> String {
        let q = rotation.vector
        return (settings.gpuOptions + ["viewarc_viewport_aspect=\(aspect)",
                "viewarc_fov=\(Float(settings.constrainedFieldOfView * .pi / 180))",
                "viewarc_qx=\(q.x)", "viewarc_qy=\(q.y)", "viewarc_qz=\(q.z)", "viewarc_qw=\(q.w)"]).joined(separator: ",")
    }
}

final class MPVMetalLayer: CAMetalLayer {
    private let presentationLock = NSLock()
    private var onPresented: (@Sendable (CGSize) -> Void)?
    private var applicationIsActive = false
    private var observers: [any NSObjectProtocol] = []

    @MainActor
    func observeApplicationState() {
        setApplicationActive(UIApplication.shared.applicationState == .active)
        let center = NotificationCenter.default
        for name in [UIApplication.willResignActiveNotification, UIApplication.didEnterBackgroundNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.setApplicationActive(false)
            })
        }
        observers.append(center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            self?.setApplicationActive(true)
        })
    }

    private func setApplicationActive(_ active: Bool) { presentationLock.withLock { applicationIsActive = active } }

    deinit {
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
    }

    func observeFirstPresentation(_ handler: @escaping @Sendable (CGSize) -> Void) {
        presentationLock.withLock { onPresented = handler }
    }

    override func nextDrawable() -> (any CAMetalDrawable)? {
        guard presentationLock.withLock({ applicationIsActive }), let drawable = super.nextDrawable(),
              presentationLock.withLock({ applicationIsActive }) else { return nil }
#if !targetEnvironment(simulator)
        if presentationLock.withLock({ onPresented != nil }) {
            let size = CGSize(width: CGFloat(drawable.texture.width), height: CGFloat(drawable.texture.height))
            drawable.addPresentedHandler { [weak self] presented in
                guard presented.presentedTime > 0, let self else { return }
                let handler = self.presentationLock.withLock {
                    let handler = self.onPresented
                    self.onPresented = nil
                    return handler
                }
                handler?(size)
            }
        }
#endif
        return drawable
    }

    override var drawableSize: CGSize {
        get { super.drawableSize }
        set {
            // The swapchain uses a temporary 1×1 drawable while draining. Keep the drawable sized to the view.
            if newValue.width > 1, newValue.height > 1 { super.drawableSize = newValue }
        }
    }

    override var wantsExtendedDynamicRangeContent: Bool {
        get { super.wantsExtendedDynamicRangeContent }
        set {
            if Thread.isMainThread {
                super.wantsExtendedDynamicRangeContent = newValue
            } else {
                DispatchQueue.main.async { [weak self] in self?.wantsExtendedDynamicRangeContent = newValue }
            }
        }
    }
}

struct MPVPlaybackSurface: UIViewRepresentable {
    let controller: PlaybackController
    let active: Bool
    let generation: Int

    func makeCoordinator() -> Coordinator { Coordinator(controller: controller) }

    func makeUIView(context: Context) -> Surface {
        let view = Surface()
        view.metalLayer.observeApplicationState()
        view.metalLayer.framebufferOnly = true
        view.backgroundColor = .black
        context.coordinator.view = view
        context.coordinator.interaction.installGestures(in: view)
        return view
    }

    func updateUIView(_ view: Surface, context: Context) {
        context.coordinator.configure(generation: generation, active: active)
    }

    static func dismantleUIView(_ view: Surface, coordinator: Coordinator) { coordinator.stop() }

    final class Surface: UIView {
        override class var layerClass: AnyClass { MPVMetalLayer.self }
        var metalLayer: MPVMetalLayer { layer as! MPVMetalLayer }
        var supportsEDR: Bool { (window?.windowScene?.screen.potentialEDRHeadroom ?? 1) > 1 }
        var supportsWideGamut: Bool { traitCollection.displayGamut == .P3 }
        private var previousEDR: Bool?
        private var previousWideGamut: Bool?

        override func layoutSubviews() {
            super.layoutSubviews()
            guard let screen = window?.windowScene?.screen, bounds.width > 0, bounds.height > 0 else { return }
            metalLayer.contentsScale = screen.scale
            let size = CGSize(width: (bounds.width * screen.scale).rounded(), height: (bounds.height * screen.scale).rounded())
            if metalLayer.drawableSize != size { metalLayer.drawableSize = size }
            if previousEDR != supportsEDR || previousWideGamut != supportsWideGamut {
                previousEDR = supportsEDR
                previousWideGamut = supportsWideGamut
                metalLayer.wantsExtendedDynamicRangeContent = supportsEDR
                if !supportsEDR {
                    metalLayer.colorspace = CGColorSpace(name: supportsWideGamut ? CGColorSpace.displayP3 : CGColorSpace.sRGB)
                }
            }
        }
    }

    @MainActor
    final class Coordinator: NSObject {
        let interaction: PanoramaInteraction
        private let controller: PlaybackController
        weak var view: Surface?
        private var displayLink: CADisplayLink?
        private var generation = 0
        private var attachedGeneration: Int?
        private var lastExtendedDisplay: Bool?
        private var lastWideDisplay: Bool?

        init(controller: PlaybackController) {
            self.controller = controller
            interaction = PanoramaInteraction(controller: controller)
        }

        func configure(generation: Int, active: Bool) {
            self.generation = generation
            let needsProjectionUpdates = controller.vrSettings.usesMetal
            if active { renderCurrentView() }
            if active, displayLink == nil {
                // gpu-next presents the video; this display link only samples changing view/gyro parameters.
                let link = CADisplayLink(target: self, selector: #selector(updateProjection(_:)))
                link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
                link.add(to: .main, forMode: .common)
                displayLink = link
            }
            displayLink?.isPaused = !active || (!needsProjectionUpdates && attachedGeneration == generation)
            if !active { VRStateController.shared.stop(owner: self) }
        }

        func stop() {
            displayLink?.invalidate()
            displayLink = nil
            VRStateController.shared.stop(owner: self)
        }

        @objc private func updateProjection(_: CADisplayLink) { renderCurrentView() }

        private func renderCurrentView() {
            guard let view, let scene = view.window?.windowScene else { return }
            let size = view.metalLayer.drawableSize
            guard size.width > 1, size.height > 1 else { return }
            let settings = controller.vrSettings
            let orientation: UIInterfaceOrientation
            if #available(iOS 26, *) { orientation = scene.effectiveGeometry.interfaceOrientation }
            else { orientation = scene.interfaceOrientation }
            let rotation = VRStateController.shared.rotation(settings: settings, interface: orientation,
                                                             owner: self, resetGeneration: controller.resetGeneration,
                                                             viewportAspect: Double(size.width / size.height))
            let parameters = MPVProjection.options(settings: settings, rotation: rotation, aspect: Float(size.width / size.height))
            if attachedGeneration != generation {
                attachedGeneration = generation
                controller.attachMPVSurface(view.metalLayer, generation: generation, projection: parameters,
                                            extendedDisplay: view.supportsEDR, wideDisplay: view.supportsWideGamut)
            } else {
                controller.updateMPVProjection(parameters, generation: generation)
            }
            let extended = view.supportsEDR
            let wide = view.supportsWideGamut
            if lastExtendedDisplay != extended || lastWideDisplay != wide {
                lastExtendedDisplay = extended
                lastWideDisplay = wide
                controller.updateMPVDisplay(extended: extended, wideGamut: wide, generation: generation)
            }
            if !settings.usesMetal { displayLink?.isPaused = true }
        }
    }
}
