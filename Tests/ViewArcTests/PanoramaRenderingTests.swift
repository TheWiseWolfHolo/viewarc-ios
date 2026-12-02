import CoreVideo
import MetalKit
import XCTest
import simd
@testable import ViewArc

final class PanoramaRenderingTests: XCTestCase {
    func testVideoRangeLevelsForNV12AndP010() {
        let nv12 = PanoramaYCbCrConversion(isTenBit: false, videoRange: true, matrix: .bt709)
        XCTAssertEqual((16.0 / 255 - nv12.levels.x) * nv12.levels.y, 0, accuracy: 0.00001)
        XCTAssertEqual((235.0 / 255 - nv12.levels.x) * nv12.levels.y, 1, accuracy: 0.00001)
        XCTAssertEqual((128.0 / 255 - nv12.levels.z) * nv12.levels.w, 0, accuracy: 0.00001)
        XCTAssertEqual(nv12.weights.x, 1.5748, accuracy: 0.0001)
        let p010 = PanoramaYCbCrConversion(isTenBit: true, videoRange: true, matrix: .bt2020)
        let topAlignedStep: Float = 64.0 / 65_535
        XCTAssertEqual((64 * topAlignedStep - p010.levels.x) * p010.levels.y, 0, accuracy: 0.00001)
        XCTAssertEqual((940 * topAlignedStep - p010.levels.x) * p010.levels.y, 1, accuracy: 0.00001)
        XCTAssertEqual((512 * topAlignedStep - p010.levels.z) * p010.levels.w, 0, accuracy: 0.00001)
    }

    func testFullRangeUsesItsActualLevelsAndMatrix() {
        let full = PanoramaYCbCrConversion(isTenBit: false, videoRange: false, matrix: .bt601)
        XCTAssertEqual(full.levels.x, 0)
        XCTAssertEqual(full.levels.y, 1, accuracy: 0.00001)
        XCTAssertEqual(full.weights.x, 1.402, accuracy: 0.0001)
        XCTAssertEqual(full.weights.w, 1.772, accuracy: 0.0001)
    }

    func testVR180BackwardPoseKeepsItsCenterInsideThePicture() {
        let backward = simd_quatf(angle: .pi, axis: SIMD3<Float>(0, 1, 0))
        let direction = PanoramaHemisphere.inFront(backward).act(SIMD3<Float>(0, 0, 1))
        XCTAssertGreaterThan(direction.z, 0)
        XCTAssertEqual(simd_length(direction), 1, accuracy: 0.00001)
    }

    @MainActor
    func testGPUInitializesBothPanoramaPipelinesAndImportsNativePlanes() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal unavailable on this simulator") }
        XCTAssertNotNil(PanoramaRenderer(device: device) { _, _ in })

        let attributes: [String: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: String](),
            kCVPixelBufferMetalCompatibilityKey as String: true,
        ]
        var buffer: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(nil, 4, 4, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                                           attributes as CFDictionary, &buffer), kCVReturnSuccess)
        let pixelBuffer = try XCTUnwrap(buffer)
        var cache: CVMetalTextureCache?
        XCTAssertEqual(CVMetalTextureCacheCreate(nil, nil, device, nil, &cache), kCVReturnSuccess)
        let textureCache = try XCTUnwrap(cache)
        let formats: [MTLPixelFormat] = [.r8Unorm, .rg8Unorm]
        for (plane, format) in formats.enumerated() {
            let width = CVPixelBufferGetWidthOfPlane(pixelBuffer, plane)
            let height = CVPixelBufferGetHeightOfPlane(pixelBuffer, plane)
            var reference: CVMetalTexture?
            XCTAssertEqual(CVMetalTextureCacheCreateTextureFromImage(nil, textureCache, pixelBuffer, nil,
                                                                    format, width, height, plane, &reference), kCVReturnSuccess)
            let texture = try XCTUnwrap(CVMetalTextureGetTexture(try XCTUnwrap(reference)))
            XCTAssertEqual(texture.pixelFormat, format)
            XCTAssertEqual(texture.width, plane == 0 ? 4 : 2)
            XCTAssertEqual(texture.height, plane == 0 ? 4 : 2)
        }
    }
}
