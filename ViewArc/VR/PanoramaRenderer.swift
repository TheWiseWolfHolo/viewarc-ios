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
    private let hdrPipeline: MTLRenderPipelineState?
    private let textureCache: CVMetalTextureCache
    private let onEvent: @MainActor (PanoramaSurfaceEvent, Int) -> Void
    private let inFlight = DispatchSemaphore(value: 2)
    private let motion = MotionOrientation()
    private var frame: Frame?
    private var output: AVPlayerItemVideoOutput?
    private var settings = VRSettings()
    private var resetGeneration = 0
    private var outputGeneration = 0
    private var extendedRange = false
    private var hasConfiguredColor = false
    private var lastDisplaySupportsEDR: Bool?
    private var hasDisplayedFrame = false
    private var reportedIssue: PanoramaRenderIssue?
    private var consecutiveFrameFailures = 0
    private var motionEnabled = false
    private var lastUniforms: Uniforms?
    private var lastSize = CGSize.zero

    init?(device: MTLDevice, onEvent: @escaping @MainActor (PanoramaSurfaceEvent, Int) -> Void) {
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
        let hdrPipeline = try? device.makeRenderPipelineState(descriptor: description)
        var cache: CVMetalTextureCache?
        guard CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, device, nil, &cache) == kCVReturnSuccess,
              let cache else { return nil }
        self.commandQueue = commandQueue
        self.sdrPipeline = sdrPipeline
        self.hdrPipeline = hdrPipeline
        self.textureCache = cache
        self.onEvent = onEvent
        super.init()
    }

    func configure(_ view: MTKView, output: AVPlayerItemVideoOutput?, settings: VRSettings,
                   extendedRange: Bool, active: Bool, resetGeneration: Int, outputGeneration: Int) {
        if self.output !== output || self.outputGeneration != outputGeneration {
            self.output = output
            self.outputGeneration = outputGeneration
            frame = nil
            lastDisplaySupportsEDR = nil
            hasDisplayedFrame = false
            reportedIssue = nil
            consecutiveFrameFailures = 0
            lastUniforms = nil
            lastSize = .zero
            CVMetalTextureCacheFlush(textureCache, 0)
        }
        if self.resetGeneration != resetGeneration {
            self.resetGeneration = resetGeneration
            motion.reset()
        }
        self.settings = settings
        let useEDR = extendedRange && hdrPipeline != nil
        if self.extendedRange != useEDR || !hasConfiguredColor {
            self.extendedRange = useEDR
            hasConfiguredColor = true
            view.colorPixelFormat = useEDR ? .rgba16Float : .bgra8Unorm
            if let layer = view.layer as? CAMetalLayer {
                layer.wantsExtendedDynamicRangeContent = useEDR
                let space = useEDR ? CGColorSpace.extendedLinearDisplayP3 : CGColorSpace.sRGB
                layer.colorspace = CGColorSpace(name: space)
            }
            lastUniforms = nil
        }
        let userWantsMotion = settings.motionEnabled && settings.projection != .flat
        if self.motionEnabled != userWantsMotion {
            self.motionEnabled = userWantsMotion
            if !userWantsMotion {
                motion.setActive(false)
                motion.reset()
            }
        }
        motion.setActive(active && output != nil && userWantsMotion)
        reportDisplayIfChanged(for: view)
        view.isPaused = !active
    }

    func stop() {
        motion.setActive(false)
        outputGeneration += 1
        output = nil
        frame = nil
        CVMetalTextureCacheFlush(textureCache, 0)
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) { lastUniforms = nil }

    func draw(in view: MTKView) {
        reportDisplayIfChanged(for: view)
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
            encoder.setRenderPipelineState(extendedRange ? hdrPipeline ?? sdrPipeline : sdrPipeline)
            encoder.setFragmentBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 0)
            encoder.setFragmentTexture(frame.texture, index: 0)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        }
        encoder.endEncoding()
        command.present(drawable)
        let generation = outputGeneration
        let shouldReportSuccess = consecutiveFrameFailures == 0 && (!hasDisplayedFrame || reportedIssue != nil)
        command.addCompletedHandler { [weak self, frame, inFlight] command in
            withExtendedLifetime(frame) { inFlight.signal() }
            guard frame != nil else { return }
            let succeeded = command.status == .completed
            guard !succeeded || shouldReportSuccess else { return }
            Task { @MainActor in
                self?.handleCommandCompletion(succeeded: succeeded, generation: generation)
            }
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
        case kCVPixelFormatType_32BGRA where !extendedRange: pixelFormat = .bgra8Unorm
        case kCVPixelFormatType_64RGBAHalf where extendedRange: pixelFormat = .rgba16Float
        default:
            reportFrameFailure(.unsupportedFrame)
            return false
        }
        var reference: CVMetalTexture?
        let result = CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, textureCache, pixelBuffer, nil,
                                                              pixelFormat, CVPixelBufferGetWidth(pixelBuffer),
                                                              CVPixelBufferGetHeight(pixelBuffer), 0, &reference)
        guard result == kCVReturnSuccess, let reference, let texture = CVMetalTextureGetTexture(reference) else {
            reportFrameFailure(.texture)
            return false
        }
        consecutiveFrameFailures = 0
        frame = Frame(pixelBuffer: pixelBuffer, metalReference: reference, texture: texture)
        return true
    }

    private func handleCommandCompletion(succeeded: Bool, generation: Int) {
        guard generation == outputGeneration else { return }
        if succeeded {
            if consecutiveFrameFailures == 0 && (!hasDisplayedFrame || reportedIssue != nil) {
                hasDisplayedFrame = true
                reportedIssue = nil
                onEvent(.frameDisplayed, generation)
            }
        } else if reportedIssue != .command {
            lastUniforms = nil
            reportedIssue = .command
            onEvent(.issue(.command), generation)
        }
    }

    private func reportFrameFailure(_ issue: PanoramaRenderIssue) {
        consecutiveFrameFailures += 1
        guard consecutiveFrameFailures >= 3, reportedIssue != issue else { return }
        reportedIssue = issue
        onEvent(.issue(issue), outputGeneration)
    }

    private func reportDisplayIfChanged(for view: MTKView) {
        guard let screen = view.window?.windowScene?.screen else { return }
        let supportsEDR = hdrPipeline != nil && screen.potentialEDRHeadroom > 1
        guard supportsEDR != lastDisplaySupportsEDR else { return }
        lastDisplaySupportsEDR = supportsEDR
        let generation = outputGeneration
        Task { @MainActor [onEvent] in onEvent(.displaySupportsEDR(supportsEDR), generation) }
    }

    private func uniforms(for texture: MTLTexture, view: MTKView) -> Uniforms {
        let manual = ProjectionMath.orientation(yaw: settings.constrainedYaw, pitch: settings.constrainedPitch)
        let interface: UIInterfaceOrientation
        if #available(iOS 26, *), let scene = view.window?.windowScene {
            interface = scene.effectiveGeometry.interfaceOrientation
        } else {
            interface = view.window?.windowScene?.interfaceOrientation ?? .unknown
        }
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
