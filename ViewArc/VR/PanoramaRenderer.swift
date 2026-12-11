import AVFoundation
import CoreGraphics
import CoreVideo
import MetalKit
import QuartzCore
import simd

@MainActor
final class PanoramaRenderer: NSObject, @preconcurrency MTKViewDelegate {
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
        let transfer: UInt32
        let primaries: UInt32
        let peakNits: UInt32
        let chromaFlags: UInt32
        let generation: Int
    }

    private let commandQueue: MTLCommandQueue
    private let sdrPipeline: MTLRenderPipelineState
    private let hdrPipeline: MTLRenderPipelineState?
    private let sdrPlanarPipeline: MTLRenderPipelineState
    private let hdrPlanarPipeline: MTLRenderPipelineState?
    private let textureCache: CVMetalTextureCache
    private let worldSubtitles: WorldSubtitleMetalOverlay
    private let onEvent: @MainActor (PanoramaSurfaceEvent, Int) -> Void
    private let inFlight = DispatchSemaphore(value: 2)
    private let applicationActivity = MetalApplicationActivity()
    private var active = false
    private var frame: Frame?
    private var framesSinceCacheFlush = 0
    private var activityRevision: UInt64?
    private var output: AVPlayerItemVideoOutput?
    private var settings = VRSettings()
    private var resetGeneration = 0
    private var outputGeneration = 0
    private var mediaGeneration: Int?
    private var extendedRange = false
    private var hasConfiguredColor = false
    private var displayP3 = false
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
    private var viewportFrame: VRStateController.Frame?
    private var lastUniforms: PanoramaUniforms?
    private var lastSize = CGSize.zero
    private var lastSubtitleRevision: UInt64 = 0
    private var worldSubtitle: (text: String, preferences: SubtitlePreferences, italic: Bool)?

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
        self.worldSubtitles = WorldSubtitleMetalOverlay(device: device)
        self.onEvent = onEvent
        super.init()
    }

    func configure(_ view: MTKView, output: AVPlayerItemVideoOutput?, settings: VRSettings,
                   extendedRange: Bool, active: Bool, resetGeneration: Int, outputGeneration: Int,
                   mediaGeneration: Int, worldSubtitle: (text: String, preferences: SubtitlePreferences, italic: Bool)? = nil) {
        let changedMedia = self.mediaGeneration != mediaGeneration
        if self.output !== output || self.outputGeneration != outputGeneration || changedMedia {
            self.output = output
            self.outputGeneration = outputGeneration
            self.mediaGeneration = mediaGeneration
            if changedMedia || output == nil {
                frame = nil
                framesSinceCacheFlush = 0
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
        self.resetGeneration = resetGeneration
        self.settings = settings
        if self.worldSubtitle?.text != worldSubtitle?.text || self.worldSubtitle?.preferences != worldSubtitle?.preferences
            || self.worldSubtitle?.italic != worldSubtitle?.italic {
            self.worldSubtitle = worldSubtitle
            if let worldSubtitle {
                worldSubtitles.prepare(text: worldSubtitle.text, preferences: worldSubtitle.preferences, italic: worldSubtitle.italic)
            } else {
                worldSubtitles.clear()
            }
            lastUniforms = nil
        }
        let useEDR = extendedRange && hdrPipeline != nil && hdrPlanarPipeline != nil
        updateDisplayColor(for: view, extended: useEDR)
        self.active = active && output != nil
        if !self.active { VRStateController.shared.stop(owner: self) }
        reportDisplayIfChanged(for: view)
    }

    func displayTick(in view: MTKView, hostTime: CFTimeInterval, frameInterval: CFTimeInterval, player: AVPlayer) {
        let size = view.drawableSize
        guard active, applicationActivity.snapshot.applicationIsActive,
              let scene = view.window?.windowScene, size.width > 0, size.height > 0 else { return }
        self.hostTime = hostTime
        playerAdvances = player.timeControlStatus == .playing
        playerTime = !playerAdvances || frame?.generation != outputGeneration ? player.currentTime() : .invalid
        let orientation: UIInterfaceOrientation
        if #available(iOS 26, *) { orientation = scene.effectiveGeometry.interfaceOrientation }
        else { orientation = scene.interfaceOrientation }
        viewportFrame = VRStateController.shared.frame(settings: settings, interface: orientation, owner: self,
                                                       resetGeneration: resetGeneration,
                                                       targetTimestamp: hostTime, frameInterval: frameInterval)
        view.draw()
    }

    func stop() {
        active = false
        VRStateController.shared.stop(owner: self)
        outputGeneration += 1
        output = nil
        frame = nil
        viewportFrame = nil
        worldSubtitles.clear()
        CVMetalTextureCacheFlush(textureCache, 0)
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) { lastUniforms = nil }

    func draw(in view: MTKView) {
        let activity = applicationActivity.snapshot
        guard activity.applicationIsActive else { return }
        if activityRevision != activity.revision {
            activityRevision = activity.revision
            lastUniforms = nil
            lastSize = .zero
            consecutiveDrawableFailures = 0
        }
        updateDisplayColor(for: view, extended: extendedRange)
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
        let subtitleRevision = worldSubtitles.revision
        guard freshFrame || uniforms != lastUniforms || size != lastSize || subtitleRevision != lastSubtitleRevision else { return }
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
            encoder.setFragmentBytes(&uniforms, length: MemoryLayout<PanoramaUniforms>.stride, index: 0)
            encoder.setFragmentTexture(frame.color.texture, index: 0)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            if worldSubtitle != nil {
                worldSubtitles.drawPrepared(rotation: uniforms.rotation, aspect: uniforms.geometry.x, tangent: uniforms.geometry.y,
                                    anchorYaw: viewportFrame?.subtitleAnchorYaw ?? 0, extended: extendedRange,
                                    colorFormat: view.colorPixelFormat, wideColor: displayP3, encoder: encoder)
            }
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
            let notPermitted = MetalApplicationActivity.isNotPermitted(command.error)
            Task { @MainActor in
                guard let self else { return }
                self.handleCommandFailure(generation: generation,
                    interrupted: notPermitted || self.applicationActivity.snapshot != activity || !self.active)
            }
        }
        submitted = true
        command.commit()
        lastUniforms = uniforms
        lastSize = size
        lastSubtitleRevision = subtitleRevision
    }

    private func updateFrame() -> Bool {
        guard let output else { return false }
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
        guard let pixelBuffer = buffer else { return false }
        lastSampledTime = playerTime.isNumeric ? playerTime : sampledTime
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
        let transfer = colorTransfer(of: pixelBuffer)
        let primaries = colorPrimaries(of: pixelBuffer)
        let peakNits = transfer == 1 ? PanoramaHDRMetadata.peakNits(of: pixelBuffer) : 0
        switch format {
        case kCVPixelFormatType_32BGRA, kCVPixelFormatType_64RGBAHalf:
            let linear = format == kCVPixelFormatType_64RGBAHalf
            guard let color = makeTexture(from: pixelBuffer, format: linear ? .rgba16Float : .bgra8Unorm,
                                          width: width, height: height, plane: 0) else { return false }
            frame = Frame(pixelBuffer: pixelBuffer, color: color, chroma: nil, conversion: nil, linearP3: linear,
                          transfer: transfer, primaries: primaries, peakNits: peakNits, chromaFlags: 0, generation: generation)
        case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
             kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, kCVPixelFormatType_420YpCbCr10BiPlanarFullRange:
            let tenBit = format == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange || format == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
            let fullRange = format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange || format == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
            guard CVPixelBufferGetPlaneCount(pixelBuffer) == 2 else { reportFrameFailure(.unsupportedFrame); return false }
            guard let luma = makeTexture(from: pixelBuffer, format: tenBit ? .r16Unorm : .r8Unorm,
                                         width: CVPixelBufferGetWidthOfPlane(pixelBuffer, 0), height: CVPixelBufferGetHeightOfPlane(pixelBuffer, 0), plane: 0),
                  let chroma = makeTexture(from: pixelBuffer, format: tenBit ? .rg16Unorm : .rg8Unorm,
                                           width: CVPixelBufferGetWidthOfPlane(pixelBuffer, 1), height: CVPixelBufferGetHeightOfPlane(pixelBuffer, 1), plane: 1) else { return false }
            let matrix = PanoramaYCbCrConversion.matrixAttachment(of: pixelBuffer) ?? (height <= 576 ? .bt601 : .bt709)
            let conversion = PanoramaYCbCrConversion(isTenBit: tenBit, videoRange: !fullRange, matrix: matrix)
            frame = Frame(pixelBuffer: pixelBuffer, color: luma, chroma: chroma, conversion: conversion, linearP3: false,
                          transfer: transfer, primaries: primaries, peakNits: peakNits,
                          chromaFlags: PanoramaYCbCrConversion.chromaLocationFlags(of: pixelBuffer), generation: generation)
        default:
            reportFrameFailure(.unsupportedFrame)
            return false
        }
        framesSinceCacheFlush += 1
        if framesSinceCacheFlush == 30 {
            CVMetalTextureCacheFlush(textureCache, 0)
            framesSinceCacheFlush = 0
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

    private func colorTransfer(of buffer: CVPixelBuffer) -> UInt32 {
        let value = CVBufferCopyAttachment(buffer, kCVImageBufferTransferFunctionKey, nil) as? String
        if value == kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ as String { return 1 }
        if value == kCVImageBufferTransferFunction_ITU_R_2100_HLG as String { return 2 }
        return 0
    }

    private func colorPrimaries(of buffer: CVPixelBuffer) -> UInt32 {
        let value = CVBufferCopyAttachment(buffer, kCVImageBufferColorPrimariesKey, nil) as? String
        if value == kCVImageBufferColorPrimaries_P3_D65 as String { return 1 }
        if value == kCVImageBufferColorPrimaries_ITU_R_2020 as String { return 2 }
        return 0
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

    private func handleCommandFailure(generation: Int, interrupted: Bool) {
        guard generation == outputGeneration else { return }
        lastUniforms = nil
        lastSize = .zero
        if !interrupted { report(.command) }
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

    private func updateDisplayColor(for view: MTKView, extended: Bool) {
        let wide = extended || view.traitCollection.displayGamut == .P3
        guard extendedRange != extended || displayP3 != wide || !hasConfiguredColor else { return }
        extendedRange = extended
        displayP3 = wide
        hasConfiguredColor = true
        view.colorPixelFormat = extended ? .rgba16Float : .bgra8Unorm
        if let layer = view.layer as? CAMetalLayer {
            layer.wantsExtendedDynamicRangeContent = extended
            let space = extended ? CGColorSpace.extendedLinearDisplayP3 : wide ? CGColorSpace.displayP3 : CGColorSpace.sRGB
            layer.colorspace = CGColorSpace(name: space)
        }
        lastUniforms = nil
    }

    private func reportDisplayIfChanged(for view: MTKView) {
        guard let screen = view.window?.windowScene?.screen else { return }
        let supportsEDR = hdrPipeline != nil && hdrPlanarPipeline != nil && screen.potentialEDRHeadroom > 1
        guard supportsEDR != lastDisplaySupportsEDR else { return }
        lastDisplaySupportsEDR = supportsEDR
        let generation = outputGeneration
        Task { @MainActor [onEvent] in onEvent(.displaySupportsEDR(supportsEDR), generation) }
    }

    private func uniforms(for frame: Frame, view: MTKView) -> PanoramaUniforms {
        let aspect = Float(view.drawableSize.width / view.drawableSize.height)
        let rotation = viewportFrame?.rotation ?? ProjectionMath.orientation(yaw: 0, pitch: 0)
        let dimensions = SIMD2(Float(frame.color.texture.width), Float(frame.color.texture.height))
        let eye = ProjectionMath.eyeTransform(layout: settings.stereo, eye: settings.effectiveEye)
        let eyeSize = (dimensions * eye.scale).rounded(.down)
        let eyeOrigin = (dimensions * eye.offset).rounded(.up)
        let tangent = tan(Float((viewportFrame?.fieldOfView ?? settings.constrainedFieldOfView) * .pi / 360))
        let projection = settings.projection.shaderValue
        let colorFlags: UInt32 = (extendedRange ? 1 : 0) | (frame.linearP3 ? 2 : 0) | (displayP3 ? 4 : 0) | frame.chromaFlags
        let headroom = extendedRange ? Float(view.window?.windowScene?.screen.currentEDRHeadroom ?? 1) : 1
        let toneCurve = PanoramaHDRMetadata.toneCurve(transfer: frame.transfer, peakNits: frame.peakNits, headroom: headroom)
        return PanoramaUniforms(rotation: rotation.vector, toneCurve: toneCurve, eyeSize: simd_max(eyeSize, SIMD2(repeating: 1)),
                        eyeOrigin: eyeOrigin, projection: projection, colorFlags: colorFlags,
                        ycbcrLevels: frame.conversion?.levels ?? .zero, ycbcrWeights: frame.conversion?.weights ?? .zero,
                        geometry: SIMD4(aspect, tangent, dimensions.x, dimensions.y),
                        optics: SIMD4(Float(settings.constrainedIPDShift), Float(settings.constrainedDistortionK1),
                                      Float(settings.constrainedDistortionK2), max(1, headroom)),
                        layout: SIMD4(settings.stereo.shaderValue, settings.packing.shaderValue, settings.eye.shaderValue, settings.renderFlags),
                        appearance: SIMD4(settings.flatFill.shaderValue, frame.transfer, frame.primaries, settings.fisheye.shaderFlags),
                        fisheyeParams: settings.projectionParameters, fisheyeOffsets: settings.fisheye.shaderOffsets,
                        fisheyePoly: settings.fisheye.shaderPolynomial)
    }
}
