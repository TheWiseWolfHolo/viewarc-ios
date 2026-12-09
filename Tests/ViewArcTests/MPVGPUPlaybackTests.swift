import Foundation
import simd
import XCTest
@testable import ViewArc

final class MPVGPUPlaybackTests: XCTestCase {
    func testProjectionPassesAllDynamicShaderParameters() throws {
        var settings = VRSettings()
        settings.projection = .vr180
        settings.stereo = .sideBySide
        settings.packing = .full
        settings.eye = .right
        settings.fieldOfView = 90
        let projection = MPVProjection(settings: settings, rotation: simd_quatf(angle: 0, axis: SIMD3(0, 1, 0)),
                                       aspect: 2, fieldOfView: settings.fieldOfView)
        let payload = projection.settingsValues + projection.viewportValues + ["1"]
        let values = try Dictionary(uniqueKeysWithValues: zip(MPVProjection.keys, payload).map { key, value in
            (key, try XCTUnwrap(Float(value)))
        })
        XCTAssertEqual(payload.count, MPVProjection.keys.count)
        XCTAssertEqual(values["viewarc_projection"], 1)
        XCTAssertEqual(values["viewarc_stereo"], 1)
        XCTAssertEqual(values["viewarc_packing"], 1)
        XCTAssertEqual(values["viewarc_eye"], 1)
        XCTAssertEqual(values["viewarc_viewport_aspect"], 2)
        XCTAssertEqual(try XCTUnwrap(values["viewarc_fov"]), .pi / 2, accuracy: 0.0001)
        XCTAssertEqual(values["viewarc_qw"], 1)
        XCTAssertEqual(values["viewarc_plane_mode"], 1)

        let url = try XCTUnwrap(Bundle.main.url(forResource: "PanoramaGPU", withExtension: "glsl"))
        let shader = try String(contentsOf: url, encoding: .utf8)
        let parameterPrefix = "//!PARAM "
        let shaderKeys = shader.split(whereSeparator: \.isNewline).compactMap { line in
            line.hasPrefix(parameterPrefix) ? String(line.dropFirst(parameterPrefix.count)) : nil
        }
        XCTAssertEqual(Set(values.keys), Set(shaderKeys))
        XCTAssertEqual(MPVProjection.keys.count, shaderKeys.count)
        XCTAssertTrue(shader.contains("//!HOOK MAIN"))
        XCTAssertTrue(shader.contains("//!HOOK LUMA"))
        XCTAssertTrue(shader.contains("//!HOOK CHROMA"))
        XCTAssertTrue(shader.contains("//!DESC ViewArc mask after planar projection"))
        XCTAssertTrue(shader.contains("//!WIDTH OUTPUT.w"))
        XCTAssertTrue(shader.contains("//!HEIGHT OUTPUT.h"))
    }
}
