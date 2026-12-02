import UIKit
import simd

struct VRViewportMotion {
    private(set) var manualAngles = SIMD2<Double>.zero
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
        manualAngles += SIMD2(yaw, pitch)
    }

    mutating func startInertia(_ angularVelocity: SIMD2<Double>) {
        guard angularVelocity.x.isFinite, angularVelocity.y.isFinite else { return }
        velocity = angularVelocity
    }

    mutating func stopInertia() { velocity = .zero }

    mutating func advanceInertia(interval: TimeInterval) {
        guard interval.isFinite, interval > 0, simd_length_squared(velocity) >= 0.015 * 0.015 else {
            stopInertia()
            return
        }
        let dt = min(interval, 0.05)
        let decay = exp(-5 * dt)
        manualAngles += velocity * (-expm1(-5 * dt) / 5)
        velocity *= decay
    }

    mutating func angles(device: SIMD2<Double>, tilt: Double, yawLimit: Double?) -> SIMD2<Double> {
        let desiredYaw = manualAngles.x + device.x
        let yaw = if let yawLimit {
            min(max(desiredYaw, -yawLimit), yawLimit)
        } else {
            desiredYaw.remainder(dividingBy: 2 * .pi)
        }
        let pitchLimit = 85 * Double.pi / 180
        let pitch = min(max(manualAngles.y + device.y + tilt, -pitchLimit), pitchLimit)
        // Absorb input outside the limits. Reversing direction moves the viewport on the next frame.
        manualAngles = SIMD2(yaw - device.x, pitch - device.y - tilt)
        return SIMD2(yaw, pitch)
    }

    mutating func recenter() {
        manualAngles = .zero
        stopInertia()
    }

    static func deviceAngles(_ rotation: simd_quatf, previousYaw: Double?, horizonLock: Bool) -> SIMD3<Double> {
        let forward = rotation.act(SIMD3<Float>(0, 0, 1))
        var yaw = atan2(Double(forward.x), Double(forward.z))
        var pitch = asin(min(max(Double(forward.y), -1), 1))
        if let previousYaw, horizonLock {
            if abs(forward.y) > 0.995 {
                yaw = previousYaw
            } else if abs((yaw - previousYaw).remainder(dividingBy: 2 * .pi)) > .pi / 2 {
                // Crossing the pole can swap atan2's result by π. Keep the continuous Euler branch.
                yaw = (yaw + .pi).remainder(dividingBy: 2 * .pi)
                pitch = (pitch >= 0 ? .pi : -.pi) - pitch
            }
        }
        if horizonLock { return SIMD3(yaw, pitch, 0) }
        let leveled = ProjectionMath.orientation(yaw: yaw, pitch: pitch)
        let right = (leveled.inverse * rotation).act(SIMD3<Float>(1, 0, 0))
        return SIMD3(yaw, pitch, atan2(Double(right.y), Double(right.x)))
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

    private var current = Frame(rotation: ProjectionMath.orientation(yaw: 0, pitch: 0), fieldOfView: 80, subtitleAnchorYaw: 0)
    var latestRotation: simd_quatf { current.rotation }
    private(set) var subtitleAnchorYaw: Float = 0
    private let motion = MotionOrientation()
    private var viewport = VRViewportMotion()
    private var sensorOwners: Set<ObjectIdentifier> = []
    private var renderOwners: Set<ObjectIdentifier> = []
    private var observers: [ObjectIdentifier: FrameObserver] = [:]
    private var resetGeneration: Int?
    private var previousDeviceYaw: Double?

    func frame(settings: VRSettings, interface: UIInterfaceOrientation, owner: AnyObject,
               resetGeneration: Int, viewportAspect: Double,
               targetTimestamp: TimeInterval, frameInterval: TimeInterval) -> Frame {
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
        if settings.projection == .flat {
            return publish(Frame(rotation: ProjectionMath.orientation(yaw: 0, pitch: 0), fieldOfView: fieldOfView,
                                 subtitleAnchorYaw: subtitleAnchorYaw))
        }
        let device: SIMD3<Double>
        if motionEnabled {
            let attitude = motion.orientation(for: interface, targetTimestamp: targetTimestamp)
            device = VRViewportMotion.deviceAngles(attitude, previousYaw: previousDeviceYaw, horizonLock: settings.horizonLock)
            previousDeviceYaw = device.x
        } else {
            device = .zero
            previousDeviceYaw = nil
        }
        viewport.advanceInertia(interval: frameInterval)
        let eyeAspect = settings.display == .headset ? viewportAspect * 0.5 : viewportAspect
        let limit = settings.projection == .vr180 ? ProjectionMath.yawLimit(verticalFOV: fieldOfView, viewportAspect: eyeAspect) : nil
        let angles = viewport.angles(device: SIMD2(device.x, device.y), tilt: settings.constrainedTiltOffset * .pi / 180, yawLimit: limit)
        var rotation = ProjectionMath.orientation(yaw: angles.x, pitch: angles.y)
        if !settings.horizonLock { rotation = rotation * simd_quatf(angle: Float(device.z), axis: SIMD3(0, 0, 1)) }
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
        let factor = radiansPerPoint(height: viewportHeight, settings: settings)
        viewport.rotate(yaw: -horizontal * factor, pitch: vertical * factor)
    }

    func pinch(scale: Double, settings: VRSettings) { viewport.zoom(scale: scale, base: settings.constrainedFieldOfView) }

    func beginInertia(horizontal: Double, vertical: Double, viewportHeight: Double, settings: VRSettings) {
        guard viewportHeight.isFinite, viewportHeight > 0, horizontal.isFinite, vertical.isFinite else { return }
        let factor = radiansPerPoint(height: viewportHeight, settings: settings)
        viewport.startInertia(SIMD2(-min(max(horizontal, -2200), 2200) * factor,
                                    min(max(vertical, -2200), 2200) * factor))
    }

    func stopInertia() { viewport.stopInertia() }

    func rotate(yaw: Double, pitch: Double) { viewport.rotate(yaw: yaw, pitch: pitch) }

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
        if let generation { resetGeneration = generation }
        viewport.recenter()
        previousDeviceYaw = nil
        motion.reset()
        subtitleAnchorYaw = 0
        publish(Frame(rotation: ProjectionMath.orientation(yaw: 0, pitch: 0), fieldOfView: current.fieldOfView, subtitleAnchorYaw: 0))
    }

    func calibrateLevel() {
        subtitleAnchorYaw = Float(VRViewportMotion.deviceAngles(current.rotation, previousYaw: nil, horizonLock: false).x)
        previousDeviceYaw = nil
        motion.reset()
    }

    private func radiansPerPoint(height: Double, settings: VRSettings) -> Double {
        viewport.fieldOfView(base: settings.constrainedFieldOfView) * .pi / 180 * settings.constrainedSensitivity / height
    }
}
