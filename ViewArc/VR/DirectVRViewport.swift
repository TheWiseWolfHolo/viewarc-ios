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
        case moveSubtitle
        case level
        case hold(Bool)
        case restore(SpatialView)
    }

    struct Frame {
        let rotation: simd_quatf
        let fieldOfView: Double
        let subtitleAnchorYaw: Float
    }

    private let pending = OSAllocatedUnfairLock(initialState: [Input]())
    private let renderLock = NSLock()
    private let motion = MotionOrientation.Tracker()
    private var viewport = VRViewportMotion()
    private var usedDeviceMotion = false
    private var subtitleAnchorYaw: Float = 0

    func submit(_ input: Input) { pending.withLock { $0.append(input) } }

    func snapshot(base: Double) -> SpatialView {
        renderLock.withLock { viewport.snapshot(subtitleYaw: subtitleAnchorYaw, base: base) }
    }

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
        let tilt = settings.constrainedTiltOffset * .pi / 180
        for input in inputs {
            switch input {
            case let .pan(horizontal, vertical, height):
                let delta = viewport.touchAngles(horizontal: horizontal, vertical: vertical, height: height, settings: settings)
                viewport.rotate(yaw: delta.x, pitch: delta.y)
            case let .zoom(scale): viewport.zoom(scale: scale, base: fov)
            case let .inertia(horizontal, vertical, height):
                let velocity = viewport.touchAngles(horizontal: horizontal, vertical: vertical, height: height, settings: settings)
                viewport.startInertia(velocity)
            case .stopInertia: viewport.stopInertia()
            case let .rotate(yaw, pitch): viewport.rotate(yaw: yaw, pitch: pitch)
            case .recenter:
                viewport.recenter()
                motion.reset()
                usedDeviceMotion = false
                subtitleAnchorYaw = 0
            case let .hold(value):
                viewport.stopInertia()
                motion.hold(value)
            case let .restore(view):
                viewport.restore(view, base: fov, tilt: tilt)
                subtitleAnchorYaw = view.subtitleYaw
                motion.reset(zeroRoll: true)
                usedDeviceMotion = false
            case .moveSubtitle: subtitleAnchorYaw = Float(viewport.previousView.x)
            case .level, .calibrate:
                if case .calibrate = input { subtitleAnchorYaw = Float(viewport.previousView.x) }
                viewport.resetDeviceInput(tilt: tilt)
                motion.reset(zeroRoll: true)
                usedDeviceMotion = false
            }
        }
        let motionEnabled = settings.projection != .flat && settings.motionEnabled
        motion.setActive(motionEnabled)
        if !motionEnabled, usedDeviceMotion {
            viewport.resetDeviceInput(tilt: tilt)
            motion.reset()
        }
        usedDeviceMotion = motionEnabled
        viewport.advanceInertia(interval: interval)
        let lens = viewport.fieldOfView(base: fov)
        guard settings.projection != .flat else {
            return Frame(rotation: ProjectionMath.orientation(yaw: 0, pitch: 0), fieldOfView: lens, subtitleAnchorYaw: 0)
        }
        let limit = settings.projectionYawLimit
        let device = motionEnabled ? motion.angles(for: orientation, targetTimestamp: targetTimestamp) : .zero
        let roll = settings.horizonLock ? 0 : device.z
        let angles = viewport.angles(device: SIMD2(device.x, device.y), tilt: tilt, yawLimit: limit, roll: roll)
        var rotation = ProjectionMath.orientation(yaw: angles.x, pitch: angles.y)
        if roll != 0 { rotation = rotation * simd_quatf(angle: Float(roll), axis: SIMD3(0, 0, 1)) }
        return Frame(rotation: rotation, fieldOfView: lens, subtitleAnchorYaw: subtitleAnchorYaw)
    }
}
