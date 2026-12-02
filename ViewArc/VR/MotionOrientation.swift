import CoreMotion
import UIKit
import simd

enum MotionPrediction {
    static let maximumLead = 0.032

    static func deviceFromReference(_ orientation: simd_quatf, angularVelocity: SIMD3<Double>,
                                    lead: TimeInterval) -> simd_quatf {
        let speed = simd_length(angularVelocity)
        guard lead.isFinite, speed.isFinite, speed > 0, lead > 0 else { return orientation }
        let angle = Float(speed * min(lead, maximumLead))
        guard angle.isFinite else { return orientation }
        let delta = simd_quatf(angle: -angle, axis: SIMD3<Float>(angularVelocity / speed))
        // A reference-to-device transform receives the inverse of the rotation in device axes.
        return simd_normalize(delta * orientation)
    }

    static func filterWeight(angularSpeed: Double, elapsed: TimeInterval) -> Float {
        guard elapsed.isFinite, elapsed > 0 else { return 0 }
        let speed = angularSpeed.isFinite ? angularSpeed : 0
        let frequency = min(60, 7 + 200 * max(0, speed - 0.05))
        return Float(-expm1(-2 * .pi * frequency * min(elapsed, 0.1)))
    }
}

@MainActor
final class MotionOrientation {
    private let manager = CMMotionManager()
    private var reference: simd_quatf?
    private var filtered: simd_quatf?
    private var sampleTimestamp: TimeInterval?
    private var renderTimestamp: TimeInterval?
    private var lastStoppedTimestamp: TimeInterval?
    private var priorInterfaceOrientation: UIInterfaceOrientation?
    private var reversesAttitude: Bool?
    private var anchor = MotionOrientation.identity
    private static let identity = simd_quatf(angle: 0, axis: SIMD3(0, 1, 0))

    func setActive(_ active: Bool) {
        if active && !manager.isDeviceMotionActive && manager.isDeviceMotionAvailable {
            manager.deviceMotionUpdateInterval = 1.0 / 100
            manager.startDeviceMotionUpdates(using: .xArbitraryZVertical)
        } else if !active && manager.isDeviceMotionActive {
            lastStoppedTimestamp = manager.deviceMotion?.timestamp ?? sampleTimestamp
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
        sampleTimestamp = nil
        renderTimestamp = nil
        priorInterfaceOrientation = nil
    }

    func orientation(for interfaceOrientation: UIInterfaceOrientation, targetTimestamp: TimeInterval) -> simd_quatf {
        guard manager.isDeviceMotionActive, let motion = manager.deviceMotion,
              targetTimestamp.isFinite, motion.timestamp.isFinite,
              motion.timestamp > (lastStoppedTimestamp ?? -.infinity) else { return anchor }
        let interface = interfaceOrientation == .unknown ? priorInterfaceOrientation ?? .portrait : interfaceOrientation
        if renderTimestamp == targetTimestamp, priorInterfaceOrientation == interface, let filtered { return filtered }
        let quaternion = motion.attitude.quaternion
        let attitude = simd_quatf(ix: Float(quaternion.x), iy: Float(quaternion.y),
                                 iz: Float(quaternion.z), r: Float(quaternion.w))
        let wasReversed = reversesAttitude ?? false
        if reversesAttitude == nil {
            reversesAttitude = Self.attitudeNeedsInverse(attitude, gravity: motion.gravity)
        }
        let referenceFromDevice = reversesAttitude == true ? attitude.inverse : attitude
        let screenToDevice = Self.screenToDevice(interface)
        let rate = motion.rotationRate
        let angularVelocity = SIMD3<Double>(rate.x, rate.y, rate.z)
        let predicted = MotionPrediction.deviceFromReference(referenceFromDevice.inverse, angularVelocity: angularVelocity,
                                                              lead: targetTimestamp - motion.timestamp)
        let referenceFromScreen = predicted.inverse * screenToDevice
        if reference == nil {
            reference = referenceFromScreen
        } else if wasReversed != (reversesAttitude ?? false) || priorInterfaceOrientation != interface {
            if let filtered {
                if priorInterfaceOrientation == interface {
                    anchor = filtered
                } else {
                    // Keep looking at the same point when UIKit changes the screen's up direction.
                    let angles = ProjectionMath.yawPitchRoll(filtered)
                    anchor = ProjectionMath.orientation(yaw: Double(angles.x), pitch: Double(angles.y))
                }
            }
            reference = referenceFromScreen
        }
        guard let reference else { return anchor }
        let panorama = anchor * ProjectionMath.relativeDeviceOrientation(reference: reference, current: referenceFromScreen)
        if let previous = filtered, let renderTimestamp, priorInterfaceOrientation == interface {
            let weight = MotionPrediction.filterWeight(angularSpeed: simd_length(angularVelocity), elapsed: targetTimestamp - renderTimestamp)
            let nearest = simd_dot(previous.vector, panorama.vector) < 0 ? simd_quatf(vector: -panorama.vector) : panorama
            filtered = simd_normalize(simd_slerp(previous, nearest, weight))
        } else {
            filtered = panorama
        }
        sampleTimestamp = motion.timestamp
        renderTimestamp = targetTimestamp
        priorInterfaceOrientation = interface
        return filtered ?? anchor
    }

    private static func attitudeNeedsInverse(_ attitude: simd_quatf, gravity: CMAcceleration) -> Bool? {
        let deviceDown = SIMD3<Float>(Float(gravity.x), Float(gravity.y), Float(gravity.z))
        let referenceDown = SIMD3<Float>(0, 0, -1)
        // A pose maps measured device gravity onto -Z in the vertical reference frame.
        let direct = simd_dot(attitude.act(deviceDown), referenceDown)
        let reversed = simd_dot(attitude.inverse.act(deviceDown), referenceDown)
        // A flat phone can agree in both directions. Keep sampling until the pose distinguishes them.
        guard max(direct, reversed) > 0.9, abs(direct - reversed) > 0.2 else { return nil }
        return reversed > direct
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
