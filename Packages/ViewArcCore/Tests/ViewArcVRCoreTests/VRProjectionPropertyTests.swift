import Foundation
import XCTest
import ViewArcVRCore

final class VRProjectionPropertyTests: XCTestCase {
    func testDetectionKeepsMonoEyeOrderAndResolvesCompoundTags() {
        var random = VRPropertySeed(state: 0x8163c6)
        for trial in 0..<160 {
            let prefix = "Episode \(random.next() % 10_000)"
            let layout: VRStereoLayout = trial.isMultiple(of: 2) ? .sideBySide : .topBottom
            let direction = layout == .sideBySide ? "3Dh" : "3Dv"
            let detected = VRFormatDetection.detected(name: prefix, tags: ["180x180 \(direction)"])
            XCTAssertEqual(detected.projection, .vr180)
            XCTAssertEqual(detected.stereo, layout)
            XCTAssertFalse(detected.eyeSwap)

            let reversed = trial.isMultiple(of: 2) ? "RL" : "BT"
            let explicit = VRFormatDetection.detected(name: "\(prefix) VR180 \(reversed)", tags: ["mono"])
            XCTAssertEqual(explicit.stereo, .mono)
            XCTAssertFalse(explicit.eyeSwap)
            let conflicting = VRFormatDetection.detected(name: "\(prefix) RL BT")
            XCTAssertEqual(conflicting.stereo, .mono)
            XCTAssertFalse(conflicting.eyeSwap)

            let unit = ["180fps", "360p", "180 fps", "360 p"][trial % 4]
            let frameRate = VRFormatDetection.detected(name: "\(prefix) \(unit)", tags: ["Stereo"])
            XCTAssertEqual(frameRate.projection, .flat)
            XCTAssertEqual(frameRate.stereo, .mono)
            XCTAssertFalse(frameRate.eyeSwap)
        }
    }

    func testVR180IncludesBothHorizonEdgesAndRoundTripsWithinTheHemisphere() throws {
        var random = VRPropertySeed(state: 0x29a5ff)
        for trial in 0..<160 {
            let y = Float(random.unit() * 12 - 6)
            let side: Float = trial.isMultiple(of: 2) ? -1 : 1
            let x = side * Float(0.1 + random.unit() * 12)
            let border = try XCTUnwrap(EquirectangularProjection.textureCoordinate(
                direction: SIMD3(x, y, 0), hemispherical: true
            ))
            XCTAssertEqual(border.x, side > 0 ? 1 : 0, accuracy: 0.000_001)
            XCTAssertNil(EquirectangularProjection.textureCoordinate(
                direction: SIMD3(x, y, -0.000_01), hemispherical: true
            ))
            let u = Float(0.01 + random.unit() * 0.98)
            let v = Float(0.01 + random.unit() * 0.98)
            let longitude = (u - 0.5) * Float.pi
            let latitude = (0.5 - v) * Float.pi
            let direction = SIMD3(sin(longitude) * cos(latitude), sin(latitude), cos(longitude) * cos(latitude))
            let texture = try XCTUnwrap(EquirectangularProjection.textureCoordinate(direction: direction, hemispherical: true))
            XCTAssertEqual(texture.x, u, accuracy: 0.000_01)
            XCTAssertEqual(texture.y, v, accuracy: 0.000_01)
        }
    }

    func testFisheyeCalibrationConstrainsFiniteAndInvalidInputs() {
        var random = VRPropertySeed(state: 0xe51ff0)
        for trial in 0..<160 {
            func value(_ extent: Double, _ fallback: Double = .nan) -> Double {
                trial.isMultiple(of: 11) ? fallback : (random.unit() * 2 - 1) * extent
            }
            let raw = VRFisheyeCalibration(fieldOfView: value(400), curve: .stereographic,
                                           circleScale: value(4, .infinity), offsetX: value(2), offsetY: value(2),
                                           eyeOffsetX: value(2), eyeOffsetY: value(2), radialWarp: value(3), aspectMode: .fillEye)
            let clamped = raw.constrained
            XCTAssertTrue((140...250).contains(clamped.fieldOfView))
            XCTAssertTrue((0.5...1.5).contains(clamped.circleScale))
            for offset in [clamped.offsetX, clamped.offsetY, clamped.radialWarp] {
                XCTAssertTrue((-0.25...0.25).contains(offset))
            }
            for offset in [clamped.eyeOffsetX, clamped.eyeOffsetY] {
                XCTAssertTrue((-0.15...0.15).contains(offset))
            }
            if trial.isMultiple(of: 11) { XCTAssertEqual(clamped.fieldOfView, 180) }
            XCTAssertEqual(clamped, clamped.constrained)
            XCTAssertEqual(clamped.curve, raw.curve)
            XCTAssertEqual(clamped.aspectMode, raw.aspectMode)
        }
    }

    func testEACBoundsLeaveEqualPaddingOnBothSidesOfEverySeam() {
        var random = VRPropertySeed(state: 0xd62397)
        for trial in 0..<160 {
            let paddingX = trial.isMultiple(of: 5) ? 0 : 2.0 / (128 + random.unit() * 8_000)
            let paddingY = trial.isMultiple(of: 7) ? 0 : 2.0 / (64 + random.unit() * 8_000)
            for row in 0..<2 {
                for column in 0..<3 {
                    let bounds = EACProjectionReference.tileBounds(gridX: column, gridY: row,
                                                                   paddingX: paddingX, paddingY: paddingY)
                    let left = Double(column) / 3
                    let right = Double(column + 1) / 3
                    let top = Double(row) * 0.5
                    let bottom = Double(row + 1) * 0.5
                    XCTAssertEqual(bounds.lower.x - left, paddingX, accuracy: 1e-14)
                    XCTAssertEqual(right - bounds.upper.x, paddingX, accuracy: 1e-14)
                    XCTAssertEqual(bounds.lower.y - top, paddingY, accuracy: 1e-14)
                    XCTAssertEqual(bottom - bounds.upper.y, paddingY, accuracy: 1e-14)
                    XCTAssertGreaterThan(bounds.upper.x, bounds.lower.x)
                    XCTAssertGreaterThan(bounds.upper.y, bounds.lower.y)
                    if column >= 1 {
                        let previous = EACProjectionReference.tileBounds(gridX: column - 1, gridY: row,
                                                                         paddingX: paddingX, paddingY: paddingY)
                        XCTAssertLessThanOrEqual(previous.upper.x, bounds.lower.x)
                        if paddingX > 0 { XCTAssertLessThan(previous.upper.x, bounds.lower.x) }
                    }
                    if row == 1 {
                        let previous = EACProjectionReference.tileBounds(gridX: column, gridY: 0,
                                                                         paddingX: paddingX, paddingY: paddingY)
                        XCTAssertLessThanOrEqual(previous.upper.y, bounds.lower.y)
                        if paddingY > 0 { XCTAssertLessThan(previous.upper.y, bounds.lower.y) }
                    }
                }
            }
        }
    }
}

private struct VRPropertySeed {
    var state: UInt64

    mutating func next() -> UInt64 {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return state
    }

    mutating func unit() -> Double { Double(next() >> 11) / 9_007_199_254_740_992 }
}
