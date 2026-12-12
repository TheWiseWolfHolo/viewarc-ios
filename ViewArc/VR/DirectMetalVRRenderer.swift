import CoreFoundation
import CoreGraphics
import CoreVideo
import Metal
import QuartzCore
import UIKit
import os
import simd

final class MetalApplicationActivity: @unchecked Sendable {
    struct Snapshot: Equatable, Sendable {
        var applicationIsActive: Bool
        var revision: UInt64 = 0
    }

    private let status: OSAllocatedUnfairLock<Snapshot>
    private var observers: [NSObjectProtocol] = []

    @MainActor init() {
        let status = OSAllocatedUnfairLock(initialState: Snapshot(applicationIsActive: UIApplication.shared.applicationState != .background))
        self.status = status
        let notifications: [(Notification.Name, Bool)] = [
            (UIApplication.didEnterBackgroundNotification, false),
            (UIApplication.willEnterForegroundNotification, true),
            (UIApplication.didBecomeActiveNotification, true)
        ]
        observers = notifications.map { name, active in
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { _ in
                status.withLock {
                    guard $0.applicationIsActive != active else { return }
                    $0.applicationIsActive = active
                    $0.revision &+= 1
                }
            }
        }
    }

    deinit {
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
    }

    var snapshot: Snapshot { status.withLock { $0 } }

    static func isNotPermitted(_ error: (any Error)?) -> Bool {
        guard let error = error as NSError? else { return false }
        return error.domain == MTLCommandBufferErrorDomain && error.code == MTLCommandBufferError.notPermitted.rawValue
    }
}

final class DirectMetalVRRenderer: NSObject, @unchecked Sendable {
    struct Configuration: Sendable {
        var active = false
        var drawableSize = CGSize.zero
        var orientation: UIInterfaceOrientation = .portrait
        var supportsEDR = false
        var wideGamut = false
        var edrHeadroom: Float = 1
        var settings = VRSettings()
        var audioDelay = 0.0
    }

    private struct LayerConfiguration: Equatable, Sendable {
        let size: CGSize
        let extended: Bool
        let wide: Bool

        var pixelFormat: MTLPixelFormat { extended ? .rgba16Float : .bgra8Unorm }
    }

    private struct DrawState {
        let frame: UInt64
        let uniforms: PanoramaUniforms
        let layer: LayerConfiguration
        let captionRevision: UInt64
        let captionAnchorYaw: Float

        func matches(_ previous: Self) -> Bool {
            guard frame == previous.frame, layer == previous.layer, captionRevision == previous.captionRevision,
                  captionAnchorYaw == previous.captionAnchorYaw else { return false }
            var uniforms = self.uniforms
            uniforms.rotation = previous.uniforms.rotation
            return uniforms == previous.uniforms && !VRViewportMotion.rotationChanged(
                simd_quatf(vector: self.uniforms.rotation), simd_quatf(vector: previous.uniforms.rotation))
        }
    }

    private struct State {
        var configuration = Configuration()
        var running = true
        var presented = false
        var appliedLayerRevision: UInt64 = 0
        var needsRedraw = false
        var runLoop: CFRunLoop?
    }

    private enum Cadence: Float {
        case idle = 30, video = 60, motion = 120
    }

    private struct Plane {
        let reference: CVMetalTexture
        let texture: any MTLTexture
    }

    private struct Frame: @unchecked Sendable {
        let decoded: NativeVRDecodedFrame
        let luma: Plane
        let chroma: Plane
        let conversion: PanoramaYCbCrConversion
        let transfer: UInt32
        let primaries: UInt32
        let peakNits: UInt32
        let chromaFlags: UInt32
    }

    private let state = OSAllocatedUnfairLock(uncheckedState: State())
    private let layer: CAMetalLayer
    private let applicationActivity: MetalApplicationActivity
    private let worker: NativeVRWorker
    private let clock: NativeVRAudioClock
    private let viewport: DirectVRViewport
    private let edrActivated: @MainActor @Sendable () -> Void
    private let event: @MainActor @Sendable (PanoramaSurfaceEvent) -> Void
    private let commands: any MTLCommandQueue
    private let sdr: any MTLRenderPipelineState
    private let hdr: (any MTLRenderPipelineState)?
    private let textureCache: CVMetalTextureCache
    private let inFlight = DispatchSemaphore(value: 3)
    private let captions: WorldSubtitleMetalOverlay
    private var frame: Frame?
    private var timestamp: CFTimeInterval?
    private var requestedLayerConfiguration: LayerConfiguration?
    private var layerRevision: UInt64 = 0
    private var frameRevision: UInt64 = 0
    private var lastDraw: DrawState?
    private var activityRevision: UInt64?
    private var lastSignificantRotation: simd_quatf?
    private var lastMotionTime: CFTimeInterval = -.infinity
    private var lastFrameTime: CFTimeInterval = -.infinity
    private var cadence: Cadence = .video
    private var drawableFailures = 0
    private var reportedDisplaySupport: Bool?

    @MainActor init?(layer: CAMetalLayer, device: any MTLDevice, worker: NativeVRWorker, clock: NativeVRAudioClock,
          viewport: DirectVRViewport, edrActivated: @escaping @MainActor @Sendable () -> Void,
          event: @escaping @MainActor @Sendable (PanoramaSurfaceEvent) -> Void) {
        guard let commands = device.makeCommandQueue(), let library = device.makeDefaultLibrary(),
              let vertex = library.makeFunction(name: "panoramaVertex"),
              let fragment = library.makeFunction(name: "panoramaYCbCrFragment") else { return nil }
        func pipeline(_ pixelFormat: MTLPixelFormat) -> (any MTLRenderPipelineState)? {
            let description = MTLRenderPipelineDescriptor()
            description.vertexFunction = vertex
            description.fragmentFunction = fragment
            description.colorAttachments[0].pixelFormat = pixelFormat
            return try? device.makeRenderPipelineState(descriptor: description)
        }
        var cache: CVMetalTextureCache?
        guard let sdr = pipeline(.bgra8Unorm),
              CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, device, nil, &cache) == kCVReturnSuccess, let cache else { return nil }
        self.layer = layer
        applicationActivity = MetalApplicationActivity()
        self.worker = worker
        self.clock = clock
        self.viewport = viewport
        self.edrActivated = edrActivated
        self.event = event
        self.commands = commands
        self.sdr = sdr
        hdr = pipeline(.rgba16Float)
        textureCache = cache
        captions = WorldSubtitleMetalOverlay(device: device)
        super.init()
    }

    func start() {
        let thread = Thread { [self] in renderLoop() }
        thread.name = "ViewArc.NativeVR.Metal"
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    func stop() {
        state.withLockUnchecked {
            $0.running = false
            if let runLoop = $0.runLoop { CFRunLoopStop(runLoop); CFRunLoopWakeUp(runLoop) }
        }
    }

    func configure(_ configuration: Configuration) {
        state.withLockUnchecked { $0.configuration = configuration }
    }

    func setCaption(_ text: String, preferences: SubtitlePreferences, italic: Bool) {
        captions.prepare(text: text, preferences: preferences, italic: italic)
    }

    private func renderLoop() {
        let runLoop = CFRunLoopGetCurrent()!
        let link = CADisplayLink(target: self, selector: #selector(display(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
        link.add(to: .current, forMode: .common)
        state.withLockUnchecked { $0.runLoop = runLoop }
        while state.withLockUnchecked({ $0.running }) {
            CFRunLoopRunInMode(.defaultMode, 0.25, false)
        }
        link.invalidate()
        viewport.stop()
        frame = nil
        CVMetalTextureCacheFlush(textureCache, 0)
        state.withLockUnchecked { $0.runLoop = nil }
    }

    @objc private func display(_ link: CADisplayLink) {
        let activity = applicationActivity.snapshot
        let configuration = state.withLockUnchecked { state -> Configuration? in
            if state.needsRedraw {
                lastDraw = nil
                state.needsRedraw = false
            }
            return state.running ? state.configuration : nil
        }
        if activityRevision != activity.revision {
            activityRevision = activity.revision
            lastDraw = nil
            drawableFailures = 0
        }
        guard let configuration, activity.applicationIsActive, configuration.active,
              configuration.drawableSize.width > 0, configuration.drawableSize.height > 0 else {
            updateCadence(.idle, for: link)
            if timestamp != nil {
                viewport.stop()
                timestamp = nil
                lastDraw = nil
                lastSignificantRotation = nil
                lastMotionTime = -.infinity
                lastFrameTime = -.infinity
            }
            return
        }
        autoreleasepool {
            let target = link.targetTimestamp
            let interval = timestamp.map { link.timestamp - $0 } ?? target - link.timestamp
            timestamp = link.timestamp
            render(configuration, activity: activity, link: link, target: target, interval: interval)
        }
    }

    private func updateCadence(_ next: Cadence, for link: CADisplayLink) {
        guard next != cadence else { return }
        cadence = next
        link.preferredFrameRateRange = CAFrameRateRange(minimum: next == .motion ? 60 : 30,
                                                       maximum: max(60, next.rawValue), preferred: next.rawValue)
    }

    private func emit(_ value: PanoramaSurfaceEvent) {
        Task { @MainActor [event] in event(value) }
    }

    private func report(_ issue: PanoramaRenderIssue, during activity: MetalApplicationActivity.Snapshot) {
        Task { @MainActor [weak self] in
            guard let self, self.applicationActivity.snapshot == activity,
                  self.state.withLockUnchecked({ $0.running && $0.configuration.active }) else { return }
            self.event(.issue(issue))
        }
    }

    private func render(_ configuration: Configuration, activity: MetalApplicationActivity.Snapshot,
                        link: CADisplayLink, target: CFTimeInterval, interval: CFTimeInterval) {
        let pose = viewport.frame(settings: configuration.settings, orientation: configuration.orientation,
                                  targetTimestamp: target, interval: interval)
        let (_, generation, _) = worker.snapshot()
        let time = clock.mediaTime(forHostTime: target, audioDelay: configuration.audioDelay)
        let next = generation.flatMap { $0.nextFrame(at: $0.metrics().clockPrepared ? time : -.infinity) }
        if let next {
            guard let mapped = map(next) else { emit(.issue(.unsupportedFrame)); return }
            frame = mapped
            frameRevision &+= 1
            lastFrameTime = target
            if frameRevision % 30 == 0 { CVMetalTextureCacheFlush(textureCache, 0) }
        }
        if let previous = lastSignificantRotation {
            if VRViewportMotion.rotationChanged(pose.rotation, previous) {
                lastSignificantRotation = pose.rotation
                lastMotionTime = target
            }
        } else {
            lastSignificantRotation = pose.rotation
        }
        let playing = clock.isRunning
        let highFrameRate = target - lastFrameTime < 0.2
            && frame.map { $0.decoded.timing.duration > 0 && $0.decoded.timing.duration < 1.0 / 65 } == true
        if configuration.settings.projection == .flat || ProcessInfo.processInfo.isLowPowerModeEnabled {
            updateCadence(.video, for: link)
        } else if target - lastMotionTime < 0.2 || (playing && highFrameRate) {
            updateCadence(.motion, for: link)
        } else {
            updateCadence(playing || next != nil ? .video : .idle, for: link)
        }
        guard let frame else { return }
        let supportsEDR = configuration.supportsEDR && hdr != nil
        let extended = supportsEDR && frame.transfer != 0
        let wide = configuration.wideGamut || extended
        if supportsEDR != reportedDisplaySupport {
            reportedDisplaySupport = supportsEDR
            emit(.displaySupportsEDR(supportsEDR))
        }
        let layerConfiguration = LayerConfiguration(size: configuration.drawableSize, extended: extended, wide: wide)
        var uniforms = uniforms(frame, pose: pose, configuration: configuration, extended: extended, wide: wide,
                                drawableSize: layerConfiguration.size)
        let draw = DrawState(frame: frameRevision, uniforms: uniforms, layer: layerConfiguration,
                             captionRevision: captions.revision, captionAnchorYaw: pose.subtitleAnchorYaw)
        // The overlay's revision also changes when the asynchronous raster finishes.
        guard prepareLayer(layerConfiguration), lastDraw.map({ !draw.matches($0) }) ?? true,
              applicationActivity.snapshot == activity,
              inFlight.wait(timeout: .now()) == .success else { return }
        var committed = false
        defer { if !committed { inFlight.signal() } }
        guard let drawable = layer.nextDrawable() else {
            drawableFailures += 1
            if drawableFailures == 20 { report(.drawable, during: activity) }
            return
        }
        drawableFailures = 0
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = drawable.texture
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 1)
        guard let command = commands.makeCommandBuffer(), let encoder = command.makeRenderCommandEncoder(descriptor: pass) else {
            report(.command, during: activity)
            return
        }
        encoder.setRenderPipelineState(extended ? hdr ?? sdr : sdr)
        encoder.setFragmentTexture(frame.luma.texture, index: 0)
        encoder.setFragmentTexture(frame.chroma.texture, index: 1)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<PanoramaUniforms>.stride, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        captions.drawPrepared(rotation: uniforms.rotation, aspect: uniforms.geometry.x, tangent: uniforms.geometry.y,
                              anchorYaw: pose.subtitleAnchorYaw, extended: extended, colorFormat: layerConfiguration.pixelFormat,
                              wideColor: wide, encoder: encoder)
        encoder.endEncoding()
        guard applicationActivity.snapshot == activity else { return }
        if !state.withLockUnchecked({ $0.presented }) {
            var diagnostics = PanoramaSurfaceDiagnostics(displayTick: true)
            diagnostics.pixelFormat = CVPixelBufferGetPixelFormatType(frame.decoded.pixelBuffer)
            diagnostics.width = frame.luma.texture.width
            diagnostics.height = frame.luma.texture.height
            diagnostics.displayed = true
#if targetEnvironment(simulator)
            markPresented(diagnostics)
#else
            let snapshot = diagnostics
            drawable.addPresentedHandler { [weak self] drawable in
                guard drawable.presentedTime > 0 else { return }
                self?.markPresented(snapshot)
            }
#endif
        }
        command.present(drawable)
        command.addCompletedHandler { [weak self, frame, inFlight] command in
            _ = withExtendedLifetime(frame) { inFlight.signal() }
            guard command.status == .error, let self else { return }
            self.state.withLockUnchecked { $0.needsRedraw = true }
            if !MetalApplicationActivity.isNotPermitted(command.error) {
                self.report(.command, during: activity)
            }
        }
        lastDraw = draw
        committed = true
        command.commit()
    }

    private func prepareLayer(_ configuration: LayerConfiguration) -> Bool {
        if requestedLayerConfiguration != configuration {
            requestedLayerConfiguration = configuration
            lastDraw = nil
            layerRevision &+= 1
            let revision = layerRevision
            DispatchQueue.main.async { [weak self] in
                guard let self, self.state.withLockUnchecked({ $0.running }) else { return }
                let enablingEDR = configuration.extended && !self.layer.wantsExtendedDynamicRangeContent
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                self.layer.pixelFormat = configuration.pixelFormat
                self.layer.wantsExtendedDynamicRangeContent = configuration.extended
                self.layer.colorspace = CGColorSpace(name: configuration.extended ? CGColorSpace.extendedLinearDisplayP3
                    : configuration.wide ? CGColorSpace.displayP3 : CGColorSpace.sRGB)
                self.layer.drawableSize = configuration.size
                CATransaction.commit()
                self.state.withLockUnchecked { $0.appliedLayerRevision = revision }
                if enablingEDR { self.edrActivated() }
            }
            return false
        }
        return state.withLockUnchecked { $0.appliedLayerRevision == layerRevision }
    }

    private func markPresented(_ diagnostics: PanoramaSurfaceDiagnostics) {
        let announce = state.withLockUnchecked { state in
            guard state.running, !state.presented else { return false }
            state.presented = true
            return true
        }
        if announce {
            emit(.frameDisplayed)
            emit(.diagnostics(diagnostics))
        }
    }

    private func map(_ frame: NativeVRDecodedFrame) -> Frame? {
        let buffer = frame.pixelBuffer
        let format = CVPixelBufferGetPixelFormatType(buffer)
        let tenBit = format == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange || format == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
        let eightBit = format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange || format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        guard tenBit || eightBit, CVPixelBufferGetPlaneCount(buffer) == 2,
              let luma = plane(buffer, at: 0, format: tenBit ? .r16Unorm : .r8Unorm),
              let chroma = plane(buffer, at: 1, format: tenBit ? .rg16Unorm : .rg8Unorm) else { return nil }
        let fullRange = format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange || format == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
        let decodedMatrix: PanoramaYCbCrConversion.Matrix = switch frame.timing.matrix {
        case 3: .bt2020
        case 2: .bt709
        case 1: .bt601
        default: luma.texture.height <= 576 ? .bt601 : .bt709
        }
        let matrix = PanoramaYCbCrConversion.matrixAttachment(of: buffer) ?? decodedMatrix
        let transfer = CVBufferCopyAttachment(buffer, kCVImageBufferTransferFunctionKey, nil) as? String
        let primaries = CVBufferCopyAttachment(buffer, kCVImageBufferColorPrimariesKey, nil) as? String
        let transferCode: UInt32 = transfer == kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ as String ? 1
            : transfer == kCVImageBufferTransferFunction_ITU_R_2100_HLG as String ? 2 : frame.timing.transfer
        let primariesCode: UInt32 = primaries == kCVImageBufferColorPrimaries_ITU_R_2020 as String ? 2
            : primaries == kCVImageBufferColorPrimaries_P3_D65 as String ? 1 : frame.timing.primaries
        let attachedPeak = transferCode == 1 ? PanoramaHDRMetadata.peakNits(of: buffer) : 0
        return Frame(decoded: frame, luma: luma, chroma: chroma,
                     conversion: PanoramaYCbCrConversion(isTenBit: tenBit, videoRange: !fullRange, matrix: matrix),
                     transfer: transferCode, primaries: primariesCode,
                     peakNits: attachedPeak > 0 ? attachedPeak : frame.timing.peakNits,
                     chromaFlags: PanoramaYCbCrConversion.chromaLocationFlags(of: buffer))
    }

    private func plane(_ buffer: CVPixelBuffer, at index: Int, format: MTLPixelFormat) -> Plane? {
        var reference: CVMetalTexture?
        guard CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, textureCache, buffer, nil, format,
            CVPixelBufferGetWidthOfPlane(buffer, index), CVPixelBufferGetHeightOfPlane(buffer, index), index, &reference) == kCVReturnSuccess,
            let reference, let texture = CVMetalTextureGetTexture(reference) else { return nil }
        return Plane(reference: reference, texture: texture)
    }

    private func uniforms(_ frame: Frame, pose: DirectVRViewport.Frame, configuration: Configuration, extended: Bool,
                          wide: Bool, drawableSize: CGSize) -> PanoramaUniforms {
        let settings = configuration.settings
        let aspect = Float(drawableSize.width / drawableSize.height)
        let dimensions = SIMD2(Float(frame.luma.texture.width), Float(frame.luma.texture.height))
        let eye = ProjectionMath.eyeTransform(layout: settings.stereo, eye: settings.effectiveEye)
        let eyeSize = (dimensions * eye.scale).rounded(.down)
        let eyeOrigin = (dimensions * eye.offset).rounded(.up)
        let tangent = tan(Float(pose.fieldOfView * .pi / 360))
        let headroom = extended ? max(1, configuration.edrHeadroom) : 1
        let toneCurve = PanoramaHDRMetadata.toneCurve(transfer: frame.transfer, peakNits: frame.peakNits, headroom: headroom)
        let flags: UInt32 = (extended ? 1 : 0) | (wide ? 4 : 0) | frame.chromaFlags
        return PanoramaUniforms(rotation: pose.rotation.vector, toneCurve: toneCurve, eyeSize: simd_max(eyeSize, SIMD2(repeating: 1)),
            eyeOrigin: eyeOrigin, projection: settings.projection.shaderValue, colorFlags: flags,
            ycbcrLevels: frame.conversion.levels, ycbcrWeights: frame.conversion.weights,
            geometry: SIMD4(aspect, tangent, dimensions.x, dimensions.y),
            optics: SIMD4(Float(settings.constrainedIPDShift), Float(settings.constrainedDistortionK1),
                          Float(settings.constrainedDistortionK2), headroom),
            layout: SIMD4(settings.stereo.shaderValue, settings.packing.shaderValue, settings.eye.shaderValue, settings.renderFlags),
            appearance: SIMD4(settings.flatFill.shaderValue, frame.transfer, frame.primaries, settings.fisheye.shaderFlags),
            fisheyeParams: settings.projectionParameters, fisheyeOffsets: settings.fisheye.shaderOffsets,
            fisheyePoly: settings.fisheye.shaderPolynomial)
    }
}
