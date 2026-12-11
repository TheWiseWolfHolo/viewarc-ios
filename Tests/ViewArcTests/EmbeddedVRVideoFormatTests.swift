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

    func testST3DModesPreserveDeclaredEyeOrderAndMono() throws {
        let fixtures: [(UInt8, VRStereoLayout, Bool)] = [
            (0, .mono, false), (1, .topBottom, false), (2, .sideBySide, false), (4, .sideBySide, true),
        ]
        for (mode, expectedLayout, expectedSwap) in fixtures {
            let description = try makeDescription(projection: kCMFormatDescriptionProjectionKind_Equirectangular,
                                                  atoms: ["st3d": Data([0, 0, 0, 0, mode])], width: 3840, height: 3840)
            let result = EmbeddedVRVideoFormat(descriptions: [description])
                .refining(VRVideoFormat(settings: VRSettings()), nameIndicatesUnsupportedProjection: false)
            XCTAssertEqual(result.stereo, expectedLayout)
            XCTAssertEqual(result.eyeSwap, expectedSwap)
            XCTAssertEqual(result.sourceDeclaresMono, mode == 0)
        }
    }

    func testSV3DCubePaddingSurvivesFormatApplicationAndPersistence() throws {
        let cube = box("cbmp", payload: [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 3])
        let description = try makeDescription(atoms: ["sv3d": Data(box("proj", payload: cube))])
        let format = EmbeddedVRVideoFormat(descriptions: [description])
            .refining(VRVideoFormat(settings: VRSettings()), nameIndicatesUnsupportedProjection: false)
        XCTAssertEqual(format.projection, .cubemap3x2)
        XCTAssertEqual(format.cubePadding, 3)
        var settings = VRSettings()
        let stored = try JSONDecoder().decode(VRVideoFormat.self, from: JSONEncoder().encode(format))
        stored.apply(to: &settings)
        XCTAssertEqual(settings.projectionParameters.w, 3)
    }

    func testCentredSV3DHalfSphereUsesGeometryWhenStereoIsAbsent() throws {
        let equi = box("equi", payload: Array(repeating: 0, count: 12) + [0x40, 0, 0, 0, 0x40, 0, 0, 0])
        let description = try makeDescription(atoms: ["sv3d": Data(box("proj", payload: equi))], width: 3840, height: 1920)
        let format = EmbeddedVRVideoFormat(descriptions: [description])
            .refining(VRVideoFormat(settings: VRSettings()), nameIndicatesUnsupportedProjection: false)
        XCTAssertEqual(format.projection, .vr180)
        XCTAssertEqual(format.stereo, .sideBySide)
        XCTAssertEqual(format.packing, .full)
    }

    private func box(_ type: String, payload: [UInt8]) -> [UInt8] {
        [0, 0, 0, UInt8(payload.count + 8)] + Array(type.utf8) + payload
    }

    private func makeDescription(projection: CFString? = nil, packing: CFString? = nil, atoms: [String: Data] = [:],
                                 width: Int32 = 1920, height: Int32 = 1080) throws -> CMFormatDescription {
        var extensions: [String: Any] = [:]
        if let projection { extensions[kCMFormatDescriptionExtension_ProjectionKind as String] = projection }
        if let packing { extensions[kCMFormatDescriptionExtension_ViewPackingKind as String] = packing }
        if !atoms.isEmpty { extensions[kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms as String] = atoms }
        var description: CMFormatDescription?
        let status = CMVideoFormatDescriptionCreate(allocator: kCFAllocatorDefault, codecType: kCMVideoCodecType_H264,
            width: width, height: height, extensions: extensions as CFDictionary, formatDescriptionOut: &description)
        XCTAssertEqual(status, 0)
        return try XCTUnwrap(description)
    }
}
