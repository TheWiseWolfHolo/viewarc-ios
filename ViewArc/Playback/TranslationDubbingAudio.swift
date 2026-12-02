import AVFoundation
import Foundation

// AVAudioEngine and all scheduling state are confined to audioQueue.
final class TranslationDubbingAudio: @unchecked Sendable {
    enum Event: Sendable { case started, drained, unavailable }
    private enum Failure: Error { case format }

    private struct Chunk {
        let pcm: Data
        let time: Double
        var frames: Int { pcm.count / 2 }
        var end: Double { time + Double(frames) / 24_000 }
    }

    private let audioQueue = DispatchQueue(label: "app.viewarc.translation-audio", qos: .userInitiated)
    private let onEvent: @Sendable (UInt64, Event) -> Void
    private var engine: AVAudioEngine?
    private var node: AVAudioPlayerNode?
    private var format: AVAudioFormat?
    private var activeSession: UInt64?
    private var outputGeneration: UInt64 = 0
    private var pending: [Chunk] = []
    private var scheduledCount = 0
    private var scheduledThrough = 0.0
    private var position = 0.0
    private var allowed = false

    init(onEvent: @escaping @Sendable (UInt64, Event) -> Void) { self.onEvent = onEvent }

    func update(session: UInt64, position: Double, allowed: Bool) {
        audioQueue.async {
            if self.activeSession != session {
                self.resetOutput()
                self.activeSession = session
            }
            self.position = position
            if self.allowed && !allowed { self.resetOutput() }
            self.allowed = allowed
            self.deliver()
        }
    }

    func enqueue(_ pcm: Data, at position: Double, session: UInt64) {
        audioQueue.async {
            guard session == self.activeSession, self.allowed, pcm.count >= 2, pcm.count <= 96_000,
                  pcm.count.isMultiple(of: 2), position.isFinite else { return }
            let chunk = Chunk(pcm: pcm, time: position)
            guard chunk.end > self.position, position <= self.position + 6, self.pending.count < 60 else { return }
            self.pending.append(chunk)
            self.deliver()
        }
    }

    func stop() {
        audioQueue.async {
            self.resetOutput()
            self.activeSession = nil
            self.allowed = false
        }
    }

    private func resetOutput() {
        outputGeneration &+= 1
        pending.removeAll()
        scheduledCount = 0
        scheduledThrough = 0
        node?.stop()
        engine?.stop()
        engine = nil
        node = nil
        format = nil
    }

    private func deliver() {
        guard let session = activeSession, allowed, position.isFinite else { return }
        while let next = pending.first, next.time <= position + 0.08 {
            pending.removeFirst()
            let start = max(position, scheduledThrough, next.time)
            guard next.end > start else { continue }
            if engine == nil {
                do { try configureOutput() }
                catch {
                    resetOutput()
                    allowed = false
                    onEvent(session, .unavailable)
                    return
                }
            }
            guard let format, let node else { return }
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
            scheduledThrough = next.end
            scheduledCount += 1
            node.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
                self?.audioQueue.async { [weak self] in
                    guard let self, self.outputGeneration == generation, self.activeSession == session else { return }
                    self.scheduledCount -= 1
                    if self.scheduledCount == 0 { self.onEvent(session, .drained) }
                }
            }
            if !node.isPlaying { node.play() }
            if scheduledCount == 1 { onEvent(session, .started) }
        }
    }

    private func configureOutput() throws {
        guard let format = AVAudioFormat(standardFormatWithSampleRate: 24_000, channels: 1) else {
            throw Failure.format
        }
        let engine = AVAudioEngine()
        let node = AVAudioPlayerNode()
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: format)
        engine.prepare()
        try engine.start()
        self.engine = engine
        self.node = node
        self.format = format
    }
}
