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
        var colorFlags: UInt32
        var ycbcrLevels: SIMD4<Float>
        var ycbcrWeights: SIMD4<Float>
    }

    private struct Plane {
        let metalReference: CVMetalTexture
        let texture: MTLTexture
    }

    private struct Frame: @unchecked Sendable {
        let pixelBuffer: CVPixelBuffer
        let color: Plane
        let chroma: Plane?
        let conversion: PanoramaYCbCrConversion?
        let linearP3: Bool
        let generation: Int
    }

    private let commandQueue: MTLCommandQueue
    private let sdrPipeline: MTLRenderPipelineState
    private let hdrPipeline: MTLRenderPipelineState?
    private let sdrPlanarPipeline: MTLRenderPipelineState
    private let hdrPlanarPipeline: MTLRenderPipelineState?
    private let textureCache: CVMetalTextureCache
    private let onEvent: @MainActor (PanoramaSurfaceEvent, Int) -> Void
    private let inFlight = DispatchSemaphore(value: 2)
    private let motion = MotionOrientation()
    private var frame: Frame?
    private var output: AVPlayerItemVideoOutput?
    private var externalFrameProvider: (@MainActor () -> CVPixelBuffer?)?
    private var settings = VRSettings()
    private var resetGeneration = 0
    private var outputGeneration = 0
    private var mediaGeneration: Int?
    private var extendedRange = false
    private var hasConfiguredColor = false
    private var lastDisplaySupportsEDR: Bool?
    private var hasDisplayedFrame = false
    private var reportedIssue: PanoramaRenderIssue?
    private var consecutiveFrameFailures = 0
    private var consecutiveDrawableFailures = 0
    private var diagnostics = PanoramaSurfaceDiagnostics()
    private var reportedDiagnostics: PanoramaSurfaceDiagnostics?
    private var hostTime: CFTimeInterval = 0
    private var playerTime = CMTime.invalid
    private var lastSampledTime = CMTime.invalid
    private var playerAdvances = false
    private var motionEnabled = false
    private var lastUniforms: Uniforms?
    private var lastSize = CGSize.zero

    init?(device: MTLDevice, onEvent: @escaping @MainActor (PanoramaSurfaceEvent, Int) -> Void) {
        guard let commandQueue = device.makeCommandQueue(),
              let library = device.makeDefaultLibrary(),
              let vertex = library.makeFunction(name: "panoramaVertex"),
              let fragment = library.makeFunction(name: "panoramaFragment"),
              let planar = library.makeFunction(name: "panoramaYCbCrFragment") else { return nil }
        func makePipeline(_ fragment: MTLFunction, _ format: MTLPixelFormat) -> MTLRenderPipelineState? {
            let description = MTLRenderPipelineDescriptor()
            description.vertexFunction = vertex
            description.fragmentFunction = fragment
            description.colorAttachments[0].pixelFormat = format
            return try? device.makeRenderPipelineState(descriptor: description)
        }
        guard let sdrPipeline = makePipeline(fragment, .bgra8Unorm),
              let sdrPlanarPipeline = makePipeline(planar, .bgra8Unorm) else { return nil }
        var cache: CVMetalTextureCache?
        guard CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, device, nil, &cache) == kCVReturnSuccess,
              let cache else { return nil }
        self.commandQueue = commandQueue
        self.sdrPipeline = sdrPipeline
        self.hdrPipeline = makePipeline(fragment, .rgba16Float)
        self.sdrPlanarPipeline = sdrPlanarPipeline
        self.hdrPlanarPipeline = makePipeline(planar, .rgba16Float)
        self.textureCache = cache
        self.onEvent = onEvent
        super.init()
    }

    func configure(_ view: MTKView, output: AVPlayerItemVideoOutput?, settings: VRSettings,
                   extendedRange: Bool, active: Bool, resetGeneration: Int, outputGeneration: Int,
                   mediaGeneration: Int, externalFrameProvider: (@MainActor () -> CVPixelBuffer?)? = nil) {
        let changedMedia = self.mediaGeneration != mediaGeneration
        let usesExternalFrames = externalFrameProvider != nil
        let changedSource = usesExternalFrames != (self.externalFrameProvider != nil)
        let nativeOutput = usesExternalFrames ? nil : output
        self.externalFrameProvider = externalFrameProvider
        if self.output !== nativeOutput || self.outputGeneration != outputGeneration || changedMedia || changedSource {
            self.output = nativeOutput
            self.outputGeneration = outputGeneration
            self.mediaGeneration = mediaGeneration
            if changedMedia || changedSource || (nativeOutput == nil && !usesExternalFrames) {
                frame = nil
                CVMetalTextureCacheFlush(textureCache, 0)
            }
            lastDisplaySupportsEDR = nil
            hasDisplayedFrame = false
            reportedIssue = nil
            consecutiveFrameFailures = 0
            consecutiveDrawableFailures = 0
            diagnostics = PanoramaSurfaceDiagnostics()
            reportedDiagnostics = nil
            lastSampledTime = .invalid
            lastUniforms = nil
            lastSize = .zero
            reportDiagnosticsIfChanged()
        }
        if self.resetGeneration != resetGeneration {
            self.resetGeneration = resetGeneration
            motion.reset()
        }
        self.settings = settings
        let useEDR = extendedRange && hdrPipeline != nil && hdrPlanarPipeline != nil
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
        motion.setActive(active && (nativeOutput != nil || usesExternalFrames) && userWantsMotion)
        reportDisplayIfChanged(for: view)
    }

    func displayTick(in view: MTKView, hostTime: CFTimeInterval, playerTime: CMTime, playerAdvances: Bool) {
        guard view.window != nil, view.bounds.width > 0, view.bounds.height > 0 else { return }
        self.hostTime = hostTime
        self.playerTime = playerTime
        self.playerAdvances = playerAdvances
        view.draw()
    }

    func stop() {
        motion.setActive(false)
        outputGeneration += 1
        output = nil
        externalFrameProvider = nil
        frame = nil
        CVMetalTextureCacheFlush(textureCache, 0)
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) { lastUniforms = nil }

    func draw(in view: MTKView) {
        reportDisplayIfChanged(for: view)
        let size = view.drawableSize
        guard size.width > 0, size.height > 0 else { return }
        if !diagnostics.displayTick {
            diagnostics.displayTick = true
            reportDiagnosticsIfChanged()
        }
        guard inFlight.wait(timeout: .now()) == .success else {
            return
        }
        var submitted = false
        defer { if !submitted { inFlight.signal() } }
        let freshFrame = updateFrame()
        let uniforms = frame.map { self.uniforms(for: $0, view: view) }
        guard freshFrame || uniforms != lastUniforms || size != lastSize else { return }
        guard let descriptor = view.currentRenderPassDescriptor,
              let drawable = view.currentDrawable else {
            lastUniforms = nil
            consecutiveDrawableFailures += 1
            if frame != nil, consecutiveDrawableFailures >= 20 { report(.drawable) }
            return
        }
        guard let command = commandQueue.makeCommandBuffer(),
              let encoder = command.makeRenderCommandEncoder(descriptor: descriptor) else {
            lastUniforms = nil
            report(.command)
            return
        }
        consecutiveDrawableFailures = 0
        if let frame, var uniforms {
            if let chroma = frame.chroma {
                encoder.setRenderPipelineState(extendedRange ? hdrPlanarPipeline ?? sdrPlanarPipeline : sdrPlanarPipeline)
                encoder.setFragmentTexture(chroma.texture, index: 1)
            } else {
                encoder.setRenderPipelineState(extendedRange ? hdrPipeline ?? sdrPipeline : sdrPipeline)
            }
            encoder.setFragmentBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 0)
            encoder.setFragmentTexture(frame.color.texture, index: 0)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        }
        encoder.endEncoding()
        let generation = outputGeneration
        if frame?.generation == generation, consecutiveFrameFailures == 0, !hasDisplayedFrame || reportedIssue != nil {
#if targetEnvironment(simulator)
            // Simulator SDK lacks CAMetalDrawable.addPresentedHandler; assume the present lands.
            handlePresentation(displayed: true, generation: generation)
#else
            drawable.addPresentedHandler { [weak self] drawable in
                let displayed = drawable.presentedTime > 0
                Task { @MainActor in self?.handlePresentation(displayed: displayed, generation: generation) }
            }
#endif
        }
        command.present(drawable)
        command.addCompletedHandler { [weak self, frame, inFlight] command in
            withExtendedLifetime(frame) { inFlight.signal() }
            guard command.status == .error else { return }
            Task { @MainActor in self?.handleCommandFailure(generation: generation) }
        }
        submitted = true
        command.commit()
        lastUniforms = uniforms
        lastSize = size
    }

    private func nativePixelBuffer() -> CVPixelBuffer? {
        guard let output else { return nil }
        let time = output.itemTime(forHostTime: hostTime)
        let acquiringFirst = frame?.generation != outputGeneration
        let refreshPaused = !playerAdvances && playerTime.isNumeric && CMTimeCompare(playerTime, lastSampledTime) != 0
        var sampledTime = CMTime.invalid
        var buffer: CVPixelBuffer?
        if time.isNumeric, output.hasNewPixelBuffer(forItemTime: time) {
            buffer = output.copyPixelBuffer(forItemTime: time, itemTimeForDisplay: &sampledTime)
        }
        if buffer == nil, playerTime.isNumeric, acquiringFirst || refreshPaused {
            buffer = output.copyPixelBuffer(forItemTime: playerTime, itemTimeForDisplay: &sampledTime)
        }
        if buffer != nil { lastSampledTime = playerTime.isNumeric ? playerTime : sampledTime }
        return buffer
    }

    private func updateFrame() -> Bool {
        let buffer: CVPixelBuffer?
        if let externalFrameProvider {
            buffer = externalFrameProvider()
        } else {
            buffer = nativePixelBuffer()
        }
        guard let pixelBuffer = buffer else { return false }
        let format = CVPixelBufferGetPixelFormatType(pixelBuffer)
        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        if diagnostics.pixelFormat != format || diagnostics.width != width || diagnostics.height != height {
            diagnostics.pixelFormat = format
            diagnostics.width = width
            diagnostics.height = height
            reportDiagnosticsIfChanged()
        }
        let generation = outputGeneration
        switch format {
        case kCVPixelFormatType_32BGRA, kCVPixelFormatType_64RGBAHalf:
            let linear = format == kCVPixelFormatType_64RGBAHalf
            guard let color = makeTexture(from: pixelBuffer, format: linear ? .rgba16Float : .bgra8Unorm,
                                          width: width, height: height, plane: 0) else { return false }
            frame = Frame(pixelBuffer: pixelBuffer, color: color, chroma: nil, conversion: nil, linearP3: linear, generation: generation)
        case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
             kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, kCVPixelFormatType_420YpCbCr10BiPlanarFullRange:
            let tenBit = format == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange || format == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
            let fullRange = format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange || format == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
            guard CVPixelBufferGetPlaneCount(pixelBuffer) == 2 else { reportFrameFailure(.unsupportedFrame); return false }
            guard let luma = makeTexture(from: pixelBuffer, format: tenBit ? .r16Unorm : .r8Unorm,
                                         width: CVPixelBufferGetWidthOfPlane(pixelBuffer, 0), height: CVPixelBufferGetHeightOfPlane(pixelBuffer, 0), plane: 0),
                  let chroma = makeTexture(from: pixelBuffer, format: tenBit ? .rg16Unorm : .rg8Unorm,
                                           width: CVPixelBufferGetWidthOfPlane(pixelBuffer, 1), height: CVPixelBufferGetHeightOfPlane(pixelBuffer, 1), plane: 1) else { return false }
            let conversion = PanoramaYCbCrConversion(isTenBit: tenBit, videoRange: !fullRange, matrix: ycbcrMatrix(of: pixelBuffer, height: height))
            frame = Frame(pixelBuffer: pixelBuffer, color: luma, chroma: chroma, conversion: conversion, linearP3: false, generation: generation)
        default:
            reportFrameFailure(.unsupportedFrame)
            return false
        }
        consecutiveFrameFailures = 0
        if diagnostics.textureError != nil {
            diagnostics.textureError = nil
            reportDiagnosticsIfChanged()
        }
        return true
    }

    private func makeTexture(from pixelBuffer: CVPixelBuffer, format: MTLPixelFormat, width: Int, height: Int, plane: Int) -> Plane? {
        var reference: CVMetalTexture?
        let result = CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, textureCache, pixelBuffer, nil,
                                                              format, width, height, plane, &reference)
        guard result == kCVReturnSuccess, let reference, let texture = CVMetalTextureGetTexture(reference) else {
            diagnostics.textureError = result == kCVReturnSuccess ? nil : result
            reportDiagnosticsIfChanged()
            reportFrameFailure(.texture)
            return nil
        }
        return Plane(metalReference: reference, texture: texture)
    }

    private func ycbcrMatrix(of buffer: CVPixelBuffer, height: Int) -> PanoramaYCbCrConversion.Matrix {
        let attachment = CVBufferCopyAttachment(buffer, kCVImageBufferYCbCrMatrixKey, nil) as? String
        if attachment == (kCVImageBufferYCbCrMatrix_ITU_R_601_4 as String) { return .bt601 }
        if attachment == (kCVImageBufferYCbCrMatrix_ITU_R_2020 as String) { return .bt2020 }
        if attachment == (kCVImageBufferYCbCrMatrix_ITU_R_709_2 as String) { return .bt709 }
        return height <= 576 ? .bt601 : .bt709
    }

    private func handlePresentation(displayed: Bool, generation: Int) {
        guard generation == outputGeneration else { return }
        if !displayed {
            lastUniforms = nil
            return
        }
        guard consecutiveFrameFailures == 0, !hasDisplayedFrame || reportedIssue != nil else { return }
        hasDisplayedFrame = true
        diagnostics.displayed = true
        reportDiagnosticsIfChanged()
        reportedIssue = nil
        onEvent(.frameDisplayed, generation)
    }

    private func handleCommandFailure(generation: Int) {
        guard generation == outputGeneration else { return }
        lastUniforms = nil
        report(.command)
    }

    private func reportFrameFailure(_ issue: PanoramaRenderIssue) {
        consecutiveFrameFailures += 1
        if consecutiveFrameFailures >= 3 { report(issue) }
    }

    private func report(_ issue: PanoramaRenderIssue) {
        guard reportedIssue != issue else { return }
        reportedIssue = issue
        onEvent(.issue(issue), outputGeneration)
    }

    private func reportDiagnosticsIfChanged() {
        guard diagnostics != reportedDiagnostics else { return }
        let snapshot = diagnostics
        reportedDiagnostics = snapshot
        let generation = outputGeneration
        Task { @MainActor [onEvent] in onEvent(.diagnostics(snapshot), generation) }
    }

    private func reportDisplayIfChanged(for view: MTKView) {
        guard let screen = view.window?.windowScene?.screen else { return }
        let supportsEDR = hdrPipeline != nil && hdrPlanarPipeline != nil && screen.potentialEDRHeadroom > 1
        guard supportsEDR != lastDisplaySupportsEDR else { return }
        lastDisplaySupportsEDR = supportsEDR
        let generation = outputGeneration
        Task { @MainActor [onEvent] in onEvent(.displaySupportsEDR(supportsEDR), generation) }
    }

    private func uniforms(for frame: Frame, view: MTKView) -> Uniforms {
        let manual = ProjectionMath.orientation(yaw: settings.constrainedYaw, pitch: settings.constrainedPitch)
        let interface: UIInterfaceOrientation
        if #available(iOS 26, *), let scene = view.window?.windowScene {
            interface = scene.effectiveGeometry.interfaceOrientation
        } else {
            interface = view.window?.windowScene?.interfaceOrientation ?? .unknown
        }
        let rawRotation = manual * motion.orientation(for: interface)
        let rotation = settings.projection == .vr180 ? PanoramaHemisphere.inFront(rawRotation) : rawRotation
        let dimensions = SIMD2(Float(frame.color.texture.width), Float(frame.color.texture.height))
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
        let colorFlags: UInt32 = (extendedRange ? 1 : 0) | (frame.linearP3 ? 2 : 0)
        return Uniforms(rotation: rotation.vector, viewportScale: scale, eyeSize: simd_max(eyeSize, SIMD2(repeating: 1)),
                        eyeOrigin: eyeOrigin, projection: projection, colorFlags: colorFlags,
                        ycbcrLevels: frame.conversion?.levels ?? .zero, ycbcrWeights: frame.conversion?.weights ?? .zero)
    }
}
