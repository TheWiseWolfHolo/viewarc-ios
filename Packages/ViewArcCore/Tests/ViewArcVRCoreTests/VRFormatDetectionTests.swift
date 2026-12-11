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

    func testChineseReleaseNamesAndFullWidthCharacters() {
        let fixtures: [(String, VRProjection, VRStereoLayout, StereoPacking)] = [
            ("360° 多人环绕体验", .vr360, .mono, .automatic),
            ("３６０度環視 ３Ｄ上下", .vr360, .topBottom, .automatic),
            ("180度 左右格式 半宽", .vr180, .sideBySide, .half),
            ("VR180 上下3D 全高", .vr180, .topBottom, .full),
            ("全景 VR360 上下格式 半高", .vr360, .topBottom, .half),
            ("3D 上下立体", .flat, .topBottom, .automatic),
            ("上下立體_半高", .flat, .topBottom, .half),
            ("左右3D 全寬", .flat, .sideBySide, .full),
            ("3D左右 半寬", .flat, .sideBySide, .half),
            ("电影 [半高]", .flat, .topBottom, .half),
            ("180度柱面 左右格式", .cylindrical180, .sideBySide, .automatic),
            ("360度 前后双鱼眼", .dualFisheye360, .mono, .automatic),
            ("VR360 DFisheye Full TB", .dualFisheye360, .topBottom, .full),
        ]
        for (name, projection, layout, packing) in fixtures {
            let result = VRFormatDetection.detected(name: name)
            XCTAssertEqual(result.projection, projection, name)
            XCTAssertEqual(result.stereo, layout, name)
            XCTAssertEqual(result.packing, packing, name)
            XCTAssertFalse(result.unsupportedProjection, name)
        }
    }

    func testGeometryFillsMissingStereoLayoutOnlyForKnownAngles() {
        let fixtures: [(String, Int, Int, VRProjection, VRStereoLayout)] = [
            ("360度 环绕", 3840, 3840, .vr360, .topBottom),
            ("360° 环视", 7680, 1920, .vr360, .sideBySide),
            ("VR180", 3840, 1920, .vr180, .sideBySide),
            ("VR180", 1920, 3840, .vr180, .topBottom),
            ("VR360", 3840, 1920, .vr360, .mono),
            ("VR180", 1920, 1920, .vr180, .mono),
            ("VR360 2D", 3840, 3840, .vr360, .mono),
            ("VR180 左右格式 上下格式", 3840, 1920, .vr180, .mono),
            ("电影 全景声", 3840, 1920, .flat, .mono),
            ("普通电影", 3840, 3840, .flat, .mono),
            ("普通电影", 7680, 1920, .flat, .mono),
        ]
        for (name, width, height, projection, layout) in fixtures {
            let result = VRFormatDetection.detected(name: name, width: width, height: height)
            XCTAssertEqual(result.projection, projection, name)
            XCTAssertEqual(result.stereo, layout, name)
            XCTAssertEqual(result.packing, layout == .mono ? .automatic : .full, name)
        }
    }

    func testEpisodeApproximationResolutionAndAudioMarkersStayFlat() {
        for name in ["动画上下集", "电影上下部", "教程上下冊", "3D 上下篇", "片长180分钟左右", "３６０ｐ １８０ＦＰＳ",
                     "电影 Dolby E-AC-3 5.1", "Movie EAC-3 1080p", "360 Hz 环绕声", "180 p 3D",
                     "VR 640 × 360", "3D clip 180×180", "3D 全高清", "立体声 半高清", "3D 全宽屏", "360x360", "VR 180 幀", "环视 360帧", "3D 左右为难"] {
            let result = VRFormatDetection.detected(name: name, width: 1920, height: 1080)
            XCTAssertEqual(result.projection, .flat, name)
            XCTAssertEqual(result.stereo, .mono, name)
        }
        let stereo = VRFormatDetection.detected(name: "Movie 左右格式 360 p 180 fps")
        XCTAssertEqual(stereo.projection, .flat)
        XCTAssertEqual(stereo.stereo, .sideBySide)
    }
}
