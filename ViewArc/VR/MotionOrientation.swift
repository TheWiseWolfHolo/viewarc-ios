import CoreMotion
import UIKit
import simd

enum MotionPrediction {
    static let maximumLead = 0.032
    /// Play in the view, in radians. About two pixels on screen, wider than a resting phone's sensor noise.
    static let slack = 0.15 * Double.pi / 180

    /// Moves the held view only once the pose pulls past the slack, so noise stays put and any real turn follows.
    static func settle(_ held: SIMD3<Double>, toward pose: SIMD3<Double>) -> SIMD3<Double> {
        simd_clamp(held, pose - slack, pose + slack)
    }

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

    /// Resolves the quaternion's direction against measured gravity. Returns nil while the pose cannot tell them apart.
    static func attitudeNeedsInverse(_ attitude: simd_quatf, gravity: SIMD3<Float>) -> Bool? {
        let down = SIMD3<Float>(0, 0, -1)
        // A device-to-reference quaternion maps measured gravity onto -Z in the vertical reference frame.
        let direct = simd_dot(attitude.act(gravity), down)
        let reversed = simd_dot(attitude.inverse.act(gravity), down)
        // A flat phone agrees in both directions. Keep sampling until the pose distinguishes them.
        guard max(direct, reversed) > 0.9, abs(direct - reversed) > 0.2 else { return nil }
        return reversed > direct
    }

    static func filterWeight(angularSpeed: Double, elapsed: TimeInterval) -> Float {
        guard elapsed.isFinite, elapsed > 0 else { return 0 }
        let speed = angularSpeed.isFinite ? angularSpeed : 0
        let frequency = min(60, 7 + 200 * max(0, speed - 0.05))
        return Float(-expm1(-2 * .pi * frequency * min(elapsed, 0.1)))
    }
}

struct GravityAlignedPose {
    private var previous: SIMD3<Double>?
    private var reference: SIMD3<Double>?

    mutating func angles(referenceFromScreen: simd_quatf, zeroRoll: Bool = false) -> SIMD3<Double> {
        let forward = SIMD3<Double>(referenceFromScreen.act(SIMD3(0, 0, -1)))
        let right = SIMD3<Double>(referenceFromScreen.act(SIMD3(1, 0, 0)))
        // Azimuth read from the view direction is ill-conditioned near a pole, where screen right stays
        // horizontal. Hand over to screen right there, carrying the last roll so the heading stays exact.
        let heldRoll = previous?.z ?? 0
        let rightYaw = atan2(-right.x, -right.y) - atan2(sin(heldRoll) * forward.z, cos(heldRoll))
        let poleBlend = min(max((abs(forward.z) - 0.99) / 0.009, 0), 1)
        let poleWeight = poleBlend * poleBlend * (3 - 2 * poleBlend)
        var yaw = hypot(forward.x, forward.y) > 1e-5 ? atan2(-forward.y, forward.x) : rightYaw
        let target = poleWeight > 0 ? rightYaw : previous?.x ?? yaw
        yaw = Self.nearest(yaw, to: target)
        // Both azimuth branches describe the same view direction. Past a pole, keep the one the screen faces.
        let flipped = Self.nearest(yaw + .pi, to: target)
        let pastPole = previous.map { cos($0.y) < 0 } ?? false
        if poleWeight > 0 || pastPole, abs(flipped - target) < abs(yaw - target) { yaw = flipped }
        yaw += poleWeight * (rightYaw - yaw).remainder(dividingBy: 2 * .pi)
        if let previous { yaw = Self.nearest(yaw, to: previous.x) }
        var pitch = atan2(forward.z, forward.x * cos(yaw) - forward.y * sin(yaw))
        if let previous { pitch = Self.nearest(pitch, to: previous.y) }
        let levelRight = SIMD3(-sin(yaw), -cos(yaw), 0.0)
        let levelUp = simd_cross(levelRight, forward)
        let rawRoll = atan2(simd_dot(right, levelUp), simd_dot(right, levelRight))
        let roll = previous.map { Self.nearest(rawRoll, to: $0.z) } ?? rawRoll
        let current = SIMD3(yaw, pitch, roll)
        previous = current
        if let reference { return current - reference }
        let reference = SIMD3(yaw, pitch, zeroRoll ? roll : 0)
        self.reference = reference
        return current - reference
    }

    private static func nearest(_ angle: Double, to previous: Double) -> Double {
        previous + (angle - previous).remainder(dividingBy: 2 * .pi)
    }
}

final class MotionOrientation: @unchecked Sendable {
    private static let shared = MotionOrientation()

    private struct Sample {
        let timestamp: TimeInterval
        let attitude: simd_quatf
        let gravity: SIMD3<Float>
        let angularVelocity: SIMD3<Double>
    }

    private let manager = CMMotionManager()
    private let sampling: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "ViewArc.VR.Motion"
        queue.qualityOfService = .userInteractive
        queue.maxConcurrentOperationCount = 1
        return queue
    }()
    private let ownerLock = NSLock()
    private let sampleLock = NSLock()
    private var sample: Sample?
    private var samplingGeneration: UInt64 = 0
    private var owners: Set<ObjectIdentifier> = []

    private init() {}

    private var currentSample: Sample? { sampleLock.withLock { sample } }

    private func setActive(_ active: Bool, for owner: ObjectIdentifier) {
        ownerLock.withLock {
            if active { owners.insert(owner) }
            else { owners.remove(owner) }
            let shouldRun = !owners.isEmpty
            if shouldRun && !manager.isDeviceMotionActive && manager.isDeviceMotionAvailable {
                let generation = sampleLock.withLock { samplingGeneration }
                manager.deviceMotionUpdateInterval = 1.0 / 120
                manager.startDeviceMotionUpdates(using: .xArbitraryZVertical, to: sampling) { [weak self] motion, _ in
                    guard let self, let motion else { return }
                    let q = motion.attitude.quaternion
                    let rate = motion.rotationRate
                    let gravity = motion.gravity
                    let sample = Sample(timestamp: motion.timestamp,
                        attitude: simd_quatf(ix: Float(q.x), iy: Float(q.y), iz: Float(q.z), r: Float(q.w)),
                        gravity: SIMD3(Float(gravity.x), Float(gravity.y), Float(gravity.z)),
                        angularVelocity: SIMD3(rate.x, rate.y, rate.z))
                    self.sampleLock.withLock {
                        if self.samplingGeneration == generation { self.sample = sample }
                    }
                }
            } else if !shouldRun && manager.isDeviceMotionActive {
                sampleLock.withLock {
                    samplingGeneration &+= 1
                    sample = nil
                }
                manager.stopDeviceMotionUpdates()
            }
        }
    }

    // Each viewport keeps its own reference pose while sharing the device-motion stream.
    final class Tracker {
        private var isActive = false
        private var pose = GravityAlignedPose()
        private var filtered: SIMD3<Double>?
        private var renderTimestamp: TimeInterval?
        private var priorInterfaceOrientation: UIInterfaceOrientation?
        private var reversesAttitude: Bool?
        private var anchor = SIMD3<Double>.zero
        private var zeroRoll = false
        private var holding = false

        // 换握姿时保留最后一次显示角度，松手后的第一帧只建立设备参考姿态。
        func hold(_ value: Bool) {
            guard value != holding else { return }
            holding = value
            anchor = filtered ?? anchor
            zeroRoll = true
            clearSampleHistory()
        }

        deinit { setActive(false) }

        func setActive(_ active: Bool) {
            guard active != isActive else { return }
            isActive = active
            MotionOrientation.shared.setActive(active, for: ObjectIdentifier(self))
            if !active {
                if let filtered {
                    anchor = filtered
                    zeroRoll = true
                }
                clearSampleHistory()
            }
        }

        func reset(zeroRoll: Bool = false) {
            holding = false
            anchor = .zero
            self.zeroRoll = zeroRoll
            clearSampleHistory()
        }

        private func clearSampleHistory() {
            pose = GravityAlignedPose()
            filtered = nil
            renderTimestamp = nil
            priorInterfaceOrientation = nil
        }

        func angles(for interfaceOrientation: UIInterfaceOrientation, targetTimestamp: TimeInterval) -> SIMD3<Double> {
            guard !holding, let motion = MotionOrientation.shared.currentSample,
                  targetTimestamp.isFinite, motion.timestamp.isFinite else { return anchor }
            let interface = interfaceOrientation == .unknown ? priorInterfaceOrientation ?? .portrait : interfaceOrientation
            if renderTimestamp == targetTimestamp, priorInterfaceOrientation == interface, let filtered { return filtered }
            let screenToDevice = Self.screenToDevice(interface)
            let angularVelocity = motion.angularVelocity
            let wasReversed = reversesAttitude ?? false
            if reversesAttitude == nil {
                reversesAttitude = MotionPrediction.attitudeNeedsInverse(motion.attitude, gravity: motion.gravity)
            }
            let isReversed = reversesAttitude ?? false
            let referenceFromDevice = isReversed ? motion.attitude.inverse : motion.attitude
            let predicted = MotionPrediction.deviceFromReference(referenceFromDevice.inverse, angularVelocity: angularVelocity,
                                                                  lead: targetTimestamp - motion.timestamp)
            let referenceFromScreen = predicted.inverse * screenToDevice
            if priorInterfaceOrientation != interface || wasReversed != isReversed, let filtered {
                // Keep looking at the same point when the screen's up direction or the pose convention changes.
                anchor = SIMD3(filtered.x, filtered.y, 0)
                pose = GravityAlignedPose()
            }
            var panorama = anchor + pose.angles(referenceFromScreen: referenceFromScreen, zeroRoll: zeroRoll)
            if let previous = filtered, let renderTimestamp {
                panorama.z = previous.z + (panorama.z - previous.z).remainder(dividingBy: 2 * .pi)
                let weight = Double(MotionPrediction.filterWeight(angularSpeed: simd_length(angularVelocity),
                                                                  elapsed: targetTimestamp - renderTimestamp))
                // Without the slack, sensor noise keeps a paused frame trembling.
                filtered = previous + (MotionPrediction.settle(previous, toward: panorama) - previous) * weight
            } else {
                filtered = panorama
            }
            renderTimestamp = targetTimestamp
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
}
