import UIKit
import simd

struct SpatialView: Codable, Sendable, Equatable {
    let yaw: Double
    let pitch: Double
    let fieldOfView: Double
    let subtitleYaw: Float
}

struct VRViewportMotion {
    private var pendingRotations: [SIMD2<Double>] = []
    private var previousInput = SIMD2<Double>.zero
    private(set) var previousView = SIMD2<Double>.zero
    private(set) var hasView = false
    private var previousRoll = 0.0
    private var velocity = SIMD2<Double>.zero
    private var baseFieldOfView: Double?
    private var zoomFieldOfView: Double?

    mutating func fieldOfView(base: Double) -> Double {
        if baseFieldOfView != base {
            baseFieldOfView = base
            zoomFieldOfView = nil
        }
        return zoomFieldOfView ?? base
    }

    mutating func zoom(scale: Double, base: Double) {
        guard scale.isFinite, scale > 0 else { return }
        let tangent = tan(fieldOfView(base: base) * .pi / 360)
        zoomFieldOfView = min(115, max(35, 360 / .pi * atan(tangent / scale)))
    }

    mutating func rotate(yaw: Double, pitch: Double) {
        guard yaw.isFinite, pitch.isFinite else { return }
        pendingRotations.append(SIMD2(yaw, pitch))
    }

    mutating func startInertia(_ angularVelocity: SIMD2<Double>) {
        guard angularVelocity.x.isFinite, angularVelocity.y.isFinite else { return }
        let speed = simd_length(angularVelocity)
        velocity = angularVelocity * (4 / max(4, speed))
    }

    mutating func stopInertia() { velocity = .zero }

    mutating func touchAngles(horizontal: Double, vertical: Double, height: Double, settings: VRSettings) -> SIMD2<Double> {
        let tangent = tan(fieldOfView(base: settings.constrainedFieldOfView) * .pi / 360)
        let scale = 2 * tangent * settings.constrainedSensitivity / height
        let rollCos = cos(previousRoll)
        let rollSin = sin(previousRoll)
        let yawTangent = -horizontal * rollCos - vertical * rollSin
        let pitchTangent = -horizontal * rollSin + vertical * rollCos
        // Yaw moves the centre less at high elevation; limit amplification as it approaches the pole.
        return SIMD2(yawTangent / max(0.35, cos(previousView.y)), pitchTangent) * scale
    }

    mutating func advanceInertia(interval: TimeInterval) {
        guard interval.isFinite, interval > 0, simd_length_squared(velocity) >= 0.015 * 0.015 else {
            stopInertia()
            return
        }
        let dt = min(interval, 0.05)
        let decay = exp(-6 * dt)
        let delta = velocity * (-expm1(-6 * dt) / 6)
        rotate(yaw: delta.x, pitch: delta.y)
        velocity *= decay
    }

    mutating func angles(device: SIMD2<Double>, tilt: Double, yawLimit: Double?, roll: Double = 0) -> SIMD2<Double> {
        let input = SIMD2(device.x, device.y + tilt)
        let limits = SIMD2(yawLimit ?? .infinity, .pi / 2)
        var view = simd_clamp(previousView + (input - previousInput), -limits, limits)
        for delta in pendingRotations {
            view = simd_clamp(view + delta, -limits, limits)
        }
        pendingRotations.removeAll(keepingCapacity: true)
        if yawLimit == nil { view.x = view.x.remainder(dividingBy: 2 * .pi) }
        if (view.x == limits.x && velocity.x > 0) || (view.x == -limits.x && velocity.x < 0) { velocity.x = 0 }
        if (view.y == limits.y && velocity.y > 0) || (view.y == -limits.y && velocity.y < 0) { velocity.y = 0 }
        previousInput = input
        previousRoll = roll
        previousView = view
        hasView = true
        return view
    }

    func snapshot(subtitleYaw: Float, base: Double) -> SpatialView {
        SpatialView(yaw: previousView.x, pitch: previousView.y,
                    fieldOfView: zoomFieldOfView ?? base, subtitleYaw: subtitleYaw)
    }

    mutating func restore(_ view: SpatialView, base: Double, tilt: Double) {
        recenter()
        previousView = SIMD2(view.yaw, view.pitch)
        hasView = true
        baseFieldOfView = base
        zoomFieldOfView = min(115, max(35, view.fieldOfView))
        resetDeviceInput(tilt: tilt)
    }

    mutating func resetDeviceInput(tilt: Double) {
        previousInput = SIMD2(0, tilt)
    }

    mutating func recenter() {
        pendingRotations.removeAll(keepingCapacity: true)
        previousInput = .zero
        previousView = .zero
        hasView = false
        previousRoll = 0
        stopInertia()
    }

    static func rotationChanged(_ a: simd_quatf, _ b: simd_quatf) -> Bool {
        // A Float dot product rounds away the angular difference near 1. q and -q represent the same pose.
        let a = simd_normalize(SIMD4<Double>(a.vector))
        let b = simd_normalize(SIMD4<Double>(b.vector))
        return 1 - abs(simd_dot(a, b)) >= 1e-8
    }
}

@MainActor
final class VRStateController {
    struct Frame {
        let rotation: simd_quatf
        let fieldOfView: Double
        let subtitleAnchorYaw: Float

        func isDifferent(from other: Frame) -> Bool {
            abs(fieldOfView - other.fieldOfView) >= 0.001 || subtitleAnchorYaw != other.subtitleAnchorYaw
                || VRViewportMotion.rotationChanged(rotation, other.rotation)
        }
    }

    private final class FrameObserver {
        weak var owner: AnyObject?
        let handler: @MainActor (Frame) -> Void

        init(owner: AnyObject, handler: @escaping @MainActor (Frame) -> Void) {
            self.owner = owner
            self.handler = handler
        }
    }

    static let shared = VRStateController()
    var directViewport: DirectVRViewport?

    private var current = Frame(rotation: ProjectionMath.orientation(yaw: 0, pitch: 0), fieldOfView: 80, subtitleAnchorYaw: 0)
    private(set) var subtitleAnchorYaw: Float = 0
    private let motion = MotionOrientation.Tracker()
    private var viewport = VRViewportMotion()
    private var sensorOwners: Set<ObjectIdentifier> = []
    private var renderOwners: Set<ObjectIdentifier> = []
    private var observers: [ObjectIdentifier: FrameObserver] = [:]
    private var resetGeneration: Int?
    private var usedDeviceMotion = false
    private var lastTilt = 0.0

    func frame(settings: VRSettings, interface: UIInterfaceOrientation, owner: AnyObject,
               resetGeneration: Int, targetTimestamp: TimeInterval, frameInterval: TimeInterval) -> Frame {
        if resetGeneration != self.resetGeneration {
            self.resetGeneration = resetGeneration
            recenter()
        }
        let identifier = ObjectIdentifier(owner)
        renderOwners.insert(identifier)
        let motionEnabled = settings.projection != .flat && settings.motionEnabled
        if motionEnabled { sensorOwners.insert(identifier) }
        else { sensorOwners.remove(identifier) }
        motion.setActive(!sensorOwners.isEmpty)
        let fieldOfView = viewport.fieldOfView(base: settings.constrainedFieldOfView)
        let tilt = settings.constrainedTiltOffset * .pi / 180
        lastTilt = tilt
        if !motionEnabled, usedDeviceMotion {
            viewport.resetDeviceInput(tilt: tilt)
            motion.reset()
        }
        usedDeviceMotion = motionEnabled
        if settings.projection == .flat {
            return publish(Frame(rotation: ProjectionMath.orientation(yaw: 0, pitch: 0), fieldOfView: fieldOfView,
                                 subtitleAnchorYaw: subtitleAnchorYaw))
        }
        let yawLimit = settings.projectionYawLimit
        let device = motionEnabled ? motion.angles(for: interface, targetTimestamp: targetTimestamp) : .zero
        viewport.advanceInertia(interval: frameInterval)
        let roll = settings.horizonLock ? 0 : device.z
        let angles = viewport.angles(device: SIMD2(device.x, device.y), tilt: tilt, yawLimit: yawLimit, roll: roll)
        var rotation = ProjectionMath.orientation(yaw: angles.x, pitch: angles.y)
        if roll != 0 { rotation = rotation * simd_quatf(angle: Float(roll), axis: SIMD3(0, 0, 1)) }
        return publish(Frame(rotation: rotation, fieldOfView: fieldOfView, subtitleAnchorYaw: subtitleAnchorYaw))
    }

    func observeFrames(for owner: AnyObject, handler: @escaping @MainActor (Frame) -> Void) {
        observers[ObjectIdentifier(owner)] = FrameObserver(owner: owner, handler: handler)
        handler(current)
    }

    func removeFrameObserver(for owner: AnyObject) { observers.removeValue(forKey: ObjectIdentifier(owner)) }

    @discardableResult
    private func publish(_ next: Frame) -> Frame {
        guard next.isDifferent(from: current) else { return current }
        current = next
        for (identifier, observer) in observers {
            if observer.owner != nil { observer.handler(next) }
            else { observers.removeValue(forKey: identifier) }
        }
        return next
    }

    func pan(horizontal: Double, vertical: Double, viewportHeight: Double, settings: VRSettings) {
        guard viewportHeight.isFinite, viewportHeight > 0 else { return }
        if let directViewport {
            directViewport.submit(.pan(horizontal, vertical, viewportHeight))
            return
        }
        let delta = viewport.touchAngles(horizontal: horizontal, vertical: vertical, height: viewportHeight, settings: settings)
        viewport.rotate(yaw: delta.x, pitch: delta.y)
    }

    func pinch(scale: Double, settings: VRSettings) {
        if let directViewport { directViewport.submit(.zoom(scale)) }
        else { viewport.zoom(scale: scale, base: settings.constrainedFieldOfView) }
    }

    func beginInertia(horizontal: Double, vertical: Double, viewportHeight: Double, settings: VRSettings) {
        guard viewportHeight.isFinite, viewportHeight > 0, horizontal.isFinite, vertical.isFinite else { return }
        if let directViewport {
            directViewport.submit(.inertia(horizontal, vertical, viewportHeight))
            return
        }
        let velocity = viewport.touchAngles(horizontal: horizontal, vertical: vertical, height: viewportHeight, settings: settings)
        viewport.startInertia(velocity)
    }

    func stopInertia() {
        if let directViewport { directViewport.submit(.stopInertia) }
        viewport.stopInertia()
    }

    func rotate(yaw: Double, pitch: Double) {
        if let directViewport { directViewport.submit(.rotate(yaw, pitch)) }
        else { viewport.rotate(yaw: yaw, pitch: pitch) }
    }

    func stop(owner: AnyObject) {
        let identifier = ObjectIdentifier(owner)
        renderOwners.remove(identifier)
        sensorOwners.remove(identifier)
        motion.setActive(!sensorOwners.isEmpty)
        if renderOwners.isEmpty { stopInertia() }
    }

    func resetViewport() {
        viewport = VRViewportMotion()
        recenter()
    }

    func recenter(generation: Int? = nil) {
        directViewport?.submit(.recenter)
        if let generation { resetGeneration = generation }
        viewport.recenter()
        usedDeviceMotion = false
        motion.reset()
        subtitleAnchorYaw = 0
        publish(Frame(rotation: ProjectionMath.orientation(yaw: 0, pitch: 0), fieldOfView: current.fieldOfView, subtitleAnchorYaw: 0))
    }

    func holdView(_ holding: Bool) {
        stopInertia()
        if let directViewport { directViewport.submit(.hold(holding)) }
        else { motion.hold(holding) }
    }

    func levelKeepingView() {
        stopInertia()
        if let directViewport { directViewport.submit(.level); return }
        viewport.resetDeviceInput(tilt: lastTilt)
        motion.reset(zeroRoll: true)
        usedDeviceMotion = false
    }

    var hasView: Bool { viewport.hasView }

    func currentView(settings: VRSettings) -> SpatialView {
        let base = settings.constrainedFieldOfView
        return directViewport?.snapshot(base: base) ?? viewport.snapshot(subtitleYaw: subtitleAnchorYaw, base: base)
    }

    func restore(_ view: SpatialView, settings: VRSettings) {
        if let directViewport { directViewport.submit(.restore(view)); return }
        viewport.restore(view, base: settings.constrainedFieldOfView, tilt: settings.constrainedTiltOffset * .pi / 180)
        subtitleAnchorYaw = view.subtitleYaw
        motion.reset(zeroRoll: true)
        usedDeviceMotion = false
    }

    func moveSubtitle() {
        if let directViewport { directViewport.submit(.moveSubtitle); return }
        subtitleAnchorYaw = Float(viewport.previousView.x)
    }

    func calibrateLevel() {
        if let directViewport { directViewport.submit(.calibrate); return }
        subtitleAnchorYaw = Float(viewport.previousView.x)
        viewport.resetDeviceInput(tilt: lastTilt)
        usedDeviceMotion = false
        motion.reset(zeroRoll: true)
    }
}
