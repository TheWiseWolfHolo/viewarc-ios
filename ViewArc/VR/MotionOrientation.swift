import CoreMotion
import UIKit
import simd

@MainActor
final class MotionOrientation {
    private let manager = CMMotionManager()
    private var reference: simd_quatf?
    private var filtered: simd_quatf?
    private var timestamp: TimeInterval?
    private static let identity = simd_quatf(angle: 0, axis: SIMD3(0, 1, 0))

    func setActive(_ active: Bool) {
        if active && !manager.isDeviceMotionActive && manager.isDeviceMotionAvailable {
            manager.deviceMotionUpdateInterval = 1.0 / 100
            manager.startDeviceMotionUpdates(using: .xArbitraryZVertical)
        } else if !active && manager.isDeviceMotionActive {
            manager.stopDeviceMotionUpdates()
            reset()
        }
    }

    func reset() {
        reference = nil
        filtered = nil
        timestamp = nil
    }

    func orientation(for interfaceOrientation: UIInterfaceOrientation) -> simd_quatf {
        guard manager.isDeviceMotionActive, let motion = manager.deviceMotion else { return Self.identity }
        if timestamp == motion.timestamp, let filtered { return filtered }
        let quaternion = motion.attitude.quaternion
        let deviceFromReference = simd_quatf(ix: Float(quaternion.x), iy: Float(quaternion.y),
                                             iz: Float(quaternion.z), r: Float(quaternion.w))
        let referenceFromScreen = deviceFromReference.inverse * Self.screenToDevice(interfaceOrientation)
        if reference == nil { reference = referenceFromScreen }
        guard let reference else { return Self.identity }
        let panorama = ProjectionMath.relativeDeviceOrientation(reference: reference, current: referenceFromScreen)
        if let previous = filtered, let timestamp {
            let elapsed = min(max(motion.timestamp - timestamp, 0), 0.1)
            let weight = Float(1 - exp(-elapsed * 27))
            filtered = simd_slerp(previous, panorama, weight)
        } else {
            filtered = panorama
        }
        timestamp = motion.timestamp
        return filtered ?? Self.identity
    }

    private static func screenToDevice(_ orientation: UIInterfaceOrientation) -> simd_quatf {
        let angle: Float
        switch orientation {
        case .landscapeLeft: angle = .pi / 2
        case .landscapeRight: angle = -.pi / 2
        case .portraitUpsideDown: angle = .pi
        default: angle = 0
        }
        return simd_quatf(angle: angle, axis: SIMD3(0, 0, 1))
    }
}
