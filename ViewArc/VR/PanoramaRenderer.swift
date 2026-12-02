import AVFoundation
import CoreGraphics
import CoreVideo
import MetalKit
import QuartzCore
import simd

@MainActor
final class PanoramaRenderer: NSObject, @preconcurrency MTKViewDelegate {
    private struct Uniforms: Equatable {
        var rotation: SIMD4<Float>
        var viewportScale: SIMD2<Float>
        var eyeSize: SIMD2<Float>
        var eyeOrigin: SIMD2<Float>
        var projection: UInt32
    }

    private struct Frame: @unchecked Sendable {
        let pixelBuffer: CVPixelBuffer
        let metalReference: CVMetalTexture
        let texture: MTLTexture
    }

    private let commandQueue: MTLCommandQueue
    private let sdrPipeline: MTLRenderPipelineState
    private let hdrPipeline: MTLRenderPipelineState
    private let textureCache: CVMetalTextureCache
    private let inFlight = DispatchSemaphore(value: 2)
    private let motion = MotionOrientation()
    private var frame: Frame?
    private var output: AVPlayerItemVideoOutput?
    private var settings = VRSettings()
    private var resetGeneration = 0
    private var extendedRange = false
    private var lastUniforms: Uniforms?
    private var lastSize = CGSize.zero

    init?(device: MTLDevice) {
        guard let commandQueue = device.makeCommandQueue(),
              let library = device.makeDefaultLibrary(),
              let vertex = library.makeFunction(name: "panoramaVertex"),
              let fragment = library.makeFunction(name: "panoramaFragment") else { return nil }
        let description = MTLRenderPipelineDescriptor()
        description.vertexFunction = vertex
        description.fragmentFunction = fragment
        description.colorAttachments[0].pixelFormat = .bgra8Unorm
        guard let sdrPipeline = try? device.makeRenderPipelineState(descriptor: description) else { return nil }
        description.colorAttachments[0].pixelFormat = .rgba16Float
        guard let hdrPipeline = try? device.makeRenderPipelineState(descriptor: description) else { return nil }
        var cache: CVMetalTextureCache?
        guard CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, device, nil, &cache) == kCVReturnSuccess,
              let cache else { return nil }
        self.commandQueue = commandQueue
        self.sdrPipeline = sdrPipeline
        self.hdrPipeline = hdrPipeline
        self.textureCache = cache
        super.init()
    }

    func configure(_ view: MTKView, output: AVPlayerItemVideoOutput?, settings: VRSettings,
                   extendedRange: Bool, active: Bool, resetGeneration: Int) {
        if self.output !== output {
            self.output = output
            frame = nil
            lastUniforms = nil
            lastSize = .zero
            CVMetalTextureCacheFlush(textureCache, 0)
        }
        if self.resetGeneration != resetGeneration {
            self.resetGeneration = resetGeneration
            motion.reset()
        }
        self.settings = settings
        if self.extendedRange != extendedRange || (view.layer as? CAMetalLayer)?.colorspace == nil {
            self.extendedRange = extendedRange
            view.colorPixelFormat = extendedRange ? .rgba16Float : .bgra8Unorm
            if let layer = view.layer as? CAMetalLayer {
                layer.wantsExtendedDynamicRangeContent = extendedRange
                let space = extendedRange ? CGColorSpace.extendedLinearDisplayP3 : CGColorSpace.sRGB
                layer.colorspace = CGColorSpace(name: space)
            }
            lastUniforms = nil
        }
        motion.setActive(active && output != nil && settings.motionEnabled && settings.projection != .flat)
        view.isPaused = !active
    }

    func stop() {
        motion.setActive(false)
        output = nil
        frame = nil
        CVMetalTextureCacheFlush(textureCache, 0)
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) { lastUniforms = nil }

    func draw(in view: MTKView) {
        let size = view.drawableSize
        guard size.width > 0, size.height > 0 else { return }
        let freshFrame = updateFrame()
        guard inFlight.wait(timeout: .now()) == .success else {
            if freshFrame { lastUniforms = nil }
            return
        }
        var submitted = false
        defer { if !submitted { inFlight.signal() } }
        let uniforms = frame.map { self.uniforms(for: $0.texture, view: view) }
        guard freshFrame || uniforms != lastUniforms || size != lastSize else { return }
        guard let descriptor = view.currentRenderPassDescriptor,
              let drawable = view.currentDrawable,
              let command = commandQueue.makeCommandBuffer(),
              let encoder = command.makeRenderCommandEncoder(descriptor: descriptor) else {
            if freshFrame { lastUniforms = nil }
            return
        }
        if let frame, var uniforms {
            encoder.setRenderPipelineState(extendedRange ? hdrPipeline : sdrPipeline)
            encoder.setFragmentBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 0)
            encoder.setFragmentTexture(frame.texture, index: 0)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        }
        encoder.endEncoding()
        command.present(drawable)
        command.addCompletedHandler { [frame, inFlight] _ in
            withExtendedLifetime(frame) { inFlight.signal() }
        }
        submitted = true
        command.commit()
        lastUniforms = uniforms
        lastSize = size
    }

    private func updateFrame() -> Bool {
        guard let output else { return false }
        let time = output.itemTime(forHostTime: CACurrentMediaTime())
        guard output.hasNewPixelBuffer(forItemTime: time),
              let pixelBuffer = output.copyPixelBuffer(forItemTime: time, itemTimeForDisplay: nil) else { return false }
        let format = CVPixelBufferGetPixelFormatType(pixelBuffer)
        let pixelFormat: MTLPixelFormat
        switch format {
        case kCVPixelFormatType_32BGRA: pixelFormat = .bgra8Unorm
        case kCVPixelFormatType_64RGBAHalf: pixelFormat = .rgba16Float
        default: return false
        }
        var reference: CVMetalTexture?
        let result = CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, textureCache, pixelBuffer, nil,
                                                              pixelFormat, CVPixelBufferGetWidth(pixelBuffer),
                                                              CVPixelBufferGetHeight(pixelBuffer), 0, &reference)
        guard result == kCVReturnSuccess, let reference, let texture = CVMetalTextureGetTexture(reference) else { return false }
        frame = Frame(pixelBuffer: pixelBuffer, metalReference: reference, texture: texture)
        return true
    }

    private func uniforms(for texture: MTLTexture, view: MTKView) -> Uniforms {
        let manual = ProjectionMath.orientation(yaw: settings.constrainedYaw, pitch: settings.constrainedPitch)
        let interface = view.window?.windowScene?.interfaceOrientation ?? .portrait
        let rotation = manual * motion.orientation(for: interface)
        let dimensions = SIMD2(Float(texture.width), Float(texture.height))
        let eye = ProjectionMath.eyeTransform(layout: settings.stereo, eye: settings.eye)
        let eyeSize = (dimensions * eye.scale).rounded(.down)
        let eyeOrigin = (dimensions * eye.offset).rounded(.up)
        let aspect = Float(view.drawableSize.width / view.drawableSize.height)
        let scale: SIMD2<Float>
        let projection: UInt32
        if settings.projection == .flat {
            let videoAspect = settings.flatAspect(for: dimensions.x / dimensions.y)
            scale = SIMD2(max(1, aspect / videoAspect), max(1, videoAspect / aspect))
            projection = 0
        } else {
            let tangent = tan(Float(settings.constrainedFieldOfView * .pi / 360))
            scale = SIMD2(tangent * aspect, tangent)
            projection = settings.projection == .vr180 ? 1 : 2
        }
        return Uniforms(rotation: rotation.vector, viewportScale: scale, eyeSize: simd_max(eyeSize, SIMD2(repeating: 1)),
                        eyeOrigin: eyeOrigin, projection: projection)
    }
}
