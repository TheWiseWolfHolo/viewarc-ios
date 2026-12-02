import CoreMotion
import UIKit
import simd

@MainActor
final class MotionOrientation {
    private let manager = CMMotionManager()
    private var reference: simd_quatf?
    private var filtered: simd_quatf?
    private var timestamp: TimeInterval?
    private var lastStoppedTimestamp: TimeInterval?
    private var priorInterfaceOrientation: UIInterfaceOrientation?
    private var anchor = MotionOrientation.identity
    private static let identity = simd_quatf(angle: 0, axis: SIMD3(0, 1, 0))

    func setActive(_ active: Bool) {
        if active && !manager.isDeviceMotionActive && manager.isDeviceMotionAvailable {
            manager.deviceMotionUpdateInterval = 1.0 / 100
            manager.startDeviceMotionUpdates(using: .xArbitraryZVertical)
        } else if !active && manager.isDeviceMotionActive {
            lastStoppedTimestamp = manager.deviceMotion?.timestamp ?? timestamp
            manager.stopDeviceMotionUpdates()
            if let filtered { anchor = filtered }
            clearSampleHistory()
        }
    }

    func reset() {
        anchor = Self.identity
        clearSampleHistory()
    }

    private func clearSampleHistory() {
        reference = nil
        filtered = nil
        timestamp = nil
        priorInterfaceOrientation = nil
    }

    func orientation(for interfaceOrientation: UIInterfaceOrientation) -> simd_quatf {
        guard manager.isDeviceMotionActive, let motion = manager.deviceMotion,
              motion.timestamp > (lastStoppedTimestamp ?? -.infinity) else { return anchor }
        let interface = interfaceOrientation == .unknown ? priorInterfaceOrientation ?? .portrait : interfaceOrientation
        if timestamp == motion.timestamp, priorInterfaceOrientation == interface, let filtered { return filtered }
        let quaternion = motion.attitude.quaternion
        let deviceFromReference = simd_quatf(ix: Float(quaternion.x), iy: Float(quaternion.y),
                                             iz: Float(quaternion.z), r: Float(quaternion.w))
        let referenceFromScreen = deviceFromReference.inverse * Self.screenToDevice(interface)
        if reference == nil { reference = referenceFromScreen }
        guard let reference else { return anchor }
        let panorama = anchor * ProjectionMath.relativeDeviceOrientation(reference: reference, current: referenceFromScreen)
        if let previous = filtered, let timestamp {
            let orientationChanged = priorInterfaceOrientation != interface
            let elapsed = min(max(motion.timestamp - timestamp, orientationChanged ? 1.0 / 60 : 0), 0.1)
            let weight = Float(1 - exp(-elapsed * 27))
            filtered = simd_slerp(previous, panorama, weight)
        } else {
            filtered = panorama
        }
        timestamp = motion.timestamp
        priorInterfaceOrientation = interface
        return filtered ?? anchor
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
