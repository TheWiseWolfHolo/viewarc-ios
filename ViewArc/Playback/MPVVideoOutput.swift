import CoreVideo
import Dispatch
import Foundation
import Libmpv

final class MPVVideoOutput: @unchecked Sendable {
    struct InitializationError: Error, Equatable, Sendable {
        let status: Int32
    }

    struct RenderFailure: Equatable, Sendable {
        enum Stage: String, Equatable, Sendable { case pool, buffer, lock, layout, render }

        let stage: Stage
        let status: Int32
    }

    private struct Size: Equatable {
        let width: Int
        let height: Int

        init?(width: Int, height: Int) {
            guard (1...16_384).contains(width), (1...16_384).contains(height),
                  width * height <= 8_192 * 4_320 else { return nil }
            self.width = width
            self.height = height
        }

        var allocationThreshold: Int {
            // Allow a displayed frame and its replacement. Larger RGB frames need a smaller pool.
            min(4, max(2, (128 * 1_024 * 1_024) / (width * height * 4)))
        }
    }

    private final class WakeSignal: @unchecked Sendable {
        let source: DispatchSourceUserDataAdd

        init(queue: DispatchQueue) { source = DispatchSource.makeUserDataAddSource(queue: queue) }

        func signal() { source.add(data: 1) }
    }

    private static let updateCallback: @convention(c) (UnsafeMutableRawPointer?) -> Void = { pointer in
        guard let pointer else { return }
        Unmanaged<WakeSignal>.fromOpaque(pointer).takeUnretainedValue().signal()
    }

    // Render context, size and pool are owned by this queue. Only the published buffer and error use the lock.
    private let renderQueue: DispatchQueue
    private let wakeSignal: WakeSignal
    private let frameLock = NSLock()
    private var context: OpaquePointer?
    private var size: Size?
    private var pool: CVPixelBufferPool?
    private var poolObserver: NSObjectProtocol?
    private var allocationAttributes: CFDictionary?
    private var framePending = false
    private var seenRealFrame = false
    private var latestFrame: CVPixelBuffer?
    private var lastRenderFailure: RenderFailure?

    init(handle: OpaquePointer) throws {
        let queue = DispatchQueue(label: "app.viewarc.mpv.video-output", qos: .userInitiated)
        renderQueue = queue
        wakeSignal = WakeSignal(queue: queue)
        wakeSignal.source.setEventHandler { [weak self] in self?.update() }
        wakeSignal.source.activate()
        try renderQueue.sync {
            var context: OpaquePointer?
            let status = "sw".withCString { backend in
                var parameters = [
                    mpv_render_param(type: MPV_RENDER_PARAM_API_TYPE, data: UnsafeMutableRawPointer(mutating: backend)),
                    mpv_render_param(type: MPV_RENDER_PARAM_INVALID, data: nil),
                ]
                return parameters.withUnsafeMutableBufferPointer {
                    mpv_render_context_create(&context, handle, $0.baseAddress)
                }
            }
            guard status >= 0, let context else {
                throw InitializationError(status: status < 0 ? status : Int32(MPV_ERROR_GENERIC.rawValue))
            }
            self.context = context
            mpv_render_context_set_update_callback(context, Self.updateCallback, Unmanaged.passUnretained(wakeSignal).toOpaque())
        }
    }

    deinit {
        // No queued job can still own this instance. The caller must still close before destroying the mpv core.
        releaseResources()
    }

    var renderFailure: RenderFailure? { frameLock.withLock { lastRenderFailure } }

    func setSize(width: Int, height: Int) {
        guard width > 0, height > 0 else { return }
        renderQueue.async { [self] in
            guard context != nil else { return }
            guard let newSize = Size(width: width, height: height) else {
                releasePool()
                size = nil
                recordFailure(.layout, status: kCVReturnInvalidSize)
                return
            }
            guard size != newSize || pool == nil else { return }
            configurePool(for: newSize)
            renderPendingFrame()
        }
    }

    func takeFrame() -> CVPixelBuffer? {
        frameLock.withLock {
            let frame = latestFrame
            latestFrame = nil
            return frame
        }
    }

    func close(completion: @escaping @Sendable () -> Void) {
        renderQueue.async { [self] in
            releaseResources()
            completion()
        }
    }

    private func update() {
        guard let context else { return }
        let updates = mpv_render_context_update(context)
        if updates & UInt64(MPV_RENDER_UPDATE_FRAME.rawValue) != 0, shouldPublishUpdate(from: context) {
            framePending = true
        }
        renderPendingFrame()
    }

    private func shouldPublishUpdate(from context: OpaquePointer) -> Bool {
        guard !seenRealFrame else { return true }
        var info = mpv_render_frame_info()
        let status = withUnsafeMutablePointer(to: &info) {
            mpv_render_context_get_info(context, mpv_render_param(type: MPV_RENDER_PARAM_NEXT_FRAME_INFO, data: UnsafeMutableRawPointer($0)))
        }
        guard status >= 0 else { recordFailure(.render, status: status); return false }
        guard info.flags & UInt64(MPV_RENDER_FRAME_INFO_PRESENT.rawValue) != 0 else { return false }
        if info.flags & UInt64(MPV_RENDER_FRAME_INFO_REDRAW.rawValue) != 0 {
            // Acknowledge the VO's redraw request without handing a pre-video surface to Metal.
            discardRedraw(from: context)
            return false
        }
        // Set this before checking the size. A real paused frame can arrive while dimensions are still unknown.
        seenRealFrame = true
        return true
    }

    private func discardRedraw(from context: OpaquePointer) {
        var skip: Int32 = 1
        let status = withUnsafeMutablePointer(to: &skip) { skip in
            var parameters = [
                mpv_render_param(type: MPV_RENDER_PARAM_SKIP_RENDERING, data: UnsafeMutableRawPointer(skip)),
                mpv_render_param(type: MPV_RENDER_PARAM_INVALID, data: nil),
            ]
            return parameters.withUnsafeMutableBufferPointer { mpv_render_context_render(context, $0.baseAddress) }
        }
        if status < 0 { recordFailure(.render, status: status) }
    }

    private func configurePool(for newSize: Size) {
        releasePool()
        size = newSize
        let attributes: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: newSize.width,
            kCVPixelBufferHeightKey as String: newSize.height,
            kCVPixelBufferBytesPerRowAlignmentKey as String: 64,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: String](),
            kCVPixelBufferMetalCompatibilityKey as String: true,
        ]
        var pool: CVPixelBufferPool?
        let status = CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &pool)
        guard status == kCVReturnSuccess, let pool else {
            recordFailure(.pool, status: status == kCVReturnSuccess ? kCVReturnPoolAllocationFailed : status)
            return
        }
        self.pool = pool
        allocationAttributes = [kCVPixelBufferPoolAllocationThresholdKey as String: newSize.allocationThreshold] as CFDictionary
        poolObserver = NotificationCenter.default.addObserver(
            forName: Notification.Name(kCVPixelBufferPoolFreeBufferNotification as String), object: pool, queue: nil
        ) { [wakeSignal] _ in wakeSignal.signal() }
    }

    private func renderPendingFrame() {
        guard framePending, let context, let size, let pool, let allocationAttributes else { return }
        var buffer: CVPixelBuffer?
        var allocation = CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(nil, pool, allocationAttributes, &buffer)
        if allocation == kCVReturnWouldExceedAllocationThreshold, discardPublishedFrame() {
            // An older, unconsumed frame is the only allocation that can be reclaimed immediately.
            allocation = CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(nil, pool, allocationAttributes, &buffer)
        }
        if allocation == kCVReturnWouldExceedAllocationThreshold { return }
        framePending = false
        guard allocation == kCVReturnSuccess, let buffer else {
            recordFailure(.buffer, status: allocation == kCVReturnSuccess ? kCVReturnAllocationFailed : allocation)
            return
        }
        guard render(context, into: buffer, size: size) else { return }
        frameLock.withLock {
            latestFrame = buffer
            lastRenderFailure = nil
        }
    }

    private func render(_ context: OpaquePointer, into buffer: CVPixelBuffer, size: Size) -> Bool {
        let lockStatus = CVPixelBufferLockBaseAddress(buffer, [])
        guard lockStatus == kCVReturnSuccess else {
            recordFailure(.lock, status: lockStatus)
            return false
        }
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        var stride = CVPixelBufferGetBytesPerRow(buffer)
        guard let baseAddress = CVPixelBufferGetBaseAddress(buffer), UInt(bitPattern: baseAddress) % 4 == 0,
              stride >= size.width * 4, stride.isMultiple(of: 4),
              stride <= CVPixelBufferGetDataSize(buffer) / size.height else {
            recordFailure(.layout, status: kCVReturnInvalidArgument)
            return false
        }

        var dimensions = [Int32(size.width), Int32(size.height)]
        let status = dimensions.withUnsafeMutableBufferPointer { dimensions in
            withUnsafeMutablePointer(to: &stride) { stride in
                "bgr0".withCString { format in
                    var parameters = [
                        mpv_render_param(type: MPV_RENDER_PARAM_SW_SIZE, data: dimensions.baseAddress.map { UnsafeMutableRawPointer($0) }),
                        mpv_render_param(type: MPV_RENDER_PARAM_SW_FORMAT, data: UnsafeMutableRawPointer(mutating: format)),
                        mpv_render_param(type: MPV_RENDER_PARAM_SW_STRIDE, data: UnsafeMutableRawPointer(stride)),
                        mpv_render_param(type: MPV_RENDER_PARAM_SW_POINTER, data: baseAddress),
                        mpv_render_param(type: MPV_RENDER_PARAM_INVALID, data: nil),
                    ]
                    return parameters.withUnsafeMutableBufferPointer {
                        mpv_render_context_render(context, $0.baseAddress)
                    }
                }
            }
        }
        guard status >= 0 else {
            recordFailure(.render, status: status)
            return false
        }
        return true
    }

    private func recordFailure(_ stage: RenderFailure.Stage, status: Int32) {
        frameLock.withLock { lastRenderFailure = RenderFailure(stage: stage, status: status) }
    }

    @discardableResult
    private func discardPublishedFrame() -> Bool {
        // Release outside the lock so free-buffer notifications can run without lock dependencies.
        let discarded = takeFrame()
        return discarded != nil
    }

    private func releasePool() {
        if let poolObserver { NotificationCenter.default.removeObserver(poolObserver) }
        poolObserver = nil
        pool = nil
        allocationAttributes = nil
        discardPublishedFrame()
    }

    private func releaseResources() {
        if let context {
            mpv_render_context_set_update_callback(context, nil, nil)
            mpv_render_context_free(context)
            self.context = nil
        }
        wakeSignal.source.cancel()
        framePending = false
        seenRealFrame = false
        size = nil
        releasePool()
    }
}
