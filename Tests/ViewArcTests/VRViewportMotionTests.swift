import simd
import UIKit
import XCTest
@testable import ViewArc

final class VRViewportMotionTests: XCTestCase {
    func testPredictionUsesLocalGyroscopeAxes() {
        let identity = ProjectionMath.orientation(yaw: 0, pitch: 0)
        let sampleLead = 0.024
        let presets: [(rate: SIMD3<Double>, axis: SIMD3<Float>)] = [
            (SIMD3(2, 0, 0), SIMD3(1, 0, 0)),
            (SIMD3(0, 2, 0), SIMD3(0, 1, 0)),
            (SIMD3(0, 0, 2), SIMD3(0, 0, 1)),
        ]
        for (rate, deviceAxis) in presets {
            let predicted = MotionPrediction.deviceFromReference(identity, angularVelocity: rate, lead: sampleLead)
            let expected = simd_quatf(angle: Float(2 * sampleLead), axis: deviceAxis)
            XCTAssertFalse(VRViewportMotion.rotationChanged(predicted.inverse, expected))
            XCTAssertTrue(VRViewportMotion.rotationChanged(predicted, expected))
        }

        let deviceFromReference = simd_quatf(angle: 0.8, axis: SIMD3<Float>(0, 1, 0))
        let rate = SIMD3<Double>(0, 0, 2)
        let predicted = MotionPrediction.deviceFromReference(deviceFromReference, angularVelocity: rate, lead: sampleLead)
        let deviceLocalDelta = simd_quatf(angle: Float(2 * sampleLead), axis: SIMD3<Float>(0, 0, 1))
        let expected = deviceFromReference.inverse * deviceLocalDelta
        XCTAssertFalse(VRViewportMotion.rotationChanged(predicted.inverse, expected))
    }

    func testRepeatingSampleStillMovesAtNextVSyncAndPredictionIsBounded() {
        let identity = ProjectionMath.orientation(yaw: 0, pitch: 0)
        let rate = SIMD3<Double>(0, 1, 0)
        let first = MotionPrediction.deviceFromReference(identity, angularVelocity: rate, lead: 1.0 / 120)
        let next = MotionPrediction.deviceFromReference(identity, angularVelocity: rate, lead: 2.0 / 120)
        XCTAssertTrue(VRViewportMotion.rotationChanged(first, next))
        let bounded = MotionPrediction.deviceFromReference(identity, angularVelocity: rate, lead: 0.032)
        let stale = MotionPrediction.deviceFromReference(identity, angularVelocity: rate, lead: 2)
        XCTAssertFalse(VRViewportMotion.rotationChanged(bounded, stale))
        let future = MotionPrediction.deviceFromReference(identity, angularVelocity: rate, lead: -1)
        XCTAssertFalse(VRViewportMotion.rotationChanged(future, identity))
    }

    func testAdaptiveFilterTracksStartsAndSuppressesStationaryJitter() {
        let elapsed = 1.0 / 120
        let stopped = MotionPrediction.filterWeight(angularSpeed: 0, elapsed: elapsed)
        XCTAssertEqual(stopped, MotionPrediction.filterWeight(angularSpeed: 0.04, elapsed: elapsed))
        XCTAssertLessThan(stopped, 0.4)
        XCTAssertGreaterThan(MotionPrediction.filterWeight(angularSpeed: 0.22, elapsed: elapsed), 0.85)
        XCTAssertGreaterThan(MotionPrediction.filterWeight(angularSpeed: 1, elapsed: elapsed), 0.95)
    }

    func testGravityResolvesQuaternionDirection() {
        let referenceFromDevice = screenPose(yaw: 0.3, pitch: -0.4, roll: 0.2)
        let gravity = referenceFromDevice.inverse.act(SIMD3<Float>(0, 0, -1))
        XCTAssertEqual(MotionPrediction.attitudeNeedsInverse(referenceFromDevice, gravity: gravity), false)
        XCTAssertEqual(MotionPrediction.attitudeNeedsInverse(referenceFromDevice.inverse, gravity: gravity), true)
        // Flat on a table both directions agree.
        let flat = simd_quatf(angle: 1, axis: SIMD3<Float>(0, 0, 1))
        XCTAssertNil(MotionPrediction.attitudeNeedsInverse(flat, gravity: SIMD3(0, 0, -1)))
    }

    func testQuaternionDoubleCoverAndStableYawAtBothPoles() {
        let first = screenPose(yaw: 0.7, pitch: 80 * .pi / 180)
        let negated = simd_quatf(vector: -first.vector)
        XCTAssertFalse(VRViewportMotion.rotationChanged(first, negated))
        for direction in [-1.0, 1.0] {
            var pose = GravityAlignedPose()
            _ = pose.angles(referenceFromScreen: screenPose(yaw: 0, pitch: 0))
            for degrees in stride(from: 75, through: 120, by: 1) {
                let pitch = direction * Double(degrees) * .pi / 180
                let continuous = pose.angles(referenceFromScreen: screenPose(yaw: 0.7, pitch: pitch, roll: 0.2))
                XCTAssertEqual(continuous.x, 0.7, accuracy: 0.0001)
                XCTAssertEqual(continuous.y, pitch, accuracy: 0.0001)
                XCTAssertEqual(continuous.z, 0.2, accuracy: 0.0001)
            }
        }
    }

    func testSlackIgnoresSensorNoiseButFollowsAnySlowTurn() {
        let slack = MotionPrediction.slack
        var held = SIMD3<Double>.zero
        for step in 0..<100 {
            let noise = (step.isMultiple(of: 2) ? 0.9 : -0.9) * slack
            held = MotionPrediction.settle(held, toward: SIMD3(noise, noise, 0))
        }
        XCTAssertEqual(held, .zero)
        // Steps of a twentieth of a degree fit inside the slack, yet the whole turn still arrives.
        var turned = 0.0
        for _ in 0..<1_000 {
            turned += 0.05 * .pi / 180
            held = MotionPrediction.settle(held, toward: SIMD3(turned, 0, 0))
        }
        XCTAssertEqual(held.x, turned - slack, accuracy: 0.000001)
    }

    func testHeadingStaysSteadyWhenTheViewPointsAlmostStraightDownOrUp() {
        // A phone resting on a table, or held overhead, with a twentieth of a degree of sensor noise.
        for pitch in [-88.0, 88.5] {
            var pose = GravityAlignedPose()
            let base = screenPose(yaw: 0.4, pitch: pitch * .pi / 180)
            let start = pose.angles(referenceFromScreen: base)
            for step in 0..<64 {
                let direction = Float(step) * .pi / 32
                let noise = simd_quatf(angle: 0.001, axis: SIMD3<Float>(cos(direction), sin(direction), 0))
                XCTAssertEqual(pose.angles(referenceFromScreen: noise * base).x, start.x, accuracy: 0.005)
            }
        }
    }

    func testWorldVerticalTurnPreservesElevationFromRolledAndPitchedReference() {
        for pitch in [-40.0, 0, 40] {
            for roll in [0.0, 0.38, -.pi / 2] {
                var pose = GravityAlignedPose()
                let reference = screenPose(yaw: 0.2, pitch: pitch * .pi / 180, roll: roll)
                let turned = simd_quatf(angle: -.pi / 2, axis: SIMD3<Float>(0, 0, 1)) * reference
                let first = pose.angles(referenceFromScreen: reference)
                let next = pose.angles(referenceFromScreen: turned)
                XCTAssertEqual(first.x, 0, accuracy: 0.0001)
                XCTAssertEqual(first.y, 0, accuracy: 0.0001)
                XCTAssertEqual(next.x, .pi / 2, accuracy: 0.0001)
                XCTAssertEqual(next.y, 0, accuracy: 0.0001)
                XCTAssertEqual(next.z, roll, accuracy: 0.0001)
            }
        }
    }

    func testGyroscopeReversesImmediatelyAtVR180Boundary() {
        var viewport = VRViewportMotion()
        let edge = 0.6
        let outside = viewport.angles(device: SIMD2(1.1, 0), tilt: 0, yawLimit: edge)
        let reversed = viewport.angles(device: SIMD2(1.04, 0), tilt: 0, yawLimit: edge)
        XCTAssertEqual(outside.x, edge, accuracy: 0.0001)
        XCTAssertEqual(reversed.x, edge - 0.06, accuracy: 0.0001)
    }

    func testYawStaysContinuousAcrossRepeatedFullTurns() {
        var tracking = GravityAlignedPose()
        _ = tracking.angles(referenceFromScreen: screenPose(yaw: 0, pitch: 0))
        var viewport = VRViewportMotion()
        let limit = Double.pi / 2
        for degrees in stride(from: 150, through: 570, by: 5) {
            let yaw = Double(degrees) * .pi / 180
            let pose = tracking.angles(referenceFromScreen: screenPose(yaw: yaw, pitch: 0))
            XCTAssertEqual(pose.x, yaw, accuracy: 0.00001)
            XCTAssertEqual(viewport.angles(device: SIMD2(pose.x, pose.y), tilt: 0, yawLimit: limit).x,
                           limit, accuracy: 0.00001)
        }
    }

    func testHorizonFlickDoesNotFlipPitch() {
        let yaw = 2.3
        let pitch = 0.04
        var tracking = GravityAlignedPose()
        _ = tracking.angles(referenceFromScreen: screenPose(yaw: 0, pitch: 0))
        let pose = tracking.angles(referenceFromScreen: screenPose(yaw: yaw, pitch: pitch))
        XCTAssertEqual(pose.x, yaw, accuracy: 0.00001)
        XCTAssertEqual(pose.y, pitch, accuracy: 0.00001)
    }

    func testTinyDragAtEitherBoundaryNeverJumpsWhenGyroscopeReverses() {
        let limit = 0.6
        for side in [-1.0, 1.0] {
            var original = VRViewportMotion()
            _ = original.angles(device: SIMD2(side * 1.1, 0), tilt: 0, yawLimit: limit)
            for drag in [-0.001, -0.00001, 0, 0.00001, 0.001] {
                var viewport = original
                var control = original
                viewport.rotate(yaw: drag, pitch: 0)
                _ = viewport.angles(device: SIMD2(side * 1.1, 0), tilt: 0, yawLimit: limit)
                let reverse = SIMD2(side * 1.06, 0)
                let moved = viewport.angles(device: reverse, tilt: 0, yawLimit: limit).x
                let reference = control.angles(device: reverse, tilt: 0, yawLimit: limit).x
                XCTAssertLessThanOrEqual(abs(moved - reference), abs(drag) + 0.000001)
            }
        }
    }

    @MainActor
    func testSpatialBookmarkRetainsViewAndCaptionAcrossRenderers() {
        var settings = VRSettings()
        settings.projection = .vr180
        settings.motionEnabled = false
        settings.tiltOffset = 15
        let normal = VRStateController()
        let direct = DirectVRViewport()
        let owner = NSObject()
        _ = normal.frame(settings: settings, interface: .portrait, owner: owner, resetGeneration: 0,
                         targetTimestamp: 1, frameInterval: 1 / 60.0)
        normal.rotate(yaw: 0.4, pitch: -0.12)
        normal.pinch(scale: 1.4, settings: settings)
        let before = normal.frame(settings: settings, interface: .portrait, owner: owner, resetGeneration: 0,
                                  targetTimestamp: 2, frameInterval: 1 / 60.0)
        normal.moveSubtitle()
        let mark = normal.currentView(settings: settings)
        direct.submit(.restore(mark))
        let after = direct.frame(settings: settings, orientation: .portrait, targetTimestamp: 3, interval: 1 / 60.0)
        XCTAssertFalse(VRViewportMotion.rotationChanged(before.rotation, after.rotation))
        XCTAssertEqual(before.fieldOfView, after.fieldOfView, accuracy: 0.00001)
        XCTAssertEqual(after.subtitleAnchorYaw, 0.4, accuracy: 0.00001)
    }

    func testDragReversesAtYawLimitEvenWhenEventsShareAFrame() {
        var viewport = VRViewportMotion()
        viewport.rotate(yaw: 2, pitch: 0)
        viewport.rotate(yaw: -0.01, pitch: 0)
        let view = viewport.angles(device: SIMD2(0.3, 0), tilt: 0, yawLimit: .pi / 2)
        XCTAssertEqual(view.x, .pi / 2 - 0.01, accuracy: 0.000001)
    }

    @MainActor
    func testCalibrateLevelPreservesViewInBothViewports() {
        var settings = VRSettings()
        settings.projection = .vr180
        settings.motionEnabled = false
        settings.tiltOffset = 12
        let normal = VRStateController()
        let direct = DirectVRViewport()
        let owner = NSObject()
        _ = normal.frame(settings: settings, interface: .landscapeLeft, owner: owner,
                         resetGeneration: 0, targetTimestamp: 1, frameInterval: 1.0 / 60)
        normal.rotate(yaw: 0.7, pitch: -0.15)
        direct.submit(.rotate(0.7, -0.15))
        let beforeNormal = normal.frame(settings: settings, interface: .landscapeLeft, owner: owner,
                                        resetGeneration: 0, targetTimestamp: 2, frameInterval: 1.0 / 60)
        let beforeDirect = direct.frame(settings: settings, orientation: .landscapeLeft, targetTimestamp: 2, interval: 1.0 / 60)
        normal.calibrateLevel()
        direct.submit(.calibrate)
        let afterNormal = normal.frame(settings: settings, interface: .landscapeLeft, owner: owner,
                                       resetGeneration: 0, targetTimestamp: 3, frameInterval: 1.0 / 60)
        let afterDirect = direct.frame(settings: settings, orientation: .landscapeLeft, targetTimestamp: 3, interval: 1.0 / 60)
        XCTAssertFalse(VRViewportMotion.rotationChanged(beforeNormal.rotation, afterNormal.rotation))
        XCTAssertFalse(VRViewportMotion.rotationChanged(beforeDirect.rotation, afterDirect.rotation))
        XCTAssertEqual(afterNormal.subtitleAnchorYaw, 0.7, accuracy: 0.00001)
        XCTAssertEqual(afterDirect.subtitleAnchorYaw, 0.7, accuracy: 0.00001)
    }

    @MainActor
    func testLevelResetDiscardsTiltAndPriorPoseInBothViewports() {
        var settings = VRSettings()
        settings.projection = .vr180
        settings.motionEnabled = false
        settings.tiltOffset = 20
        let normal = VRStateController()
        let direct = DirectVRViewport()
        let owner = NSObject()
        _ = normal.frame(settings: settings, interface: .landscapeLeft, owner: owner,
                         resetGeneration: 0, targetTimestamp: 1, frameInterval: 1.0 / 60)
        normal.rotate(yaw: 0.7, pitch: 0.15)
        direct.submit(.rotate(0.7, 0.15))
        _ = normal.frame(settings: settings, interface: .landscapeLeft, owner: owner,
                         resetGeneration: 0, targetTimestamp: 2, frameInterval: 1.0 / 60)
        _ = direct.frame(settings: settings, orientation: .landscapeLeft, targetTimestamp: 2, interval: 1.0 / 60)

        settings.tiltOffset = 0
        normal.recenter(generation: 1)
        direct.submit(.recenter)
        let resetNormal = normal.frame(settings: settings, interface: .landscapeLeft, owner: owner,
                                       resetGeneration: 1, targetTimestamp: 3, frameInterval: 1.0 / 60)
        let resetDirect = direct.frame(settings: settings, orientation: .landscapeLeft, targetTimestamp: 3, interval: 1.0 / 60)
        let centered = ProjectionMath.orientation(yaw: 0, pitch: 0)
        XCTAssertFalse(VRViewportMotion.rotationChanged(centered, resetNormal.rotation))
        XCTAssertFalse(VRViewportMotion.rotationChanged(centered, resetDirect.rotation))

        normal.rotate(yaw: 0.7, pitch: 0.15)
        direct.submit(.rotate(0.7, 0.15))
        _ = normal.frame(settings: settings, interface: .landscapeLeft, owner: owner,
                         resetGeneration: 1, targetTimestamp: 4, frameInterval: 1.0 / 60)
        _ = direct.frame(settings: settings, orientation: .landscapeLeft, targetTimestamp: 4, interval: 1.0 / 60)
        normal.recenter(generation: 2)
        direct.submit(.recenter)
        // A calibration queued before the next draw must see the newly centered pose.
        normal.calibrateLevel()
        direct.submit(.calibrate)
        let afterNormal = normal.frame(settings: settings, interface: .landscapeLeft, owner: owner,
                                       resetGeneration: 2, targetTimestamp: 5, frameInterval: 1.0 / 60)
        let afterDirect = direct.frame(settings: settings, orientation: .landscapeLeft, targetTimestamp: 5, interval: 1.0 / 60)
        XCTAssertFalse(VRViewportMotion.rotationChanged(centered, afterNormal.rotation))
        XCTAssertFalse(VRViewportMotion.rotationChanged(centered, afterDirect.rotation))
        XCTAssertEqual(afterNormal.subtitleAnchorYaw, 0)
        XCTAssertEqual(afterDirect.subtitleAnchorYaw, 0)
    }

    func testIntegratedInertiaMovesOnFirstCallbackAndIsRefreshRateIndependent() {
        var at120Hz = VRViewportMotion()
        var at60Hz = VRViewportMotion()
        at120Hz.startInertia(SIMD2(1, 0.5))
        at60Hz.startInertia(SIMD2(1, 0.5))
        at120Hz.advanceInertia(interval: 1.0 / 120)
        let first = at120Hz.angles(device: .zero, tilt: 0, yawLimit: nil)
        XCTAssertGreaterThan(first.x, 0)
        at120Hz.advanceInertia(interval: 1.0 / 120)
        at60Hz.advanceInertia(interval: 1.0 / 60)
        let sixty = at60Hz.angles(device: .zero, tilt: 0, yawLimit: nil)
        let oneTwenty = at120Hz.angles(device: .zero, tilt: 0, yawLimit: nil)
        XCTAssertEqual(sixty.x, oneTwenty.x, accuracy: 0.000001)
        XCTAssertEqual(sixty.y, oneTwenty.y, accuracy: 0.000001)
        at120Hz.stopInertia()
        at120Hz.advanceInertia(interval: 1.0 / 120)
        XCTAssertEqual(sixty.x, at120Hz.angles(device: .zero, tilt: 0, yawLimit: nil).x, accuracy: 0.000001)
    }

    func testTransientPinchKeepsBaseFieldOfViewAndUsesNewSliderValue() {
        var viewport = VRViewportMotion()
        let settings = VRSettings()
        viewport.zoom(scale: 1.5, base: settings.constrainedFieldOfView)
        XCTAssertLessThan(viewport.fieldOfView(base: settings.constrainedFieldOfView), settings.constrainedFieldOfView)
        XCTAssertEqual(settings.fieldOfView, 80)
        XCTAssertEqual(viewport.fieldOfView(base: 90), 90)
    }

    func testTouchScaleMatchesPerspectiveAtCentreAndPinchHalvesIt() {
        var viewport = VRViewportMotion()
        let settings = VRSettings()
        let before = viewport.touchAngles(horizontal: 0, vertical: 1, height: 400, settings: settings).y
        XCTAssertEqual(before, 2 * tan(settings.fieldOfView * .pi / 360) / 400, accuracy: 0.000001)
        viewport.zoom(scale: 2, base: settings.fieldOfView)
        let after = viewport.touchAngles(horizontal: 0, vertical: 1, height: 400, settings: settings).y
        XCTAssertEqual(after, before / 2, accuracy: 0.000001)
        _ = viewport.angles(device: .zero, tilt: 0, yawLimit: nil, roll: .pi / 2)
        let rolled = viewport.touchAngles(horizontal: 0, vertical: 1, height: 400, settings: settings)
        XCTAssertEqual(rolled.x, -after, accuracy: 0.000001)
        XCTAssertEqual(rolled.y, 0, accuracy: 0.000001)
    }

    private func screenPose(yaw: Double, pitch: Double, roll: Double = 0) -> simd_quatf {
        simd_quatf(angle: -Float(yaw), axis: SIMD3<Float>(0, 0, 1))
            * simd_quatf(angle: Float(.pi / 2 + pitch), axis: SIMD3<Float>(1, 0, 0))
            * simd_quatf(angle: Float(roll), axis: SIMD3<Float>(0, 0, 1))
    }

    func testEdgeDragOnlyAdjustsVolumeOrBrightnessWhenClearlyVertical() {
        for origin in [CGFloat(0.03), CGFloat(0.95)] {
            XCTAssertEqual(PlayerPanIntent.resolve(isVR: true, origin: origin, translation: CGPoint(x: 9, y: 4),
                                                   velocity: CGPoint(x: 120, y: 80)), .rotate)
            XCTAssertEqual(PlayerPanIntent.resolve(isVR: true, origin: origin, translation: CGPoint(x: 1, y: 2),
                                                   velocity: CGPoint(x: 5, y: 120)), .rotate)
        }
        XCTAssertEqual(PlayerPanIntent.resolve(isVR: true, origin: 0.11, translation: CGPoint(x: 2, y: 8),
                                               velocity: CGPoint(x: 20, y: 150)), .brightness)
        XCTAssertEqual(PlayerPanIntent.resolve(isVR: true, origin: 0.89, translation: CGPoint(x: 2, y: 8),
                                               velocity: CGPoint(x: 20, y: 150)), .volume)
        XCTAssertEqual(PlayerPanIntent.resolve(isVR: true, origin: 0.5, translation: CGPoint(x: 2, y: 8),
                                               velocity: CGPoint(x: 20, y: 150)), .rotate)
    }

    func testDisplayOverrideChangesOnlyAfterStableCadenceOrPowerModeChange() {
        var refresh = MPVRefreshEstimator()
        XCTAssertEqual(refresh.sample(screenMaximum: 120, lowPower: false, interval: 1.0 / 120), 120)
        for _ in 0..<14 {
            XCTAssertEqual(refresh.sample(screenMaximum: 120, lowPower: false, interval: 1.0 / 30), 120)
        }
        for _ in 0..<11 {
            XCTAssertEqual(refresh.sample(screenMaximum: 120, lowPower: false, interval: 1.0 / 60), 120)
        }
        XCTAssertEqual(refresh.sample(screenMaximum: 120, lowPower: false, interval: 1.0 / 60), 60)
        for _ in 0..<12 { _ = refresh.sample(screenMaximum: 120, lowPower: false, interval: 1.0 / 120) }
        XCTAssertEqual(refresh.sample(screenMaximum: 120, lowPower: false, interval: 1.0 / 120), 120)
        XCTAssertEqual(refresh.sample(screenMaximum: 120, lowPower: true, interval: 1.0 / 120), 60)
        XCTAssertEqual(refresh.requestedRate, 60)
    }
}
