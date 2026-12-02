import QuartzCore
import simd
import SwiftUI
import UIKit

struct MPVProjection {
    static func options(settings: VRSettings, rotation: simd_quatf, aspect: Float) -> String {
        let projection = settings.projection == .flat ? 0 : settings.projection == .vr180 ? 1 : 2
        let stereo = settings.stereo == .mono ? 0 : settings.stereo == .sideBySide ? 1 : 2
        let packing = settings.packing == .automatic ? 0 : settings.packing == .full ? 1 : 2
        let q = rotation.vector
        return ["viewarc_projection=\(projection)", "viewarc_stereo=\(stereo)", "viewarc_packing=\(packing)",
                "viewarc_eye=\(settings.eye == .left ? 0 : 1)", "viewarc_viewport_aspect=\(aspect)",
                "viewarc_fov=\(Float(settings.constrainedFieldOfView * .pi / 180))",
                "viewarc_qx=\(q.x)", "viewarc_qy=\(q.y)", "viewarc_qz=\(q.z)", "viewarc_qw=\(q.w)"].joined(separator: ",")
    }
}

final class MPVMetalLayer: CAMetalLayer {
    private let presentationLock = NSLock()
    private var onPresented: (@Sendable (CGSize) -> Void)?

    func observeFirstPresentation(_ handler: @escaping @Sendable (CGSize) -> Void) {
        presentationLock.withLock { onPresented = handler }
    }

    override func nextDrawable() -> (any CAMetalDrawable)? {
        guard let drawable = super.nextDrawable() else { return nil }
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

        override func layoutSubviews() {
            super.layoutSubviews()
            guard let screen = window?.windowScene?.screen, bounds.width > 0, bounds.height > 0 else { return }
            metalLayer.contentsScale = screen.scale
            metalLayer.drawableSize = CGSize(width: (bounds.width * screen.scale).rounded(),
                                             height: (bounds.height * screen.scale).rounded())
        }
    }

    @MainActor
    final class Coordinator: NSObject {
        let interaction: PanoramaInteraction
        private let controller: PlaybackController
        private let motion = MotionOrientation()
        weak var view: Surface?
        private var displayLink: CADisplayLink?
        private var generation = 0
        private var attachedGeneration: Int?
        private var resetGeneration: Int?
        private var motionEnabled = false

        init(controller: PlaybackController) {
            self.controller = controller
            interaction = PanoramaInteraction(controller: controller)
        }

        func configure(generation: Int, active: Bool) {
            self.generation = generation
            if active, displayLink == nil {
                // gpu-next presents the video; this display link only samples changing view/gyro parameters.
                let link = CADisplayLink(target: self, selector: #selector(updateProjection(_:)))
                link.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 30, preferred: 30)
                link.add(to: .main, forMode: .common)
                displayLink = link
            }
            displayLink?.isPaused = !active
            if !active { motion.setActive(false) }
        }

        func stop() {
            displayLink?.invalidate()
            displayLink = nil
            motion.setActive(false)
        }

        @objc private func updateProjection(_: CADisplayLink) {
            guard let view, let scene = view.window?.windowScene else { return }
            let size = view.metalLayer.drawableSize
            guard size.width > 1, size.height > 1 else { return }
            let settings = controller.vrSettings
            let usesMotion = settings.projection != .flat && settings.motionEnabled
            if resetGeneration != controller.resetGeneration || (motionEnabled && !usesMotion) {
                resetGeneration = controller.resetGeneration
                motion.reset()
            }
            motionEnabled = usesMotion
            motion.setActive(usesMotion)
            var rotation = ProjectionMath.orientation(yaw: settings.constrainedYaw, pitch: settings.constrainedPitch)
            if usesMotion {
                let orientation: UIInterfaceOrientation
                if #available(iOS 26, *) { orientation = scene.effectiveGeometry.interfaceOrientation }
                else { orientation = scene.interfaceOrientation }
                rotation = rotation * motion.orientation(for: orientation)
            }
            if settings.projection == .vr180 { rotation = PanoramaHemisphere.inFront(rotation) }
            let parameters = MPVProjection.options(settings: settings, rotation: rotation, aspect: Float(size.width / size.height))
            if attachedGeneration != generation {
                attachedGeneration = generation
                controller.attachMPVSurface(view.metalLayer, generation: generation, projection: parameters)
            } else {
                controller.updateMPVProjection(parameters, generation: generation)
            }
        }
    }
}
