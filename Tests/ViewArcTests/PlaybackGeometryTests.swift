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
        var tracker = GravityAlignedPose()
        let device = simd_quatf(angle: 1, axis: SIMD3<Float>(1, 0, 0))
        _ = tracker.angles(referenceFromScreen: device)
        let repeated = tracker.angles(referenceFromScreen: device)
        let recentered = ProjectionMath.orientation(yaw: repeated.x, pitch: repeated.y).act(forward)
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

    func testSourceLabelsSupportCompactAnglesAndExplicitPacking() {
        let sbs = VRSettings.inferred(name: "私人视频", sourceName: "旅行_180VRFullSBS.mp4")
        XCTAssertEqual(sbs.projection, .vr180)
        XCTAssertEqual(sbs.stereo, .sideBySide)
        XCTAssertEqual(sbs.packing, .full)

        let vertical = VRSettings.inferred(name: "360-VR Half Top and Bottom")
        XCTAssertEqual(vertical.projection, .vr360)
        XCTAssertEqual(vertical.stereo, .topBottom)
        XCTAssertEqual(vertical.packing, .half)
        XCTAssertEqual(VRSettings.inferred(name: "Boardwalk 360°").projection, .vr360)
        XCTAssertEqual(VRSettings.inferred(name: "鞍山VR180").projection, .vr180)
    }

    func testFrameRateResolutionAndOrdinaryNumbersDoNotChooseProjection() {
        for name in ["Archive.360p", "Sports.180fps", "Travel VR 360 p", "View VR 180 FPS",
                     "Film 360", "Scene 180 4K", "Oven 180°C", "Family Video"] {
            let settings = VRSettings.inferred(name: name, width: 3840, height: 1920)
            XCTAssertFalse(settings.usesMetal, name)
        }
    }

    func testEquirectangularAspectNarrowsOnlyUnambiguousCandidates() {
        XCTAssertEqual(VRSettings.inferred(name: "Equirectangular", width: 3072, height: 3072).projection, .vr180)
        XCTAssertEqual(VRSettings.inferred(name: "Equirect", width: 4096, height: 2048).projection, .vr360)

        let ambiguous = VRSettings.inferred(name: "Equirectangular SBS", width: 4096, height: 2048)
        XCTAssertEqual(ambiguous.projection, .flat)
        XCTAssertEqual(ambiguous.stereo, .sideBySide)
        let explicit = VRSettings.inferred(name: "Equirectangular Full SBS", width: 4096, height: 2048)
        XCTAssertEqual(explicit.projection, .vr180)
        XCTAssertEqual(explicit.packing, .full)

        let conflict = VRSettings.inferred(name: "VR180", sourceName: "Video VR360", width: 4096, height: 2048)
        XCTAssertEqual(conflict.projection, .flat)
    }

    func testDirectional3DAliasesNeedCompatibleSphericalDimensions() {
        let horizontal = VRSettings.inferred(name: "VR180 3DH", width: 3840, height: 1920)
        XCTAssertEqual(horizontal.stereo, .sideBySide)
        XCTAssertEqual(horizontal.packing, .full)
        let vertical = VRSettings.inferred(name: "VR360 3DV", width: 2880, height: 2880)
        XCTAssertEqual(vertical.stereo, .topBottom)
        XCTAssertEqual(vertical.packing, .full)
        XCTAssertEqual(VRSettings.inferred(name: "VR180 3DH", width: 1920, height: 3840).stereo, .mono)
        XCTAssertEqual(VRSettings.inferred(name: "Movie 3DH", width: 3840, height: 1920).stereo, .mono)
        XCTAssertEqual(VRSettings.inferred(name: "VR180 3DV").stereo, .mono)
    }

    func testLayoutMetadataIsAuthoritativeAndUnrelatedPackingWordsAreIgnored() {
        let known = VRSettings.inferred(name: "Title Full SBS", width: 1920, height: 1080,
                                        video3DFormat: "HalfTopAndBottom")
        XCTAssertEqual(known.projection, .flat)
        XCTAssertEqual(known.stereo, .topBottom)
        XCTAssertEqual(known.packing, .half)
        let byName = VRSettings.inferred(name: "Full Moon SBS")
        XCTAssertEqual(byName.stereo, .sideBySide)
        XCTAssertEqual(byName.packing, .automatic)
    }

    func testVR180TagOutranksExplicitVR360AndFullTopBottomGeometry() {
        let result = VRSettings.inferred(name: "Labelled VR360", width: 4096, height: 4096,
                                         video3DFormat: "FullTopAndBottom", tags: ["VR360", "VR180", "VR全景", "真8K"])
        XCTAssertEqual(result.projection, .vr180)
        XCTAssertEqual(result.stereo, .topBottom)
        XCTAssertEqual(result.packing, .full)
    }

    func testPanoramaHintAndFullStereoGeometryResolveSupportedAngles() {
        let sideBySide = VRSettings.inferred(name: "Sample", width: 3840, height: 1984,
                                             video3DFormat: "FullSideBySide", tags: ["VR全景", "真8K"])
        XCTAssertEqual(sideBySide.projection, .vr180)
        XCTAssertEqual(sideBySide.stereo, .sideBySide)
        XCTAssertEqual(sideBySide.packing, .full)

        let topBottom = VRSettings.inferred(name: "山谷全景", width: 3000, height: 3072,
                                            video3DFormat: "FullTopAndBottom")
        XCTAssertEqual(topBottom.projection, .vr360)
        XCTAssertEqual(topBottom.stereo, .topBottom)
        XCTAssertEqual(topBottom.packing, .full)

        let explicit = VRSettings.inferred(name: "VR360", width: 3840, height: 1920,
                                           video3DFormat: "FullSideBySide", tags: ["VR全景"])
        XCTAssertEqual(explicit.projection, .vr360)
    }

    func testPlain3DAndResolutionLabelsPreserveFlatProjection() {
        let sideBySide = VRSettings.inferred(name: "Film 3D", width: 3840, height: 1920,
                                             video3DFormat: "FullSideBySide", tags: ["真8K"])
        XCTAssertEqual(sideBySide.projection, .flat)
        XCTAssertEqual(sideBySide.stereo, .sideBySide)
        XCTAssertEqual(sideBySide.packing, .full)
        let topBottom = VRSettings.inferred(name: "Film 3D", width: 2048, height: 2048,
                                            video3DFormat: "FullTopAndBottom")
        XCTAssertEqual(topBottom.projection, .flat)
        XCTAssertEqual(topBottom.stereo, .topBottom)

        let half = VRSettings.inferred(name: "Sample", width: 3840, height: 1920,
                                       video3DFormat: "HalfSideBySide", tags: ["VR全景"])
        XCTAssertEqual(half.projection, .flat)
        let mismatch = VRSettings.inferred(name: "Sample VR", width: 3840, height: 2160,
                                           video3DFormat: "FullSideBySide")
        XCTAssertEqual(mismatch.projection, .flat)
    }

    func testRecognizesAdvancedProjectionHintsAndRejectsUnknownLens() {
        let fixtures: [(String, VRProjection)] = [
            ("VR180 Dual Fisheye HSBS", .fisheye180), ("VR180FisheyeSBS", .fisheye180),
            ("VR360 Cube Map TB", .cubemap3x2), ("VR360 EAC", .eac360), ("双鱼眼VR180", .fisheye180),
            ("Sample_MKX200", .fisheye200), ("Sample_MKX220", .fisheye220), ("Sample_RF52", .fisheye190),
        ]
        for (name, projection) in fixtures {
            let detection = VRSettings.detected(name: name, width: 4096, height: 2048)
            XCTAssertFalse(detection.unsupportedProjection, name)
            XCTAssertEqual(detection.settings.projection, projection, name)
        }
        let dual = VRSettings.detected(name: "Undocumented dual fisheye")
        XCTAssertEqual(dual.settings.projection, .fisheye180)
        XCTAssertEqual(dual.settings.stereo, .sideBySide)
        XCTAssertTrue(VRSettings.detected(name: "Fisheye video").unsupportedProjection)
    }

    func testInfersCompoundAngleTokensAndPreservesSwap() {
        let reversed = VRSettings.inferred(name: "Example_180_RL")
        XCTAssertEqual(reversed.projection, .vr180)
        XCTAssertEqual(reversed.stereo, .sideBySide)
        XCTAssertEqual(reversed.effectiveEye, .right)
        XCTAssertEqual(VRSettings.inferred(name: "Example_180x180_3dv").stereo, .topBottom)
        let video = VRSettings.inferred(name: "Unnamed", width: 8192, height: 4096)
        XCTAssertEqual(video.projection, .flat)
        XCTAssertTrue(video.suggestsPanorama(width: 8192, height: 4096))
    }

    func testVR180PanClampsManualYawBeforeReversing() {
        var viewport = VRViewportMotion()
        let edge = ProjectionMath.yawLimit(verticalFOV: VRSettings().constrainedFieldOfView, viewportAspect: 2)
        viewport.rotate(yaw: 4, pitch: 0)
        let prior = viewport.angles(device: .zero, tilt: 0, yawLimit: edge).x
        XCTAssertEqual(prior, edge, accuracy: 0.0001)
        viewport.rotate(yaw: -0.01, pitch: 0)
        XCTAssertLessThan(viewport.angles(device: .zero, tilt: 0, yawLimit: edge).x, prior)
    }

    func testPoseSeparatesRollFromYawAndPitch() {
        let yaw: Double = 0.65
        let pitch: Double = -0.3
        let roll: Float = 0.4
        let rotation = ProjectionMath.orientation(yaw: yaw, pitch: pitch)
            * simd_quatf(angle: roll, axis: SIMD3<Float>(0, 0, 1))
        let coordinates = ProjectionMath.yawPitchRoll(rotation)
        XCTAssertEqual(coordinates.x, Float(yaw), accuracy: 0.0001)
        XCTAssertEqual(coordinates.y, Float(pitch), accuracy: 0.0001)
        XCTAssertEqual(coordinates.z, roll, accuracy: 0.0001)
    }

    private func assertUV(_ actual: SIMD2<Float>, _ u: Float, _ v: Float,
                          file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(actual.x, u, accuracy: 0.0001, file: file, line: line)
        XCTAssertEqual(actual.y, v, accuracy: 0.0001, file: file, line: line)
    }
}
