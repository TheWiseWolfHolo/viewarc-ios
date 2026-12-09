import AudioToolbox
import AVFoundation
import CoreMedia
import Foundation

final class NativeVRAudioClock: @unchecked Sendable {
    private struct Submitted {
        let buffer: CMSampleBuffer
        let start: Double
        let end: Double
    }

    private let queue = DispatchQueue(label: "ViewArc.NativeVR.AudioClock", qos: .userInteractive)
    private let renderer = AVSampleBufferAudioRenderer()
    private let synchronizer = AVSampleBufferRenderSynchronizer()
    private let format: CMAudioFormatDescription
    private var notification: NSObjectProtocol?
    private var source: NativeVRQueue<NativeVRPCM>?
    private var serial: UInt64 = 0
    private var runningRate: Float = 0
    private var requestedRate: Float = 0
    private var prerolled = false
    private var allowsVideoPreroll = false
    private var startTime = 0.0
    private var submitted: [Submitted] = []
    private var replay: [Submitted] = []
    private var isRequesting = false
    private var closed = false
    private var speechEnhancement = false
    private var speechEnvelope: Float = 0
    private let onFailure: @Sendable (Int32, UInt64) -> Void

    init?(onFailure: @escaping @Sendable (Int32, UInt64) -> Void) {
        self.onFailure = onFailure
        var stream = AudioStreamBasicDescription(mSampleRate: 48_000, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked, mBytesPerPacket: 8,
            mFramesPerPacket: 1, mBytesPerFrame: 8, mChannelsPerFrame: 2, mBitsPerChannel: 32, mReserved: 0)
        var descriptor: CMAudioFormatDescription?
        guard CMAudioFormatDescriptionCreate(allocator: kCFAllocatorDefault, asbd: &stream, layoutSize: 0,
            layout: nil, magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &descriptor) == noErr,
            let descriptor else { return nil }
        format = descriptor
        renderer.audioTimePitchAlgorithm = .lowQualityZeroLatency
        synchronizer.addRenderer(renderer)
        synchronizer.delaysRateChangeUntilHasSufficientMediaData = false
        notification = NotificationCenter.default.addObserver(forName: .AVSampleBufferAudioRendererWasFlushedAutomatically,
            object: renderer, queue: nil) { [weak self] notice in
            guard let self else { return }
            let flushTime = (notice.userInfo?[AVSampleBufferAudioRendererFlushTimeKey] as? NSValue)?.timeValue.seconds
            self.queue.async { self.recoverAutomaticallyFlushedAudio(at: flushTime) }
        }
    }

    var mediaTime: Double { synchronizer.currentTime().seconds }
    var isRunning: Bool { CMTimebaseGetRate(synchronizer.timebase) > 0 }

    func mediaTime(forHostTime target: CFTimeInterval, audioDelay: Double) -> Double {
        let hostTime = CMTime(seconds: target, preferredTimescale: 1_000_000_000)
        let mediaTime = CMSyncConvertTime(hostTime, from: CMClockGetHostTimeClock(), to: synchronizer.timebase).seconds
        return mediaTime + audioDelay
    }

    func prepare(serial: UInt64, position: Double, source: NativeVRQueue<NativeVRPCM>?,
                 onPrepared: @escaping @Sendable () -> Void) {
        queue.async {
            guard !self.closed else { return }
            self.serial = serial
            self.stopRequesting()
            self.synchronizer.setRate(0, time: CMTime(seconds: position, preferredTimescale: 48_000))
            self.runningRate = 0
            self.requestedRate = 0
            self.prerolled = false
            self.allowsVideoPreroll = false
            self.renderer.flush()
            self.submitted.removeAll()
            self.replay.removeAll()
            self.speechEnvelope = 0
            self.startTime = position
            self.source = source
            onPrepared()
            self.arm()
        }
    }

    func sourceChanged(serial: UInt64) {
        queue.async {
            guard serial == self.serial, !self.closed, let source = self.source, !self.isRequesting else { return }
            let ahead = (self.submitted.last?.end ?? self.startTime) - self.mediaTime
            let scale = Double(max(1, self.requestedRate))
            // Re-arm in batches while the renderer has enough audio to cover the wait.
            if self.runningRate == 0 || source.isFinished || ahead < 0.12 * scale || source.bufferedDuration >= 0.10 {
                self.arm()
            }
        }
    }

    func play(rate: Float, serial: UInt64, allowsVideoPreroll: Bool = false) {
        queue.async {
            guard serial == self.serial, !self.closed else { return }
            self.requestedRate = rate
            self.allowsVideoPreroll = allowsVideoPreroll
            self.updateRate()
        }
    }

    func setVolume(_ volume: Float) {
        queue.async { if !self.closed { self.renderer.volume = volume } }
    }

    func setSpeechEnhancement(_ enabled: Bool) {
        queue.async {
            if self.speechEnhancement != enabled {
                self.speechEnhancement = enabled
                self.speechEnvelope = 0
            }
        }
    }

    func close() {
        queue.async {
            guard !self.closed else { return }
            self.closed = true
            self.stopRequesting()
            self.synchronizer.rate = 0
            self.renderer.flush()
            self.source = nil
            self.submitted.removeAll()
            self.replay.removeAll()
            if let notification = self.notification { NotificationCenter.default.removeObserver(notification) }
            self.notification = nil
        }
    }

    private func arm() {
        guard !isRequesting, source != nil else { return }
        isRequesting = true
        renderer.requestMediaDataWhenReady(on: queue) { [weak self] in self?.fill() }
    }

    private func stopRequesting() {
        guard isRequesting else { return }
        isRequesting = false
        renderer.stopRequestingMediaData()
    }

    private func fill() {
        guard let source, !closed, isRequesting else { return }
        while renderer.isReadyForMoreMediaData {
            if !replay.isEmpty {
                let retained = replay.removeFirst()
                renderer.enqueue(retained.buffer)
                continue
            }
            guard let pcm = source.pop(wait: false) else { stopRequesting(); break }
            guard let buffer = sampleBuffer(pcm) else {
                stopRequesting()
                onFailure(-1, serial)
                return
            }
            renderer.enqueue(buffer)
            let now = mediaTime
            submitted.removeAll { $0.end < now - 0.35 }
            submitted.append(Submitted(buffer: buffer, start: pcm.pts, end: pcm.pts + Double(pcm.samples) / 48_000))
        }
        if renderer.status == .failed { onFailure(Int32(clamping: (renderer.error as NSError?)?.code ?? -1), serial) }
        updateRate()
    }

    private func updateRate() {
        let buffered: Double
        if let first = submitted.first, let last = submitted.last {
            buffered = max(0, last.end - max(startTime, first.start))
        } else {
            buffered = 0
        }
        let ready = prerolled || allowsVideoPreroll || source == nil || buffered >= 0.25
            || !renderer.isReadyForMoreMediaData || source?.isDrained == true
        let next = ready ? requestedRate : 0
        if next != runningRate {
            if next > 0 {
                prerolled = true
                let algorithm: AVAudioTimePitchAlgorithm = abs(next - 1) < 0.001 ? .lowQualityZeroLatency : .timeDomain
                if renderer.audioTimePitchAlgorithm != algorithm {
                    if synchronizer.rate != 0 { synchronizer.rate = 0 }
                    renderer.audioTimePitchAlgorithm = algorithm
                }
            }
            runningRate = next
            synchronizer.rate = next
        }
    }

    private func recoverAutomaticallyFlushedAudio(at flushTime: Double?) {
        guard !closed, source != nil else { return }
        let time = flushTime.flatMap { $0.isFinite ? $0 : nil } ?? mediaTime
        guard time.isFinite else { return }
        stopRequesting()
        renderer.flush()
        replay = submitted.compactMap { item in
            guard item.end > time else { return nil }
            guard item.start < time else { return item }
            let samples = CMSampleBufferGetNumSamples(item.buffer)
            let skip = Int(min(Double(samples), max(0, ((time - item.start) * 48_000).rounded(.up))))
            let count = samples - skip
            guard count > 0 else { return nil }
            var tail: CMSampleBuffer?
            guard CMSampleBufferCopySampleBufferForRange(allocator: kCFAllocatorDefault, sampleBuffer: item.buffer,
                sampleRange: CFRange(location: skip, length: count), sampleBufferOut: &tail) == noErr, let tail else { return nil }
            return Submitted(buffer: tail, start: item.start + Double(skip) / 48_000, end: item.end)
        }
        arm()
    }

    func sampleBuffer(_ pcm: NativeVRPCM) -> CMSampleBuffer? {
        guard !pcm.data.isEmpty else { return nil }
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil,
            blockLength: pcm.data.count, blockAllocator: kCFAllocatorDefault, customBlockSource: nil,
            offsetToData: 0, dataLength: pcm.data.count, flags: kCMBlockBufferAssureMemoryNowFlag,
            blockBufferOut: &block) == noErr, let block else { return nil }
        let source = speechEnhancement ? compress(pcm.data) : pcm.data
        let copied: OSStatus? = source.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress else { return nil }
            return CMBlockBufferReplaceDataBytes(with: base, blockBuffer: block, offsetIntoDestination: 0, dataLength: bytes.count)
        }
        guard copied == noErr else { return nil }
        var sample: CMSampleBuffer?
        guard CMAudioSampleBufferCreateReadyWithPacketDescriptions(allocator: kCFAllocatorDefault, dataBuffer: block,
            formatDescription: format, sampleCount: pcm.samples, presentationTimeStamp: CMTime(seconds: pcm.pts, preferredTimescale: 48_000),
            packetDescriptions: nil, sampleBufferOut: &sample) == noErr else { return nil }
        return sample
    }

    func compress(_ data: Data) -> Data {
        var samples = [Float](repeating: 0, count: data.count / MemoryLayout<Float>.stride)
        _ = samples.withUnsafeMutableBytes { data.copyBytes(to: $0) }
        for index in stride(from: 0, to: samples.count - 1, by: 2) {
            let level = max(abs(samples[index]), abs(samples[index + 1]))
            speechEnvelope += (level - speechEnvelope) * (level > speechEnvelope ? 0.008 : 0.0005)
            let aboveKnee = max(0, speechEnvelope - 0.18)
            let reduction = aboveKnee < 0.16 ? aboveKnee * aboveKnee * 2.0833333 : (aboveKnee - 0.08) * 0.6666667
            let gain = 1.35 * (1 - reduction / max(0.18, speechEnvelope))
            samples[index] = min(1, max(-1, samples[index] * gain))
            samples[index + 1] = min(1, max(-1, samples[index + 1] * gain))
        }
        return samples.withUnsafeBytes { Data($0) }
    }
}
