import simd
import UIKit
import XCTest
@testable import ViewArc

final class VRViewportMotionTests: XCTestCase {
    func testPredictionUsesLocalGyroscopeAxesAndPanoramaSigns() {
        let identity = ProjectionMath.orientation(yaw: 0, pitch: 0)
        let sampleLead = 0.024
        let presets: [(rate: SIMD3<Double>, axis: SIMD3<Float>)] = [
            (SIMD3(2, 0, 0), SIMD3(-1, 0, 0)),
            (SIMD3(0, 2, 0), SIMD3(0, -1, 0)),
            (SIMD3(0, 0, 2), SIMD3(0, 0, 1)),
        ]
        for (rate, panoramaAxis) in presets {
            let predicted = MotionPrediction.deviceFromReference(identity, angularVelocity: rate, lead: sampleLead)
            let panorama = ProjectionMath.relativeDeviceOrientation(reference: identity, current: predicted.inverse)
            let expected = simd_quatf(angle: Float(2 * sampleLead), axis: panoramaAxis)
            XCTAssertFalse(VRViewportMotion.rotationChanged(panorama, expected))
            XCTAssertTrue(VRViewportMotion.rotationChanged(panorama, expected.inverse))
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

    func testQuaternionDoubleCoverAndStableYawAtPole() {
        let first = ProjectionMath.orientation(yaw: 0.7, pitch: 80 * .pi / 180)
        let negated = simd_quatf(vector: -first.vector)
        XCTAssertFalse(VRViewportMotion.rotationChanged(first, negated))
        let nearPole = ProjectionMath.orientation(yaw: 1.1, pitch: 89 * .pi / 180)
        let held = VRViewportMotion.deviceAngles(nearPole, previousYaw: 0.7, horizonLock: true)
        XCTAssertEqual(held.x, 0.7, accuracy: 0.0001)
        let afterPole = ProjectionMath.orientation(yaw: 0.7, pitch: 105 * .pi / 180)
        let continuous = VRViewportMotion.deviceAngles(afterPole, previousYaw: held.x, horizonLock: true)
        XCTAssertEqual(continuous.x, 0.7, accuracy: 0.0001)
        XCTAssertGreaterThan(continuous.y, .pi / 2)
    }

    func testGyroscopeReversesImmediatelyAtVR180Boundary() {
        var viewport = VRViewportMotion()
        let edge = 0.6
        let outside = viewport.angles(device: SIMD2(1.1, 0), tilt: 0, yawLimit: edge)
        let reversed = viewport.angles(device: SIMD2(1.04, 0), tilt: 0, yawLimit: edge)
        XCTAssertEqual(outside.x, edge, accuracy: 0.0001)
        XCTAssertEqual(reversed.x, edge - 0.06, accuracy: 0.0001)
    }

    func testIntegratedInertiaMovesOnFirstCallbackAndIsRefreshRateIndependent() {
        var at120Hz = VRViewportMotion()
        var at60Hz = VRViewportMotion()
        at120Hz.startInertia(SIMD2(1, 0.5))
        at60Hz.startInertia(SIMD2(1, 0.5))
        at120Hz.advanceInertia(interval: 1.0 / 120)
        XCTAssertGreaterThan(at120Hz.manualAngles.x, 0)
        at120Hz.advanceInertia(interval: 1.0 / 120)
        at60Hz.advanceInertia(interval: 1.0 / 60)
        XCTAssertEqual(at60Hz.manualAngles.x, at120Hz.manualAngles.x, accuracy: 0.000001)
        XCTAssertEqual(at60Hz.manualAngles.y, at120Hz.manualAngles.y, accuracy: 0.000001)
        at120Hz.stopInertia()
        at120Hz.advanceInertia(interval: 1.0 / 120)
        XCTAssertEqual(at60Hz.manualAngles.x, at120Hz.manualAngles.x, accuracy: 0.000001)
    }

    func testTransientPinchKeepsBaseFieldOfViewAndUsesNewSliderValue() {
        var viewport = VRViewportMotion()
        let settings = VRSettings()
        viewport.zoom(scale: 1.5, base: settings.constrainedFieldOfView)
        XCTAssertLessThan(viewport.fieldOfView(base: settings.constrainedFieldOfView), settings.constrainedFieldOfView)
        XCTAssertEqual(settings.fieldOfView, 80)
        XCTAssertEqual(viewport.fieldOfView(base: 90), 90)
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
