import AVFoundation
import Foundation

// AVAudioEngine and all scheduling state are confined to audioQueue.
final class TranslationDubbingAudio: @unchecked Sendable {
    enum Event: Sendable { case started, drained, unavailable }

    private let audioQueue = DispatchQueue(label: "app.viewarc.translation-audio", qos: .userInitiated)
    private let onEvent: @Sendable (Event) -> Void
    private var engine: AVAudioEngine?
    private var node: AVAudioPlayerNode?
    private var format: AVAudioFormat?
    private var timeline = TranslationDubbingQueue()
    private var scheduledCount = 0
    private var scheduledThrough = 0.0
    private var outputGeneration: UInt64 = 0
    private var position = 0.0
    private var volume: Float = 1
    private var stopped = false
    private var engineObserver: (any NSObjectProtocol)?

    init(onEvent: @escaping @Sendable (Event) -> Void) {
        self.onEvent = onEvent
    }

    deinit {
        if let engineObserver { NotificationCenter.default.removeObserver(engineObserver) }
    }

    func update(position: Double, volume: Float) {
        audioQueue.async {
            guard !self.stopped else { return }
            self.position = position
            if self.volume != volume {
                self.volume = volume
                self.node?.volume = volume
            }
            self.deliver()
        }
    }

    func enqueue(_ pcm: Data, at position: Double) {
        audioQueue.async {
            guard !self.stopped else { return }
            self.timeline.enqueue(pcm, at: position, playhead: self.position)
            self.deliver()
        }
    }

    func setInterrupted(_ interrupted: Bool) {
        audioQueue.async {
            guard !self.stopped, interrupted != self.timeline.interrupted else { return }
            self.timeline.interrupted = interrupted
            if interrupted { self.resetOutput() }
            else { self.deliver() }
        }
    }

    func stop() {
        audioQueue.async { self.stopOutput() }
    }

    private func stopOutput() {
        guard !stopped else { return }
        stopped = true
        timeline.clear()
        resetOutput()
    }

    private func resetOutput() {
        outputGeneration &+= 1
        if let engineObserver { NotificationCenter.default.removeObserver(engineObserver) }
        engineObserver = nil
        let hadAudio = scheduledCount > 0
        scheduledCount = 0
        scheduledThrough = 0
        node?.stop()
        engine?.stop()
        engine = nil
        node = nil
        format = nil
        if hadAudio { onEvent(.drained) }
    }

    private func deliver() {
        guard !timeline.interrupted, position.isFinite else { return }
        if engine?.isRunning == false { resetOutput() }
        while let next = timeline.takeReady(at: position, scheduledThrough: scheduledThrough) {
            let start = max(position, scheduledThrough, next.time)
            guard next.end > start else { continue }
            if engine == nil, !configureOutput() {
                stopOutput()
                onEvent(.unavailable)
                return
            }
            guard let format, let node, let engine, engine.isRunning else {
                resetOutput()
                return
            }
            let skipped = min(next.frames, Int((max(0, start - next.time) * 24_000).rounded(.down)))
            let frames = next.frames - skipped
            guard frames > 0, let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)),
                  let data = buffer.floatChannelData?[0] else { continue }
            buffer.frameLength = AVAudioFrameCount(frames)
            next.pcm.withUnsafeBytes { source in
                for index in 0..<frames {
                    let bits = source.loadUnaligned(fromByteOffset: (skipped + index) * 2, as: UInt16.self)
                    data[index] = Float(Int16(bitPattern: UInt16(littleEndian: bits))) / 32_768
                }
            }
            let generation = outputGeneration
            let scheduled = VAScheduleDubbingAudio(engine, node, buffer) { [weak self] in
                self?.audioQueue.async { [weak self] in
                    guard let self, !self.stopped, self.outputGeneration == generation else { return }
                    self.scheduledCount -= 1
                    if self.scheduledCount == 0 { self.onEvent(.drained) }
                }
            }
            guard scheduled else { resetOutput(); return }
            scheduledThrough = next.end
            scheduledCount += 1
            if scheduledCount == 1 { onEvent(.started) }
        }
    }

    private func configureOutput() -> Bool {
        guard let format = AVAudioFormat(standardFormatWithSampleRate: 24_000, channels: 1) else {
            return false
        }
        let engine = AVAudioEngine()
        let node = AVAudioPlayerNode()
        node.volume = volume
        let generation = outputGeneration
        let observer = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil) { [weak self] _ in
            self?.audioQueue.async { [weak self] in
                guard let self, !self.stopped, self.outputGeneration == generation else { return }
                self.resetOutput()
            }
        }
        guard VAStartDubbingOutput(engine, node, format) else {
            NotificationCenter.default.removeObserver(observer)
            return false
        }
        engineObserver = observer
        self.engine = engine
        self.node = node
        self.format = format
        return true
    }
}

struct TranslationDubbingQueue {
    struct Chunk {
        let pcm: Data
        let time: Double
        var frames: Int { pcm.count / 2 }
        var end: Double { time + Double(frames) / 24_000 }
    }

    private var pending: [Chunk] = []
    var interrupted = false

    mutating func enqueue(_ pcm: Data, at time: Double, playhead: Double) {
        guard pcm.count >= 2, pcm.count.isMultiple(of: 2), time.isFinite,
              time <= playhead + 6, pending.count < 60 else { return }
        let chunk = Chunk(pcm: pcm, time: time)
        guard chunk.end > playhead else { return }
        let index = pending.firstIndex { $0.time > time } ?? pending.endIndex
        pending.insert(chunk, at: index)
    }

    mutating func takeReady(at position: Double, scheduledThrough: Double) -> Chunk? {
        guard !interrupted, let next = pending.first else { return nil }
        let delay = scheduledThrough - next.time
        let time = delay > 0 && delay <= 0.25 ? scheduledThrough : next.time
        guard time <= position + 0.08 else { return nil }
        pending.removeFirst()
        return Chunk(pcm: next.pcm, time: time)
    }

    mutating func clear() { pending.removeAll() }
}
