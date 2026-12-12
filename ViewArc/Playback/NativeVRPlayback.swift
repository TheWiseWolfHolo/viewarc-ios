import CoreVideo
import Foundation
import QuartzCore

extension VANativeVRMediaInfo {
    var embeddedVRFormat: EmbeddedVRVideoFormat {
        let projection: EmbeddedVRVideoFormat.Projection?
        switch self.projection {
        case 1: projection = .vr180
        case 2: projection = .vr360
        case 3: projection = .fisheye
        case 4: projection = .cubemap3x2
        case 5: projection = .eac360
        case -1: projection = .unsupported
        default: projection = nil
        }
        let stereo: VRStereoLayout? = switch self.stereo {
        case 1: .sideBySide
        case 2: .topBottom
        case 3: .mono
        default: nil
        }
        let aspect: Double? = width > 0 && height > 0 ? Double(width) / Double(height) : nil
        return EmbeddedVRVideoFormat(projection: projection, stereo: stereo, eyeSwap: stereo == nil ? nil : eyeSwap,
                                     cubePadding: projection == .cubemap3x2 ? cubePadding : nil, aspect: aspect)
    }
}

struct NativeVRTrack: Sendable {
    let index: Int32
    let kind: Int32
    let text: Bool
    let title: String
    let codec: String?

    var id: String { "ffmpeg:\(index)" }
}

struct NativeVRMedia: @unchecked Sendable {
    let info: VANativeVRMediaInfo
    let tracks: [NativeVRTrack]

    static func probeRelayFormat(url: URL) async -> EmbeddedVRVideoFormat? {
        await Task.detached(priority: .utility) { () -> EmbeddedVRVideoFormat? in
            guard let session = VANativeVRCreate() else { return nil }
            defer { VANativeVRClose(session) }
            var info = VANativeVRMediaInfo()
            let result = url.absoluteString.withCString { VANativeVRProbeRelay(session, $0, &info) }
            return result >= 0 ? info.embeddedVRFormat : nil
        }.value
    }
}

struct NativeVRRequest: Equatable, Sendable {
    var serial: UInt64 = 0
    var position: Double
    var audioIndex: Int32
    var subtitleIndex: Int32
    var videoEnabled = true
    var reopenVideo = false
    var alignToKeyframe = true
}

final class NativeVRGeneration: @unchecked Sendable {
    struct Progress {
        var startPosition: Double
        var clockPrepared = false
        var firstVideo = false
        var targetVideoReady = false
        var videoExhaustedAtSeek = false
        var videoEnd = 0.0
        var audioEnd = 0.0
        var droppedFrames = 0
        var hdr = false
    }

    private struct Cue {
        let start: Double
        let end: Double
        let text: String
    }

    let request: NativeVRRequest
    let videoPackets: NativeVRQueue<NativeVRPacket>
    let audioPackets = NativeVRQueue<NativeVRPacket>(limit: 8 * 1_024 * 1_024)
    let frames: NativeVRQueue<NativeVRDecodedFrame>
    let pcm = NativeVRQueue<NativeVRPCM>(limit: 144_000)
    private let lock = NSLock()
    private let startCondition = NSCondition()
    private var resolvedStart: Double?
    private var cancelled = false
    private var progress: Progress
    private var cues: [Cue] = []

    init(request: NativeVRRequest, width: Int32, lowMemory: Bool, memoryConstrained: Bool) {
        self.request = request
        progress = Progress(startPosition: request.position, videoEnd: request.position, audioEnd: request.position)
        videoPackets = NativeVRQueue(limit: (lowMemory ? 32 : 64) * 1_024 * 1_024)
        frames = NativeVRQueue(limit: memoryConstrained ? 3 : width >= 5_000 ? 4 : 6)
    }

    func constrainMemory() {
        frames.setLimit(3)
        videoPackets.setLimit(32 * 1_024 * 1_024)
    }

    var isStartPositionResolved: Bool {
        startCondition.withLock { resolvedStart != nil }
    }

    @discardableResult
    func resolveStartPosition(_ position: Double) -> (position: Double, didResolve: Bool) {
        let clamped = position.isFinite ? max(0, position) : max(0, request.position)
        return startCondition.withLock {
            if let existing = resolvedStart { return (existing, false) }
            if cancelled { return (clamped, false) }
            lock.withLock {
                progress.startPosition = clamped
                progress.videoEnd = clamped
                progress.audioEnd = clamped
            }
            resolvedStart = clamped
            startCondition.broadcast()
            return (clamped, true)
        }
    }

    func waitForStartPosition() -> Double? {
        startCondition.lock()
        defer { startCondition.unlock() }
        while !cancelled && resolvedStart == nil { startCondition.wait() }
        return cancelled ? nil : resolvedStart
    }

    func cancel() {
        startCondition.withLock {
            cancelled = true
            startCondition.broadcast()
        }
        videoPackets.abort()
        audioPackets.abort()
        frames.abort()
        pcm.abort()
    }

    func nextFrame(at time: Double) -> NativeVRDecodedFrame? {
        let result = frames.pop { $0.isSeekPreview || $0.timing.pts <= time + 0.004 }
        if result.skipped > 0 {
            lock.withLock { progress.droppedFrames += result.skipped }
        }
        return result.element
    }

    func enqueue(_ frame: NativeVRDecodedFrame, reachesTarget: Bool = true) -> Bool {
        guard frames.push(frame) else { return false }
        lock.withLock {
            progress.firstVideo = true
            if reachesTarget { progress.targetVideoReady = true }
            progress.videoEnd = max(progress.videoEnd, frame.timing.pts + frame.timing.duration)
            progress.hdr = frame.timing.transfer != 0
        }
        return true
    }

    func recordDroppedFrames(_ count: Int) {
        guard count > 0 else { return }
        lock.withLock { progress.droppedFrames += count }
    }

    func recordAudioEnd(_ time: Double) { lock.withLock { progress.audioEnd = max(progress.audioEnd, time) } }
    func markVideoExhaustedAtSeek() { lock.withLock { progress.videoExhaustedAtSeek = true } }
    func markClockPrepared() { lock.withLock { progress.clockPrepared = true } }

    func metrics() -> Progress { lock.withLock { progress } }

    func addCue(start: Double, end: Double, text: String, playhead: Double, subtitleDelay: Double) {
        lock.withLock {
            let cutoff = playhead - 3 - max(0, subtitleDelay)
            cues.removeAll { $0.end < cutoff }
            if cues.count == 256 { cues.remove(at: cues.startIndex) }
            cues.append(Cue(start: start, end: end, text: text))
        }
    }

    func subtitle(at time: Double) -> String {
        lock.withLock { cues.filter { $0.start <= time && time < $0.end }.map(\.text).joined(separator: "\n") }
    }
}

final class NativeVRWorker: @unchecked Sendable {
    private let session: OpaquePointer
    private let condition = NSCondition()
    private static let subtitleOverrides = try! NSRegularExpression(pattern: #"\{\\[^}]*\}"#)

    private let demuxQueue = DispatchQueue(label: "ViewArc.NativeVR.Demux", qos: .userInitiated)
    private let videoQueue = DispatchQueue(label: "ViewArc.NativeVR.Video", qos: .userInitiated)
    private let audioQueue = DispatchQueue(label: "ViewArc.NativeVR.Audio", qos: .userInteractive)
    private let lowMemory = ProcessInfo.processInfo.physicalMemory < 5 * 1_024 * 1_024 * 1_024
    private var requested: NativeVRRequest
    private var current: NativeVRGeneration?
    private var media: NativeVRMedia?
    private var failure: Int32?
    private var pressure = false
    private var closed = false
    private var triedVideoRecovery = false
    private var audioDelay = 0.0
    private var subtitleDelay = 0.0

    init?(request: NativeVRRequest) {
        guard let session = VANativeVRCreate() else { return nil }
        self.session = session
        requested = request
    }

    deinit { VANativeVRClose(session) }

    func start(url: URL, clock: NativeVRAudioClock) {
        demuxQueue.async { self.demux(url, clock: clock) }
    }

    func snapshot() -> (NativeVRMedia?, NativeVRGeneration?, Int32?) {
        condition.withLock { (media, current, failure) }
    }

    @discardableResult
    func change(force: Bool = false, _ update: (inout NativeVRRequest) -> Void) -> Bool {
        condition.withLock {
            guard !closed, failure == nil else { return false }
            let previous = requested
            update(&requested)
            guard force || requested != previous else { return false }
            if !requested.videoEnabled || !previous.videoEnabled { triedVideoRecovery = false }
            requested.serial &+= 1
            if media != nil { VANativeVRInterrupt(session, requested.serial) }
            current?.cancel()
            current = nil
            condition.broadcast()
            return true
        }
    }

    func setAudioDelay(_ delay: Double) { condition.withLock { audioDelay = delay } }
    func setSubtitleDelay(_ delay: Double) { condition.withLock { subtitleDelay = delay } }

    func close() {
        condition.withLock {
            closed = true
            VANativeVRInterrupt(session, .max)
            current?.cancel()
            current = nil
            condition.broadcast()
        }
    }

    func constrainMemory() {
        condition.withLock {
            pressure = true
            current?.constrainMemory()
        }
    }

    func fail(_ code: Int32, serial: UInt64) {
        condition.withLock {
            guard !closed, requested.serial == serial else { return }
            failure = code
            VANativeVRInterrupt(session, .max)
            current?.cancel()
            condition.broadcast()
        }
    }

    private func failOpening(_ code: Int32) {
        condition.withLock {
            if !closed { failure = code }
        }
    }

    private func recoverVideo(_ code: Int32, serial: UInt64, position: Double) -> Bool {
        condition.withLock {
            guard !closed, failure == nil, !triedVideoRecovery, requested.serial == serial,
                  media?.info.seekable == true, VANativeVRVideoErrorCanReopen(code) else { return false }
            triedVideoRecovery = true
            requested.serial &+= 1
            requested.reopenVideo = true
            requested.alignToKeyframe = false
            if position.isFinite { requested.position = max(0, position) }
            VANativeVRInterrupt(session, requested.serial)
            current?.cancel()
            current = nil
            condition.broadcast()
            return true
        }
    }

    private func isCurrent(_ serial: UInt64) -> Bool {
        condition.withLock { !closed && failure == nil && requested.serial == serial }
    }

    private func demux(_ url: URL, clock: NativeVRAudioClock) {
        let first = condition.withLock { requested }
        var info = VANativeVRMediaInfo()
        let code: Int32
        if url.isFileURL {
            code = url.path.withCString { VANativeVROpenLocal(session, $0, first.audioIndex, &info) }
        } else {
            code = url.absoluteString.withCString { VANativeVROpen(session, $0, first.audioIndex, &info) }
        }
        if code < 0 {
            failOpening(code)
            return
        }
        let tracks = (0..<VANativeVRTrackCount(session)).compactMap { index -> NativeVRTrack? in
            let track = VANativeVRTrack(session, index)
            guard track.kind == VA_NATIVE_VR_AUDIO || track.kind == VA_NATIVE_VR_SUBTITLE else { return nil }
            let codec = track.codec.flatMap { String(validatingCString: $0) }
            let title = [track.title.flatMap { String(validatingCString: $0) },
                         track.language.flatMap { String(validatingCString: $0) }, codec]
                .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
            return NativeVRTrack(index: index, kind: track.kind, text: track.text,
                title: title.isEmpty ? "轨道 \(index)" : title, codec: codec)
        }
        let metadata = NativeVRMedia(info: info, tracks: tracks)
        condition.withLock {
            media = metadata
            if requested.audioIndex == first.audioIndex { requested.audioIndex = info.audioIndex }
            if !info.seekable { requested.position = 0 }
        }
        var last: UInt64?
        var video: OpaquePointer?
        var audio: OpaquePointer?
        var subtitle: OpaquePointer?
        var lastAudioIndex: Int32?
        var lastSubtitleIndex: Int32?
        defer {
            if let video { VANativeVRFreeDecoder(video) }
            if let audio { VANativeVRFreeDecoder(audio) }
            if let subtitle { VANativeVRFreeDecoder(subtitle) }
        }
        while let generation = nextGeneration(after: last, width: info.width) {
            let request = generation.request
            let firstGeneration = last == nil
            last = request.serial
            VANativeVRBeginRead(session, request.serial)
            let performingSeek = info.seekable && (!firstGeneration || request.position > 0.1)
            let nearEnd = info.duration > 0 && request.position >= info.duration - 0.5
            let keyframeSeek = performingSeek && info.width >= 3_840 && request.alignToKeyframe && !nearEnd
            if performingSeek {
                let code = VANativeVRSeek(session, request.position, keyframeSeek)
                if code < 0 { fail(code, serial: request.serial); continue }
            }
            guard isCurrent(request.serial) else { continue }
            let workers = DispatchGroup()
            let alignToFirstKeyframe = request.videoEnabled && keyframeSeek
            let prepareClockOnce: @Sendable (Double) -> Double = { position in
                let (effective, didResolve) = generation.resolveStartPosition(position)
                if didResolve {
                    clock.prepare(serial: request.serial, position: effective,
                                  source: request.audioIndex >= 0 ? generation.pcm : nil) {
                        generation.markClockPrepared()
                    }
                }
                return effective
            }
            if !alignToFirstKeyframe {
                _ = prepareClockOnce(request.position)
            }
            var status: Int32 = 0
            status = prepareDecoder(&video, index: request.videoEnabled ? info.videoIndex : -1,
                reopen: request.reopenVideo || !request.videoEnabled, position: request.position)
            if status < 0 { _ = prepareClockOnce(request.position); fail(status, serial: request.serial); continue }
            status = prepareDecoder(&audio, index: request.audioIndex,
                reopen: lastAudioIndex != request.audioIndex, position: request.position)
            if status < 0 { _ = prepareClockOnce(request.position); fail(status, serial: request.serial); continue }
            status = prepareDecoder(&subtitle, index: request.subtitleIndex,
                reopen: lastSubtitleIndex != request.subtitleIndex, position: request.position)
            if status < 0 { _ = prepareClockOnce(request.position); fail(status, serial: request.serial); continue }
            lastAudioIndex = request.audioIndex
            lastSubtitleIndex = request.subtitleIndex
            if video == nil {
                _ = prepareClockOnce(request.position)
            }
            if let video {
                let handle = DecoderHandle(pointer: video)
                let duration = info.duration
                videoQueue.async(group: workers) {
                    self.decodeVideo(handle.pointer, generation: generation, alignToFirstKeyframe: alignToFirstKeyframe,
                                     duration: duration, clock: clock, prepareClockOnce: prepareClockOnce)
                }
            }
            if let audio {
                let handle = DecoderHandle(pointer: audio)
                audioQueue.async(group: workers) {
                    self.decodeAudio(handle.pointer, generation: generation, clock: clock)
                }
            }
            readPackets(generation, videoIndex: info.videoIndex, subtitle: subtitle, clock: clock,
                        prepareClockOnce: prepareClockOnce)
            workers.wait()
            let progress = generation.metrics()
            if request.videoEnabled, !progress.firstVideo, !progress.videoExhaustedAtSeek {
                fail(Int32(VA_NATIVE_VR_FALLBACK_REQUIRED), serial: request.serial)
            }
        }
    }

    private func prepareDecoder(_ decoder: inout OpaquePointer?, index: Int32, reopen: Bool, position: Double) -> Int32 {
        if reopen, let existing = decoder {
            VANativeVRFreeDecoder(existing)
            decoder = nil
        }
        guard index >= 0 else { return 0 }
        if let decoder {
            VANativeVRFlushDecoder(decoder, position)
            return 0
        }
        var code: Int32 = 0
        decoder = VANativeVRMakeDecoder(session, index, position, &code)
        return code
    }

    private struct DecoderHandle: @unchecked Sendable {
        let pointer: OpaquePointer
    }

    private func nextGeneration(after serial: UInt64?, width: Int32) -> NativeVRGeneration? {
        condition.lock()
        defer { condition.unlock() }
        while !closed && failure == nil && requested.serial == serial { condition.wait() }
        guard !closed, failure == nil else { return nil }
        // A request made while opening may precede the first demux read.
        VANativeVRInterrupt(session, requested.serial)
        let generation = NativeVRGeneration(request: requested, width: width, lowMemory: lowMemory, memoryConstrained: pressure)
        pressure = false
        requested.reopenVideo = false
        current = generation
        return generation
    }

    private func readPackets(_ generation: NativeVRGeneration, videoIndex: Int32, subtitle: OpaquePointer?,
                             clock: NativeVRAudioClock, prepareClockOnce: @Sendable (Double) -> Double) {
        let request = generation.request
        defer {
            _ = prepareClockOnce(request.position)
            generation.videoPackets.finish()
            generation.audioPackets.finish()
        }
        while isCurrent(request.serial) {
            var info = VANativeVRPacketInfo()
            var status: Int32 = 0
            guard let pointer = VANativeVRReadPacket(session, &info, &status) else {
                if status < 0 { fail(status, serial: request.serial) }
                return
            }
            let packet = NativeVRPacket(pointer, pts: info.pts, isKeyframe: info.isKeyframe)
            let queue: NativeVRQueue<NativeVRPacket>?
            switch info.streamIndex {
            case videoIndex: queue = request.videoEnabled ? generation.videoPackets : nil
            case request.audioIndex:
                if !generation.isStartPositionResolved
                    && (generation.audioPackets.bufferedDuration >= 12.0 || generation.audioPackets.bufferedCost >= 6 * 1_024 * 1_024
                        || generation.videoPackets.isBackpressured) {
                    _ = prepareClockOnce(request.position)
                }
                queue = generation.audioPackets
            default: queue = nil
            }
            if let queue {
                guard queue.push(packet, cost: max(256, Int(info.byteCount)), duration: max(0, info.duration)) else { return }
            } else if info.streamIndex == request.subtitleIndex, let subtitle {
                var start = 0.0
                var end = 0.0
                if let bytes = VANativeVRDecodeText(subtitle, packet.pointer, &start, &end), end > start,
                   let text = String(validatingCString: bytes) {
                    let range = NSRange(text.startIndex..<text.endIndex, in: text)
                    let plain = Self.subtitleOverrides.stringByReplacingMatches(in: text, range: range, withTemplate: "")
                        .replacingOccurrences(of: "\\N", with: "\n").replacingOccurrences(of: "\\n", with: "\n")
                        .replacingOccurrences(of: "\\h", with: " ")
                    let delay = condition.withLock { subtitleDelay }
                    generation.addCue(start: start, end: end, text: plain, playhead: clock.mediaTime, subtitleDelay: delay)
                }
            }
        }
    }

    private func decodeVideo(_ decoder: OpaquePointer, generation: NativeVRGeneration, alignToFirstKeyframe: Bool,
                             duration: Double, clock: NativeVRAudioClock, prepareClockOnce: @Sendable (Double) -> Double) {
        defer {
            VANativeVRSetSkipNonReference(decoder, false)
            _ = prepareClockOnce(generation.request.position)
            generation.frames.finish()
        }
        let request = generation.request
        var effectiveStart = request.position
        var firstFrame = true
        var sentTargetFrame = false
        var skippedBeforeSeek = false
        var syncPolicy = NativeVRVideoSyncPolicy()
        var lastSkipNonRef = false
        var pendingPacket: NativeVRPacket?
        while isCurrent(request.serial) {
            let packet: NativeVRPacket?
            if let queued = pendingPacket {
                packet = queued
                pendingPacket = nil
            } else {
                packet = generation.videoPackets.pop()
            }
            guard isCurrent(request.serial) else { return }
            let sent = VANativeVRSendPacket(decoder, packet?.pointer)
            if sent < 0 {
                if !recoverVideo(sent, serial: request.serial, position: clock.mediaTime) { fail(sent, serial: request.serial) }
                return
            }
            var timing = VANativeVRVideoInfo()
            var status: Int32 = 0
            while let pixelBuffer = VANativeVRReceiveVideo(decoder, &timing, &status) {
                guard timing.pts.isFinite, timing.duration.isFinite else { continue }
                if firstFrame && alignToFirstKeyframe {
                    effectiveStart = prepareClockOnce(timing.pts)
                }
                let reachesTarget = timing.pts + timing.duration >= effectiveStart - 0.004
                if !reachesTarget {
                    if firstFrame {
                        firstFrame = false
                        let preview = NativeVRDecodedFrame(pixelBuffer: pixelBuffer, timing: timing,
                                                           serial: request.serial, isSeekPreview: true)
                        guard generation.enqueue(preview, reachesTarget: false) else { return }
                    } else {
                        skippedBeforeSeek = true
                    }
                    continue
                }
                if sentTargetFrame && clock.isRunning && generation.metrics().clockPrepared {
                    let clockNow = clock.mediaTime + condition.withLock { audioDelay }
                    if clockNow.isFinite {
                        let lag = clockNow - (timing.pts + timing.duration)
                        let action = syncPolicy.evaluate(lag: lag, canJumpToKeyframe: true)
                        if syncPolicy.skipNonReference != lastSkipNonRef {
                            lastSkipNonRef = syncPolicy.skipNonReference
                            VANativeVRSetSkipNonReference(decoder, lastSkipNonRef)
                        }
                        if action == .seekKeyframe {
                            let currentPTS = timing.pts
                            let jumped = generation.videoPackets.popSkippingToLatest { pkt in
                                pkt.isKeyframe && pkt.pts.isFinite
                                    && pkt.pts > currentPTS + 0.30
                                    && pkt.pts <= clockNow + 0.35
                            }
                            if let keyPacket = jumped.element {
                                generation.recordDroppedFrames(jumped.skipped + 1)
                                VANativeVRFlushDecoder(decoder, keyPacket.pts)
                                syncPolicy.reset()
                                lastSkipNonRef = false
                                pendingPacket = keyPacket
                                break
                            }
                        }
                    }
                } else if lastSkipNonRef {
                    lastSkipNonRef = false
                    syncPolicy.reset()
                    VANativeVRSetSkipNonReference(decoder, false)
                }
                let frame = NativeVRDecodedFrame(pixelBuffer: pixelBuffer, timing: timing,
                                                 serial: request.serial, isSeekPreview: !sentTargetFrame)
                firstFrame = false
                guard generation.enqueue(frame, reachesTarget: true) else { return }
                if !sentTargetFrame {
                    sentTargetFrame = true
                    condition.withLock {
                        if requested.serial == request.serial { triedVideoRecovery = false }
                    }
                }
            }
            if status < 0 {
                if !recoverVideo(status, serial: request.serial, position: clock.mediaTime) { fail(status, serial: request.serial) }
                return
            }
            if packet == nil && pendingPacket == nil {
                if !sentTargetFrame && (skippedBeforeSeek || (duration > 0 && effectiveStart > 0 && effectiveStart >= duration - 0.05)) {
                    generation.markVideoExhaustedAtSeek()
                }
                return
            }
        }
    }

    private func decodeAudio(_ decoder: OpaquePointer, generation: NativeVRGeneration, clock: NativeVRAudioClock) {
        let request = generation.request
        defer {
            generation.pcm.finish()
            clock.sourceChanged(serial: request.serial)
        }
        guard let effectiveStart = generation.waitForStartPosition() else { return }
        var invalidPackets = 0
        while isCurrent(request.serial) {
            let packet = generation.audioPackets.pop()
            guard isCurrent(request.serial) else { return }
            var status = VANativeVRSendPacket(decoder, packet?.pointer)
            while status >= 0 {
                var pts = 0.0
                var pcm: UnsafePointer<Float>?
                let count = VANativeVRReceiveAudio(decoder, &pcm, &pts)
                status = count
                guard count > 0, let pcm else { break }
                guard pts.isFinite else { continue }
                let sampleRate = 48_000.0
                let end = pts + Double(count) / sampleRate
                guard end > effectiveStart else { continue }
                let skip = Int(min(Double(count), max(0, ((effectiveStart - pts) * sampleRate).rounded(.up))))
                let samples = Int(count) - skip
                guard samples > 0 else { continue }
                let chunk = NativeVRPCM(data: Data(bytes: pcm.advanced(by: skip * 2), count: samples * 8),
                                         pts: pts + Double(skip) / sampleRate, samples: samples)
                guard generation.pcm.push(chunk, cost: samples, duration: Double(samples) / sampleRate) else { return }
                generation.recordAudioEnd(end)
                clock.sourceChanged(serial: request.serial)
            }
            if status < 0 {
                invalidPackets += 1
                guard VANativeVRAudioErrorIsInvalidData(status), invalidPackets <= 16 else {
                    fail(status, serial: request.serial)
                    return
                }
            } else {
                invalidPackets = 0
            }
            if packet == nil { return }
        }
    }
}

@MainActor
final class NativeVRPlayback: PlaybackEngine {
    struct Snapshot {
        let media: NativeVRMedia?
        let request: NativeVRRequest?
        let position: Double
        let bufferedPosition: Double
        let ready: Bool
        let hasVideoFrame: Bool
        let ended: Bool
        let subtitle: String
        let droppedFrames: Int
        let hdr: Bool
        let failure: Int32?
    }

    let worker: NativeVRWorker
    let clock: NativeVRAudioClock
    let viewport = DirectVRViewport()
    private var pollTask: Task<Void, Never>?
    private var paused = true
    private var rate: Float = 1
    private var clockRequest: UInt64?
    private var clockRate: Float = 0
    private var clockReady = false
    private var clockAllowsVideoPreroll = false
    private var audioDelay = 0.0
    private var subtitleDelay = 0.0
    private var pendingPosition: Double
    private var bufferGate = NativeVRBufferGate()

    init?(url: URL, position: Double, audioIndex: Int?, subtitleIndex: Int?, preciseStart: Bool = false) {
        pendingPosition = position
        let initial = NativeVRRequest(position: position, audioIndex: Int32(clamping: audioIndex ?? -1),
                                      subtitleIndex: Int32(clamping: subtitleIndex ?? -1), alignToKeyframe: !preciseStart)
        guard let worker = NativeVRWorker(request: initial),
              let clock = NativeVRAudioClock(onFailure: { [weak worker] code, serial in worker?.fail(code, serial: serial) }) else { return nil }
        self.worker = worker
        self.clock = clock
        worker.start(url: url, clock: clock)
    }

    deinit {
        pollTask?.cancel()
        worker.close()
        clock.close()
    }

    func startEvents(_ handler: @escaping @MainActor (Snapshot) -> Void) {
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let snapshot = self?.sample() else { return }
                handler(snapshot)
                do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
            }
        }
    }

    func setPaused(_ paused: Bool) {
        self.paused = paused
        if let clockRequest, paused || clockReady {
            clockRate = paused ? 0 : rate
            clock.play(rate: clockRate, serial: clockRequest, allowsVideoPreroll: clockAllowsVideoPreroll)
        }
    }

    func setRate(_ rate: Float) {
        self.rate = rate
        if let clockRequest, clockRate > 0 {
            clockRate = rate
            clock.play(rate: rate, serial: clockRequest, allowsVideoPreroll: clockAllowsVideoPreroll)
        }
    }
    func setVolume(_ value: Float) { clock.setVolume(value) }
    func setSpeechEnhancement(_ enabled: Bool) { clock.setSpeechEnhancement(enabled) }
    func setAudioDelay(_ delay: Double) {
        audioDelay = delay.isFinite ? delay : 0
        worker.setAudioDelay(audioDelay)
    }

    func setSubtitleDelay(_ delay: Double) {
        subtitleDelay = delay.isFinite ? delay : 0
        worker.setSubtitleDelay(subtitleDelay)
    }
    func constrainMemory() { worker.constrainMemory() }

    func setVideoEnabled(_ enabled: Bool) {
        let position = currentTime
        let changed = worker.change {
            guard $0.videoEnabled != enabled else { return }
            $0.position = position
            $0.videoEnabled = enabled
            $0.alignToKeyframe = false
        }
        if changed { prepareForPositionChange(to: position) }
    }

    func reopenVideoIfNeeded() {
        let position = currentTime
        let changed = worker.change(force: true) {
            $0.position = position
            $0.videoEnabled = true
            $0.reopenVideo = true
            $0.alignToKeyframe = false
        }
        if changed { prepareForPositionChange(to: position) }
    }

    private func prepareForPositionChange(to position: Double) {
        pendingPosition = position
        bufferGate = NativeVRBufferGate()
        clockReady = false
        if let clockRequest {
            clockRate = 0
            clock.play(rate: 0, serial: clockRequest)
            self.clockRequest = nil
        }
    }

    func seek(to position: Double, precise: Bool = false) {
        prepareForPositionChange(to: position)
        worker.change(force: true) {
            $0.position = position
            $0.alignToKeyframe = !precise
        }
    }

    func selectAudio(_ index: Int32) {
        let position = currentTime
        let changed = worker.change {
            guard $0.audioIndex != index else { return }
            $0.position = position
            $0.audioIndex = index
            $0.alignToKeyframe = false
        }
        if changed { prepareForPositionChange(to: position) }
    }

    func selectSubtitle(_ index: Int32?) {
        let position = currentTime
        let changed = worker.change {
            guard $0.subtitleIndex != (index ?? -1) else { return }
            $0.position = position
            $0.subtitleIndex = index ?? -1
            $0.alignToKeyframe = false
        }
        if changed { prepareForPositionChange(to: position) }
    }

    func close() {
        pollTask?.cancel()
        pollTask = nil
        worker.close()
        clock.close()
    }

    private var currentTime: Double {
        let time = clock.mediaTime
        return clockRequest != nil && time.isFinite ? max(0, time) : pendingPosition
    }

    private func sample() -> Snapshot {
        let (media, generation, failure) = worker.snapshot()
        guard let generation else {
            clockReady = false
            return Snapshot(media: media, request: nil, position: pendingPosition, bufferedPosition: pendingPosition,
                ready: false, hasVideoFrame: false, ended: false, subtitle: "", droppedFrames: 0, hdr: false, failure: failure)
        }
        let request = generation.request
        let progress = generation.metrics()
        let newRequest = clockRequest != request.serial
        if newRequest { bufferGate = NativeVRBufferGate() }
        let startPosition = progress.startPosition
        let head = newRequest || !progress.clockPrepared ? startPosition : currentTime
        let hasAudio = request.audioIndex >= 0
        let hasVideo = request.videoEnabled && !progress.videoExhaustedAtSeek
        // Let the leading stream advance if its packet queue is blocking demux from reaching the other stream.
        let videoLeading = hasVideo && progress.targetVideoReady && generation.videoPackets.isBackpressured
            && progress.audioEnd < head + 0.08
        let audioLeading = hasAudio && generation.audioPackets.isBackpressured && progress.audioEnd > head + 0.08
        let videoReady = !hasVideo || progress.targetVideoReady || audioLeading
        let audioReady = !hasAudio || videoLeading || progress.audioEnd >= startPosition + 0.08 || generation.pcm.isDrained
        bufferGate.update(hasAudio: hasAudio, videoLeading: videoLeading, audioDrained: generation.pcm.isDrained,
                          audioEnd: progress.audioEnd, head: head, rate: rate)
        let ready = bufferGate.ready(clockPrepared: progress.clockPrepared, videoReady: videoReady, audioReady: audioReady)
        clockReady = ready
        let nextRate = !paused && ready ? rate : 0
        if newRequest || clockRate != nextRate || clockAllowsVideoPreroll != videoLeading {
            clockRequest = request.serial
            clockRate = nextRate
            clockAllowsVideoPreroll = videoLeading
            clock.play(rate: nextRate, serial: request.serial, allowsVideoPreroll: videoLeading)
        }
        let videoEnd = progress.videoEnd + generation.videoPackets.bufferedDuration
        let audioEnd = progress.audioEnd + generation.audioPackets.bufferedDuration
        let buffered = hasAudio && hasVideo ? min(videoEnd, audioEnd) : hasVideo ? videoEnd : audioEnd
        let drained = (!hasVideo || generation.frames.isDrained) && (!hasAudio || generation.pcm.isDrained)
        let end = max(progress.videoEnd, progress.audioEnd)
        let videoEnded = !hasVideo || head + audioDelay >= progress.videoEnd - 0.018
        let audioEnded = !hasAudio || head >= progress.audioEnd - 0.018
        return Snapshot(media: media, request: request, position: head, bufferedPosition: max(head, buffered), ready: ready,
            hasVideoFrame: progress.firstVideo,
            ended: progress.clockPrepared && drained && videoEnded && audioEnded
                && (progress.videoExhaustedAtSeek || progress.firstVideo || end > startPosition),
            subtitle: generation.subtitle(at: head - subtitleDelay),
            droppedFrames: progress.droppedFrames, hdr: progress.hdr || media?.info.hdr == true, failure: failure)
    }
}

struct NativeVRVideoSyncPolicy {
    enum Action: Equatable {
        case present
        case seekKeyframe
    }

    private(set) var skipNonReference = false

    mutating func reset() {
        skipNonReference = false
    }

    mutating func evaluate(lag: Double, canJumpToKeyframe: Bool) -> Action {
        if skipNonReference {
            if lag < 0.06 { skipNonReference = false }
        } else if lag > 0.25 {
            skipNonReference = true
        }
        if canJumpToKeyframe && lag > 1.5 {
            return .seekKeyframe
        }
        return .present
    }
}

struct NativeVRBufferGate {
    private(set) var audioRebuffering = false
    private var didPreroll = false

    mutating func ready(clockPrepared: Bool, videoReady: Bool, audioReady: Bool) -> Bool {
        guard clockPrepared, didPreroll || videoReady, audioReady, !audioRebuffering else { return false }
        didPreroll = true
        return true
    }

    mutating func update(hasAudio: Bool, videoLeading: Bool, audioDrained: Bool, audioEnd: Double, head: Double, rate: Float) {
        let scale = Double(max(1, rate))
        if !hasAudio || videoLeading || audioDrained {
            audioRebuffering = false
        } else if audioRebuffering {
            audioRebuffering = audioEnd < head + 0.35 * scale
        } else {
            audioRebuffering = audioEnd < head + 0.03 * scale
        }
    }
}
