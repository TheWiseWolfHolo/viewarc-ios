import QuartzCore
import simd
import SwiftUI
import UIKit

struct MPVProjection {
    let settings: VRSettings
    let rotation: simd_quatf
    let aspect: Float
    let fieldOfView: Double

    static let settingsKeys = ["viewarc_projection", "viewarc_stereo", "viewarc_packing", "viewarc_eye", "viewarc_display",
                               "viewarc_eye_swap", "viewarc_flip_x", "viewarc_flip_y", "viewarc_flat_fill", "viewarc_ipd",
                               "viewarc_k1", "viewarc_k2", "viewarc_fisheye_half_fov", "viewarc_fisheye_circle_scale",
                               "viewarc_fisheye_feather", "viewarc_fisheye_curve", "viewarc_fisheye_aspect_mode",
                               "viewarc_fisheye_offset_x", "viewarc_fisheye_offset_y", "viewarc_fisheye_eye_x",
                               "viewarc_fisheye_eye_y", "viewarc_fisheye_poly_linear", "viewarc_fisheye_poly_cubic",
                               "viewarc_cube_padding"]
    static let viewportKeys = ["viewarc_viewport_aspect", "viewarc_fov", "viewarc_qx", "viewarc_qy", "viewarc_qz", "viewarc_qw"]
    static let keys = settingsKeys + viewportKeys + ["viewarc_plane_mode"]

    var settingsValues: [String] {
        let lens = settings.fisheye
        let params = settings.projectionParameters
        let offsets = lens.shaderOffsets
        let poly = lens.shaderPolynomial
        return [String(settings.projection.shaderValue), String(settings.stereo.shaderValue), String(settings.packing.shaderValue),
                String(settings.eye.shaderValue), settings.display == .headset ? "1" : "0", settings.eyeSwap ? "1" : "0",
                settings.horizontalFlip ? "1" : "0", settings.verticalFlip ? "1" : "0", String(settings.flatFill.shaderValue),
                String(settings.constrainedIPDShift), String(settings.constrainedDistortionK1), String(settings.constrainedDistortionK2),
                String(params.x), String(params.y), String(params.z), String(lens.curve.rawValue), String(lens.aspectMode.rawValue),
                String(offsets.x), String(offsets.y), String(offsets.z), String(offsets.w), String(poly.x), String(poly.z),
                String(params.w)]
    }

    var viewportValues: [String] {
        let q = rotation.vector
        return [String(aspect), String(Float(fieldOfView * .pi / 180)), String(q.x), String(q.y), String(q.z), String(q.w)]
    }

    func layoutChanged(from other: MPVProjection) -> Bool {
        // Compare only shader uniforms. Input controls affect the pose sampled below.
        abs(aspect - other.aspect) >= 0.0001
            || settings.projection != other.settings.projection
            || settings.stereo != other.settings.stereo
            || settings.packing != other.settings.packing
            || settings.eye != other.settings.eye
            || settings.renderFlags != other.settings.renderFlags
            || settings.flatFill != other.settings.flatFill
            || settings.cubePadding != other.settings.cubePadding
            || settings.constrainedIPDShift != other.settings.constrainedIPDShift
            || settings.constrainedDistortionK1 != other.settings.constrainedDistortionK1
            || settings.constrainedDistortionK2 != other.settings.constrainedDistortionK2
            || (settings.projection.isFisheye && settings.fisheye != other.settings.fisheye)
    }

    func poseChanged(from other: MPVProjection, playing: Bool) -> Bool {
        if abs(fieldOfView - other.fieldOfView) >= (playing ? 0.12 : 0.001) { return true }
        guard playing else { return VRViewportMotion.rotationChanged(rotation, other.rotation) }
        // Coalesce subpixel gyro motion without losing the eventual accumulated pose.
        let current = simd_normalize(SIMD4<Double>(rotation.vector))
        let prior = simd_normalize(SIMD4<Double>(other.rotation.vector))
        let halfAngle = 0.35 * Double.pi / 360
        return abs(simd_dot(current, prior)) < cos(halfAngle)
    }
}

struct MPVRefreshEstimator {
    private(set) var requestedRate = 0
    private var observedRate = 0
    private var alternateFrames = 0

    mutating func sample(screenMaximum: Int, lowPower: Bool, interval: TimeInterval) -> Int {
        let maximum = max(1, min(screenMaximum, lowPower ? 60 : 120))
        if maximum != requestedRate {
            requestedRate = maximum
            observedRate = maximum
            alternateFrames = 0
        }
        guard maximum >= 90, interval.isFinite, interval > 0 else { return observedRate }
        let rate = 1 / interval
        let candidate: Int
        if abs(rate - Double(maximum)) <= Double(maximum) * 0.1 { candidate = maximum }
        else if abs(rate - 60) <= 6 { candidate = 60 }
        else { alternateFrames = 0; return observedRate }
        if candidate == observedRate { alternateFrames = 0 }
        else if alternateFrames >= 11 {
            observedRate = candidate
            alternateFrames = 0
        } else {
            alternateFrames += 1
        }
        return observedRate
    }
}

final class MPVMetalLayer: CAMetalLayer {
    private let presentationLock = NSLock()
    private var onPresented: (@Sendable (CGSize) -> Void)?
    private var applicationIsActive = false
    private var viewportDrawableSize = CGSize.zero
    private var observers: [any NSObjectProtocol] = []

    @MainActor
    func setViewportDrawableSize(_ size: CGSize) {
        presentationLock.withLock { viewportDrawableSize = size }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        super.drawableSize = size
        CATransaction.commit()
    }

    override var drawableSize: CGSize {
        get {
            let size = super.drawableSize
            guard size.width == 1, size.height == 1 else { return size }
            // MoltenVK uses a 1×1 drawable to drain a retiring swapchain.
            // MPVKit re-reads the layer size when the video output is rebuilt.
            let viewport = presentationLock.withLock { viewportDrawableSize }
            return viewport == .zero ? size : viewport
        }
        set { super.drawableSize = newValue }
    }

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
            if size.width <= 1 || size.height <= 1 { return drawable }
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
    let settings: VRSettings
    let resetGeneration: Int

    func makeCoordinator() -> Coordinator { Coordinator(controller: controller) }

    func makeUIView(context: Context) -> Surface {
        let view = Surface()
        view.metalLayer.observeApplicationState()
        view.metalLayer.framebufferOnly = true
        view.backgroundColor = .black
        context.coordinator.view = view
        view.onLayoutChanged = { [weak coordinator = context.coordinator] in coordinator?.scheduleFrame() }
        return view
    }

    func updateUIView(_ view: Surface, context: Context) {
        context.coordinator.configure(generation: generation, active: active, settings: settings, resetGeneration: resetGeneration)
    }

    static func dismantleUIView(_ view: Surface, coordinator: Coordinator) { coordinator.stop() }

    final class Surface: UIView {
        override class var layerClass: AnyClass { MPVMetalLayer.self }
        var metalLayer: MPVMetalLayer { layer as! MPVMetalLayer }
        var supportsEDR: Bool { (window?.windowScene?.screen.potentialEDRHeadroom ?? 1) > 1 }
        var supportsWideGamut: Bool { traitCollection.displayGamut == .P3 }
        var onLayoutChanged: (() -> Void)?
        private(set) var viewportSize = CGSize.zero
        private var previousEDR: Bool?
        private var previousWideGamut: Bool?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            setNeedsLayout()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            guard let screen = window?.windowScene?.screen, bounds.width > 0, bounds.height > 0 else { return }
            let size = CGSize(width: (bounds.width * screen.scale).rounded(), height: (bounds.height * screen.scale).rounded())
            let sizeChanged = viewportSize != size
            if sizeChanged || metalLayer.contentsScale != screen.scale {
                viewportSize = size
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                metalLayer.contentsScale = screen.scale
                CATransaction.commit()
            }
            let displayChanged = previousEDR != supportsEDR || previousWideGamut != supportsWideGamut
            if displayChanged {
                previousEDR = supportsEDR
                previousWideGamut = supportsWideGamut
                metalLayer.wantsExtendedDynamicRangeContent = supportsEDR
                if !supportsEDR {
                    metalLayer.colorspace = CGColorSpace(name: supportsWideGamut ? CGColorSpace.displayP3 : CGColorSpace.sRGB)
                }
            }
            if sizeChanged || displayChanged { onLayoutChanged?() }
        }
    }

    @MainActor
    final class Coordinator: NSObject {
        private let controller: PlaybackController
        weak var view: Surface?
        private var displayLink: CADisplayLink?
        private var generation = 0
        private var attachedGeneration: Int?
        private var attachedViewportSize = CGSize.zero
        private var pendingResize: (size: CGSize, firstTimestamp: CFTimeInterval)?
        private var settings = VRSettings()
        private var resetGeneration = 0
        private var active = false
        private var lastExtendedDisplay: Bool?
        private var lastWideDisplay: Bool?
        private var refresh = MPVRefreshEstimator()
        private var lastReportedRefreshRate: Int?
        private var previousTimestamp: CFTimeInterval?

        init(controller: PlaybackController) {
            self.controller = controller
        }

        func configure(generation: Int, active: Bool, settings: VRSettings, resetGeneration: Int) {
            let needsFrame = attachedGeneration != generation || active != self.active
                || settings != self.settings || resetGeneration != self.resetGeneration
            self.generation = generation
            self.settings = settings
            self.resetGeneration = resetGeneration
            self.active = active
            if active, displayLink == nil {
                // gpu-next owns presentation. This link samples viewport inputs and refresh timing.
                let link = CADisplayLink(target: self, selector: #selector(updateProjection(_:)))
                link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
                link.add(to: .main, forMode: .common)
                displayLink = link
            }
            if active {
                if settings.usesMetal || needsFrame { scheduleFrame() }
            } else {
                displayLink?.isPaused = true
                previousTimestamp = nil
                pendingResize = nil
                VRStateController.shared.stop(owner: self)
            }
        }

        func scheduleFrame() {
            if active, let displayLink, displayLink.isPaused { displayLink.isPaused = false }
        }

        func stop() {
            displayLink?.invalidate()
            displayLink = nil
            VRStateController.shared.stop(owner: self)
        }

        @objc private func updateProjection(_ link: CADisplayLink) {
            guard let view, let scene = view.window?.windowScene else { return }
            let size = view.viewportSize
            guard size.width > 1, size.height > 1 else { return }
            if attachedGeneration != generation {
                view.metalLayer.setViewportDrawableSize(size)
            } else if attachedViewportSize != size {
                if pendingResize?.size != size {
                    pendingResize = (size, link.timestamp)
                }
                // Rotation and iPad window resizing can publish several intermediate sizes.
                guard let pendingResize, link.timestamp - pendingResize.firstTimestamp >= 0.12 else {
                    previousTimestamp = nil
                    return
                }
                controller.resizeMPVSurface(to: size, generation: generation)
            }
            pendingResize = nil
            attachedViewportSize = size
            let orientation: UIInterfaceOrientation
            if #available(iOS 26, *) { orientation = scene.effectiveGeometry.interfaceOrientation }
            else { orientation = scene.interfaceOrientation }
            let currentInterval = link.targetTimestamp - link.timestamp
            let observedInterval = previousTimestamp.map { link.timestamp - $0 } ?? currentInterval
            previousTimestamp = link.timestamp
            let previousRequestedRate = refresh.requestedRate
            let displayFPS = refresh.sample(screenMaximum: scene.screen.maximumFramesPerSecond,
                                            lowPower: ProcessInfo.processInfo.isLowPowerModeEnabled, interval: observedInterval)
            if refresh.requestedRate != previousRequestedRate {
                let maximum = Float(refresh.requestedRate)
                link.preferredFrameRateRange = CAFrameRateRange(minimum: min(60, maximum), maximum: maximum, preferred: maximum)
            }
            let aspect = Float(size.width / size.height)
            let frame = VRStateController.shared.frame(settings: settings, interface: orientation, owner: self,
                                                        resetGeneration: resetGeneration,
                                                        targetTimestamp: link.targetTimestamp, frameInterval: observedInterval)
            let parameters = MPVProjection(settings: settings, rotation: frame.rotation, aspect: aspect, fieldOfView: frame.fieldOfView)
            let extended = view.supportsEDR
            let wide = view.supportsWideGamut
            if attachedGeneration != generation {
                attachedGeneration = generation
                controller.attachMPVSurface(view.metalLayer, generation: generation, projection: parameters,
                                            displayFPS: displayFPS, extendedDisplay: extended, wideDisplay: wide)
                lastReportedRefreshRate = displayFPS
            } else {
                if lastReportedRefreshRate != displayFPS {
                    lastReportedRefreshRate = displayFPS
                    controller.updateMPVRefreshRate(displayFPS, generation: generation)
                }
                controller.updateMPVProjection(parameters, generation: generation, timestamp: link.targetTimestamp)
            }
            if lastExtendedDisplay != extended || lastWideDisplay != wide {
                lastExtendedDisplay = extended
                lastWideDisplay = wide
                controller.updateMPVDisplay(extended: extended, wideGamut: wide, generation: generation)
            }
            if !settings.usesMetal {
                previousTimestamp = nil
                link.isPaused = true
            }
        }
    }
}
