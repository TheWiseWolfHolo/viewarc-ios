import CoreMedia
import Foundation
import XCTest
@testable import ViewArc

final class EmbeddedVRVideoFormatTests: XCTestCase {
    func testHalfEquirectangularAndSideBySideComeFromFormatDescription() throws {
        let description = try makeDescription(projection: kCMFormatDescriptionProjectionKind_HalfEquirectangular,
                                              packing: kCMFormatDescriptionViewPackingKind_SideBySide)
        let metadata = EmbeddedVRVideoFormat(descriptions: [description])
        let result = metadata.refining(VRVideoFormat(settings: VRSettings()), nameIndicatesUnsupportedProjection: false)
        XCTAssertEqual(result.projection, .vr180)
        XCTAssertEqual(result.stereo, .sideBySide)
        XCTAssertEqual(result.packing, .automatic)
    }

    func testConflictingProjectionsDoNotOverrideTheExistingDetection() throws {
        let full = try makeDescription(projection: kCMFormatDescriptionProjectionKind_Equirectangular)
        let half = try makeDescription(projection: kCMFormatDescriptionProjectionKind_HalfEquirectangular)
        let inferred = VRVideoFormat(settings: VRSettings.inferred(name: "Fixture VR180"))
        let metadata = EmbeddedVRVideoFormat(descriptions: [full, half])
        XCTAssertEqual(metadata.refining(inferred, nameIndicatesUnsupportedProjection: false), inferred)
    }

    func testApplyingAFormatRetainsViewingControls() {
        var saved = VRSettings()
        saved.motionEnabled = true
        saved.fieldOfView = 68
        saved.eye = .right
        VRVideoFormat(settings: VRSettings.inferred(name: "Fixture VR360 SBS")).apply(to: &saved)
        XCTAssertEqual(saved.projection, .vr360)
        XCTAssertEqual(saved.stereo, .sideBySide)
        XCTAssertEqual(saved.fieldOfView, 68)
        XCTAssertEqual(saved.eye, .right)
        XCTAssertTrue(saved.motionEnabled)
    }

    func testStereoMetadataDoesNotDiscardKnownHalfWidthPacking() throws {
        let description = try makeDescription(projection: kCMFormatDescriptionProjectionKind_Rectilinear,
                                              packing: kCMFormatDescriptionViewPackingKind_SideBySide)
        let metadata = EmbeddedVRVideoFormat(descriptions: [description])
        let inferred = VRVideoFormat(settings: VRSettings.inferred(name: "Fixture VR180 HSBS"))
        let result = metadata.refining(inferred, nameIndicatesUnsupportedProjection: false)
        XCTAssertEqual(result.stereo, .sideBySide)
        XCTAssertEqual(result.packing, .half)
    }

    private func makeDescription(projection: CFString, packing: CFString? = nil) throws -> CMFormatDescription {
        var extensions = [kCMFormatDescriptionExtension_ProjectionKind as String: projection]
        if let packing { extensions[kCMFormatDescriptionExtension_ViewPackingKind as String] = packing }
        var description: CMFormatDescription?
        let status = CMVideoFormatDescriptionCreate(allocator: kCFAllocatorDefault, codecType: kCMVideoCodecType_H264,
            width: 1920, height: 1080, extensions: extensions as CFDictionary, formatDescriptionOut: &description)
        XCTAssertEqual(status, 0)
        return try XCTUnwrap(description)
    }
}
