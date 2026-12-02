import Observation
import UIKit
import simd

@MainActor
@Observable
final class VRStateController {
    static let shared = VRStateController()

    private(set) var latestRotation = ProjectionMath.orientation(yaw: 0, pitch: 0)
    private(set) var subtitleAnchorYaw: Float = 0
    @ObservationIgnored private let motion = MotionOrientation()
    @ObservationIgnored private var owners: Set<ObjectIdentifier> = []
    @ObservationIgnored private var resetGeneration: Int?

    func rotation(settings: VRSettings, interface: UIInterfaceOrientation, owner: AnyObject,
                  resetGeneration: Int, viewportAspect: Double = 1) -> simd_quatf {
        if resetGeneration != self.resetGeneration {
            self.resetGeneration = resetGeneration
            recenter()
        }
        let identifier = ObjectIdentifier(owner)
        let motionEnabled = settings.projection != .flat && settings.motionEnabled
        if motionEnabled { owners.insert(identifier) }
        else { owners.remove(identifier) }
        motion.setActive(!owners.isEmpty)
        let device = motionEnabled ? ProjectionMath.yawPitchRoll(motion.orientation(for: interface)) : .zero
        var yaw = settings.constrainedYaw + Double(device.x)
        if settings.projection == .vr180 {
            let eyeAspect = settings.display == .headset ? viewportAspect * 0.5 : viewportAspect
            let edge = ProjectionMath.yawLimit(verticalFOV: settings.constrainedFieldOfView, viewportAspect: eyeAspect)
            yaw = min(max(yaw, -edge), edge)
        }
        let pitch = min(max(settings.constrainedPitch + Double(device.y) + settings.constrainedTiltOffset * .pi / 180,
                            -85 * .pi / 180), 85 * .pi / 180)
        var result = ProjectionMath.orientation(yaw: yaw, pitch: pitch)
        if !settings.horizonLock { result = result * simd_quatf(angle: device.z, axis: SIMD3<Float>(0, 0, 1)) }
        if simd_length_squared(result.vector - latestRotation.vector) > 0.0000001 { latestRotation = result }
        return result
    }

    func stop(owner: AnyObject) {
        owners.remove(ObjectIdentifier(owner))
        motion.setActive(!owners.isEmpty)
    }

    func recenter() {
        motion.reset()
        latestRotation = ProjectionMath.orientation(yaw: 0, pitch: 0)
        subtitleAnchorYaw = 0
    }

    func calibrateLevel() {
        subtitleAnchorYaw = ProjectionMath.yawPitchRoll(latestRotation).x
        motion.reset()
    }
}
