import XCTest
import ViewArcVRCore

final class VRFormatDetectionTests: XCTestCase {
    func testExplicitVR180TagWinsOverConflictingFileName() {
        let detected = VRFormatDetection.detected(name: "Demo VR360", width: 7680, height: 3840,
            video3DFormat: "FullSideBySide", tags: ["VR180", "VR全景", "真8K"])
        XCTAssertEqual(detected.projection, .vr180)
        XCTAssertEqual(detected.stereo, .sideBySide)
        XCTAssertEqual(detected.packing, .full)
    }

    func testFullPackingInfersProjectionUsingPanoramaEvidence() {
        let sideBySide = VRFormatDetection.detected(name: "VR 全景", width: 3840, height: 1920,
                                                     video3DFormat: "FullSideBySide")
        let topBottom = VRFormatDetection.detected(name: "全景", width: 3840, height: 3840,
                                                   video3DFormat: "FullTopAndBottom")
        let ordinary = VRFormatDetection.detected(name: "Film 3D", width: 3840, height: 1920,
                                                  video3DFormat: "FullSideBySide")
        XCTAssertEqual(sideBySide.projection, .vr180)
        XCTAssertEqual(sideBySide.packing, .full)
        XCTAssertEqual(topBottom.projection, .vr360)
        XCTAssertEqual(topBottom.stereo, .topBottom)
        XCTAssertEqual(ordinary.projection, .flat)
        XCTAssertEqual(ordinary.stereo, .sideBySide)
    }

    func testOnlyRecognizedFisheyeHintsChooseAFisheyeProjection() {
        let generic = VRFormatDetection.detected(name: "Fisheye video")
        let identified = VRFormatDetection.detected(name: "Demo VR180 dual fisheye")
        XCTAssertTrue(generic.unsupportedProjection)
        XCTAssertEqual(generic.projection, .flat)
        XCTAssertFalse(identified.unsupportedProjection)
        XCTAssertEqual(identified.projection, .fisheye180)
        XCTAssertEqual(identified.stereo, .sideBySide)
    }

    func testDirectoryAngleSuppliesPanoramaContextToAChildPart() {
        let part = VRFormatDetection.detected(name: "part 02", width: 4096, height: 2048,
                                              video3DFormat: "FullSideBySide", contextNames: ["VR180"])
        XCTAssertEqual(part.projection, .vr180)
        XCTAssertEqual(part.stereo, .sideBySide)
        XCTAssertEqual(part.packing, .full)
    }

    func testOnlyHighResolutionFullSideBySideWithNearSquareEyesIsInferredWithoutLabels() {
        let detected = VRFormatDetection.detected(name: "Feature", width: 5120, height: 2560,
                                                  video3DFormat: "FullSideBySide")
        XCTAssertEqual(detected.projection, .vr180)
        XCTAssertEqual(detected.stereo, .sideBySide)
        XCTAssertEqual(detected.packing, .full)
        XCTAssertEqual(VRFormatDetection.detected(name: "Feature", width: 5119, height: 2560,
                                                  video3DFormat: "FullSideBySide").projection, .flat)
        XCTAssertEqual(VRFormatDetection.detected(name: "Feature", width: 6144, height: 2800,
                                                  video3DFormat: "FullSideBySide").projection, .flat)
        XCTAssertEqual(VRFormatDetection.detected(name: "Feature", width: 5120, height: 2560,
                                                  video3DFormat: "HalfSideBySide").projection, .flat)
    }

    func testRateAndResolutionTokensWithStereoStayFlat() {
        let detected = VRFormatDetection.detected(name: "Sports SBS 360p 180fps", width: 1920, height: 1080)
        XCTAssertEqual(detected.projection, .flat)
        XCTAssertEqual(detected.stereo, .sideBySide)
    }
}
