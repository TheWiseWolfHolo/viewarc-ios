import Foundation
import os
import UIKit
import simd

final class DirectVRViewport: @unchecked Sendable {
    enum Input: Sendable {
        case pan(Double, Double, Double)
        case zoom(Double)
        case inertia(Double, Double, Double)
        case stopInertia
        case rotate(Double, Double)
        case recenter
        case calibrate
    }

    struct Frame {
        let rotation: simd_quatf
        let fieldOfView: Double
        let subtitleAnchorYaw: Float
    }

    private let pending = OSAllocatedUnfairLock(initialState: [Input]())
    private let renderLock = NSLock()
    private let motion = MotionOrientation()
    private var viewport = VRViewportMotion()
    private var current = ProjectionMath.orientation(yaw: 0, pitch: 0)
    private var previousDeviceYaw: Double?
    private var subtitleAnchorYaw: Float = 0

    func submit(_ input: Input) { pending.withLock { $0.append(input) } }

    func stop() {
        renderLock.withLock {
            motion.setActive(false)
            viewport.stopInertia()
        }
    }

    func frame(settings: VRSettings, orientation: UIInterfaceOrientation, targetTimestamp: CFTimeInterval,
               interval: CFTimeInterval) -> Frame {
        renderLock.lock()
        defer { renderLock.unlock() }
        let inputs = pending.withLock { inputs in
            let result = inputs
            inputs.removeAll(keepingCapacity: true)
            return result
        }
        let fov = settings.constrainedFieldOfView
        for input in inputs {
            switch input {
            case let .pan(horizontal, vertical, height):
                let factor = viewport.fieldOfView(base: fov) * .pi / 180 * settings.constrainedSensitivity / height
                viewport.rotate(yaw: -horizontal * factor, pitch: vertical * factor)
            case let .zoom(scale): viewport.zoom(scale: scale, base: fov)
            case let .inertia(horizontal, vertical, height):
                let factor = viewport.fieldOfView(base: fov) * .pi / 180 * settings.constrainedSensitivity / height
                viewport.startInertia(SIMD2(-min(max(horizontal, -2200), 2200) * factor, min(max(vertical, -2200), 2200) * factor))
            case .stopInertia: viewport.stopInertia()
            case let .rotate(yaw, pitch): viewport.rotate(yaw: yaw, pitch: pitch)
            case .recenter:
                viewport.recenter()
                motion.reset()
                previousDeviceYaw = nil
                subtitleAnchorYaw = 0
            case .calibrate:
                subtitleAnchorYaw = Float(VRViewportMotion.deviceAngles(current, previousYaw: nil, horizonLock: false).x)
                motion.reset()
                previousDeviceYaw = nil
            }
        }
        let motionEnabled = settings.projection != .flat && settings.motionEnabled
        motion.setActive(motionEnabled)
        let tilt = settings.constrainedTiltOffset * .pi / 180
        if !motionEnabled, previousDeviceYaw != nil {
            let held = VRViewportMotion.deviceAngles(current, previousYaw: nil, horizonLock: true)
            viewport.preserveView(at: SIMD2(held.x, held.y), tilt: tilt)
            previousDeviceYaw = nil
            motion.reset()
        }
        viewport.advanceInertia(interval: interval)
        let lens = viewport.fieldOfView(base: fov)
        guard settings.projection != .flat else {
            return Frame(rotation: ProjectionMath.orientation(yaw: 0, pitch: 0), fieldOfView: lens, subtitleAnchorYaw: 0)
        }
        var device = SIMD3<Double>.zero
        let limit = settings.projectionYawLimit
        if motionEnabled {
            let pose = motion.orientation(for: orientation, targetTimestamp: targetTimestamp)
            device = VRViewportMotion.deviceAngles(pose, previousYaw: previousDeviceYaw, horizonLock: settings.horizonLock)
            if let limit, abs(device.x) > limit, let previousDeviceYaw {
                device.x = previousDeviceYaw + (device.x - previousDeviceYaw).remainder(dividingBy: 2 * .pi)
            }
            previousDeviceYaw = device.x
        }
        let angles = viewport.angles(device: SIMD2(device.x, device.y), tilt: tilt, yawLimit: limit)
        current = ProjectionMath.orientation(yaw: angles.x, pitch: angles.y)
        if !settings.horizonLock { current = current * simd_quatf(angle: Float(device.z), axis: SIMD3(0, 0, 1)) }
        return Frame(rotation: current, fieldOfView: lens, subtitleAnchorYaw: subtitleAnchorYaw)
    }
}
