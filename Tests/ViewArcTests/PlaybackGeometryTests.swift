import Foundation
import XCTest
import simd
@testable import ViewArc

final class PlaybackGeometryTests: XCTestCase {
    func testEquirectangularCardinalDirectionsAndPole() throws {
        assertUV(try XCTUnwrap(ProjectionMath.textureCoordinate(direction: SIMD3(0, 0, 1), projection: .vr360)), 0.5, 0.5)
        assertUV(try XCTUnwrap(ProjectionMath.textureCoordinate(direction: SIMD3(1, 0, 0), projection: .vr360)), 0.75, 0.5)
        assertUV(try XCTUnwrap(ProjectionMath.textureCoordinate(direction: SIMD3(-1, 0, 0), projection: .vr360)), 0.25, 0.5)
        assertUV(try XCTUnwrap(ProjectionMath.textureCoordinate(direction: SIMD3(0, 0, -1), projection: .vr360)), 0, 0.5)
        assertUV(try XCTUnwrap(ProjectionMath.textureCoordinate(direction: SIMD3(0, 1, 0), projection: .vr360)), 0.5, 0)
    }

    func testVR180RejectsBackHemisphereAndRetainsOuterEdges() throws {
        XCTAssertNil(ProjectionMath.textureCoordinate(direction: SIMD3(0, 0, -1), projection: .vr180))
        assertUV(try XCTUnwrap(ProjectionMath.textureCoordinate(direction: SIMD3(-1, 0, 0), projection: .vr180)), 0, 0.5)
        assertUV(try XCTUnwrap(ProjectionMath.textureCoordinate(direction: SIMD3(1, 0, 0), projection: .vr180)), 1, 0.5)
    }

    func testPackedStereoscopySelectsTheExpectedEye() {
        let sbs = ProjectionMath.eyeTransform(layout: .sideBySide, eye: .right)
        assertUV(sbs.scale, 0.5, 1)
        assertUV(sbs.offset, 0.5, 0)
        let tb = ProjectionMath.eyeTransform(layout: .topBottom, eye: .right)
        assertUV(tb.scale, 1, 0.5)
        assertUV(tb.offset, 0, 0.5)
        assertUV(ProjectionMath.eyeTransform(layout: .topBottom, eye: .left).offset, 0, 0)
    }

    func testViewResetAndYawUseTheExpectedProjectionDirection() {
        let forward = SIMD3<Float>(0, 0, 1)
        let turned = ProjectionMath.orientation(yaw: .pi / 2, pitch: 0).act(forward)
        XCTAssertEqual(turned.x, 1, accuracy: 0.0001)
        let recentered = ProjectionMath.relativeDeviceOrientation(reference: .init(angle: 1, axis: SIMD3(0, 0, 1)),
                                                                  current: .init(angle: 1, axis: SIMD3(0, 0, 1))).act(forward)
        XCTAssertEqual(recentered.z, 1, accuracy: 0.0001)
        let tilt = ProjectionMath.orientation(yaw: 0, pitch: .pi / 3).act(forward)
        XCTAssertEqual(tilt.y, sin(.pi / 3), accuracy: 0.0001)
    }

    func testInferenceUsesExplicitHintsAndLeavesOrdinaryAspectRatiosFlat() {
        XCTAssertEqual(VRSettings.inferred(name: "家庭视频", width: 3840, height: 1920).projection, .flat)
        let stereo = VRSettings.inferred(name: "Sample.VR180.HSBS.mp4")
        XCTAssertEqual(stereo.projection, .vr180)
        XCTAssertEqual(stereo.stereo, .sideBySide)
        XCTAssertEqual(stereo.packing, .half)
        XCTAssertEqual(stereo.flatAspect(for: 1.75), 1.75)
        XCTAssertEqual(VRSettings.inferred(name: "Sample.SBS.mp4").flatAspect(for: 3.5), 1.75)
    }

    private func assertUV(_ actual: SIMD2<Float>, _ u: Float, _ v: Float,
                          file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(actual.x, u, accuracy: 0.0001, file: file, line: line)
        XCTAssertEqual(actual.y, v, accuracy: 0.0001, file: file, line: line)
    }
}
