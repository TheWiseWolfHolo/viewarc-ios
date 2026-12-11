import CoreVideo
import Foundation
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

    func testBothGLSLEACPassesPadRowEndsAndKeepTheYouTubeFaceOrder() throws {
        let url = try XCTUnwrap(Bundle.main.url(forResource: "PanoramaGPU", withExtension: "glsl"))
        let shader = try String(contentsOf: url, encoding: .utf8)
        let tile = "tile.x = (1.0 - 2.0 * padding.x) / 3.0;"
        let lower = "lower.x = padding.x + grid.x * tile.x;"
        XCTAssertEqual(shader.components(separatedBy: tile).count - 1, 2)
        XCTAssertEqual(shader.components(separatedBy: lower).count - 1, 2)
        XCTAssertEqual(shader.components(separatedBy: "int[6](2, 0, 5, 3, 1, 4)").count - 1, 2)
        XCTAssertEqual(shader.components(separatedBy: "if (face == 4) withinFace = vec2(-withinFace.y, withinFace.x);").count - 1, 2)
        XCTAssertEqual(shader.components(separatedBy: "else if (face >= 3) withinFace = vec2(withinFace.y, -withinFace.x);").count - 1, 2)
    }

    func testMetalEACFrontFaceSamplesInsideEachEyesPaddedTileAtBothEdges() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal unavailable on this simulator") }
        let library = try XCTUnwrap(device.makeDefaultLibrary())
        let pipelineDescription = MTLRenderPipelineDescriptor()
        pipelineDescription.vertexFunction = try XCTUnwrap(library.makeFunction(name: "panoramaVertex"))
        pipelineDescription.fragmentFunction = try XCTUnwrap(library.makeFunction(name: "panoramaFragment"))
        pipelineDescription.colorAttachments[0].pixelFormat = .rgba8Unorm
        let pipeline = try device.makeRenderPipelineState(descriptor: pipelineDescription)
        let commands = try XCTUnwrap(device.makeCommandQueue())

        let outputDescription = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: 1, height: 1, mipmapped: false)
        outputDescription.storageMode = .shared
        outputDescription.usage = .renderTarget
        let output = try XCTUnwrap(device.makeTexture(descriptor: outputDescription))
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = output
        pass.colorAttachments[0].loadAction = .dontCare
        pass.colorAttachments[0].storeAction = .store
        let eyeWidth = 30
        let eyeHeight = 20
        let left: [UInt8] = [0, 255, 0, 255]
        let right: [UInt8] = [0, 0, 255, 255]
        for layout in VRStereoLayout.allCases {
            let width = layout == .sideBySide ? eyeWidth * 2 : eyeWidth
            let height = layout == .topBottom ? eyeHeight * 2 : eyeHeight
            let description = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: width,
                                                                        height: height, mipmapped: false)
            description.storageMode = .shared
            description.usage = .shaderRead
            let atlas = try XCTUnwrap(device.makeTexture(descriptor: description))
            let pixels: [UInt8] = (0..<(width * height)).flatMap { position -> [UInt8] in
                let x = position % width
                let y = position / width
                let isFront = (11..<19).contains(x % eyeWidth) && (2..<8).contains(y % eyeHeight)
                if !isFront { return [255, 0, 0, 255] }
                return x >= eyeWidth || y >= eyeHeight ? right : left
            }
            pixels.withUnsafeBytes { bytes in
                atlas.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0,
                              withBytes: bytes.baseAddress!, bytesPerRow: width * 4)
            }
            for eye in VREye.allCases {
                let eyeRect = ProjectionMath.eyeTransform(layout: layout, eye: eye)
                let dimensions = SIMD2(Float(width), Float(height))
                var uniforms = PanoramaUniforms(rotation: SIMD4(0, 0, 0, 1), toneCurve: .zero,
                    eyeSize: dimensions * eyeRect.scale, eyeOrigin: dimensions * eyeRect.offset, projection: 9,
                    colorFlags: 0, ycbcrLevels: .zero, ycbcrWeights: .zero, geometry: SIMD4(1, 1, dimensions.x, dimensions.y),
                    optics: .zero, layout: SIMD4(layout.shaderValue, 0, eye.shaderValue, 0), appearance: .zero,
                    fisheyeParams: .zero, fisheyeOffsets: .zero, fisheyePoly: .zero)
                for yaw in [-0.78, 0.78] {
                    uniforms.rotation = ProjectionMath.orientation(yaw: yaw, pitch: 0).vector
                    let command = try XCTUnwrap(commands.makeCommandBuffer())
                    let encoder = try XCTUnwrap(command.makeRenderCommandEncoder(descriptor: pass))
                    encoder.setRenderPipelineState(pipeline)
                    encoder.setFragmentTexture(atlas, index: 0)
                    encoder.setFragmentBytes(&uniforms, length: MemoryLayout<PanoramaUniforms>.stride, index: 0)
                    encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
                    encoder.endEncoding()
                    command.commit()
                    command.waitUntilCompleted()
                    XCTAssertEqual(command.status, .completed)
                    var pixel = [UInt8](repeating: 0, count: 4)
                    pixel.withUnsafeMutableBytes { bytes in
                        output.getBytes(bytes.baseAddress!, bytesPerRow: 4, from: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0)
                    }
                    XCTAssertEqual(pixel, eye == .right && layout != .mono ? right : left, "\(layout) \(eye) at yaw \(yaw)")
                }
            }
        }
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
