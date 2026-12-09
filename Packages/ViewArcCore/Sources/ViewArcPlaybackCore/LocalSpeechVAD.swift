import Foundation

public struct LocalSpeechSegment: Sendable {
    public let pcm: Data
    public let startTime: Double
    public let endTime: Double

    public var wav: Data {
        var result = Data()
        result.reserveCapacity(44 + pcm.count)
        result.append(contentsOf: "RIFF".utf8)
        result.appendLE(UInt32(pcm.count + 36))
        result.append(contentsOf: "WAVEfmt ".utf8)
        result.appendLE(UInt32(16))
        result.appendLE(UInt16(1))
        result.appendLE(UInt16(1))
        result.appendLE(UInt32(16_000))
        result.appendLE(UInt32(32_000))
        result.appendLE(UInt16(2))
        result.appendLE(UInt16(16))
        result.append(contentsOf: "data".utf8)
        result.appendLE(UInt32(pcm.count))
        result.append(pcm)
        return result
    }
}

private extension Data {
    mutating func appendLE<T: FixedWidthInteger>(_ value: T) {
        var encoded = value.littleEndian
        Swift.withUnsafeBytes(of: &encoded) { append(contentsOf: $0) }
    }
}

struct TranslationPCMFrame: Sendable {
    static let sampleRate = 16_000
    static let bytesPerSecond = 32_000
    static let samples = 320
    static let byteCount = samples * 2
    let data: Data
    let start: Double

    var end: Double { start + Double(data.count / 2) / Double(Self.sampleRate) }
}

struct TranslationPCMFramer: Sendable {
    // Only an incomplete frame is held between calls.
    private var tail = Data()
    private var nextTime: Double?

    mutating func append(_ data: Data, at position: Double) -> (discontinuous: Bool, priorTail: TranslationPCMFrame?, frames: [TranslationPCMFrame]) {
        guard position.isFinite, position >= 0, data.count >= 2 else { return (false, nil, []) }
        let evenCount = data.count & ~1
        let rate = Double(TranslationPCMFrame.bytesPerSecond)
        let expected = nextTime.map { $0 + Double(tail.count) / rate }
        let discontinuous = expected.map { abs(position - $0) > 0.001 } ?? false
        let priorTail: TranslationPCMFrame?
        if discontinuous, let nextTime, !tail.isEmpty {
            priorTail = TranslationPCMFrame(data: tail, start: nextTime)
        } else {
            priorTail = nil
        }
        if nextTime == nil || discontinuous {
            tail.removeAll(keepingCapacity: true)
            nextTime = position
        }
        guard var time = nextTime else { return (false, nil, []) }
        let size = TranslationPCMFrame.byteCount
        var cursor = data.startIndex
        let end = cursor + evenCount
        var frames: [TranslationPCMFrame] = []
        frames.reserveCapacity((tail.count + evenCount) / size)
        if !tail.isEmpty {
            let tailEnd = cursor + min(size - tail.count, evenCount)
            tail.append(data[cursor..<tailEnd])
            cursor = tailEnd
            if tail.count == size {
                frames.append(TranslationPCMFrame(data: tail, start: time))
                time = positionAfter(start: time, bytes: size)
                tail = Data()
            }
        }
        while end - cursor >= size {
            let frameEnd = cursor + size
            frames.append(TranslationPCMFrame(data: data.subdata(in: cursor..<frameEnd), start: time))
            time = positionAfter(start: time, bytes: size)
            cursor = frameEnd
        }
        if cursor < end { tail.append(data[cursor..<end]) }
        nextTime = time
        return (discontinuous, priorTail, frames)
    }

    mutating func finish() -> TranslationPCMFrame? {
        defer { self = TranslationPCMFramer() }
        guard let nextTime, !tail.isEmpty else { return nil }
        return TranslationPCMFrame(data: tail, start: nextTime)
    }

    private func positionAfter(start: Double, bytes: Int) -> Double {
        start + Double(bytes) / Double(TranslationPCMFrame.bytesPerSecond)
    }
}

struct TranslationFrameAnalysis: Sendable {
    let energy: Double
    let isSpeech: Bool
}

struct TranslationSpeechDetector: Sendable {
    private var noiseFloor = -59.0
    private var minimumEnergy = Double.infinity
    private var minimumSamples = 0
    private var lowBand = 0.0
    private var speechBand = 0.0
    private var priorSample = 0.0
    private static let lowerSmoothing = 1 - exp(-2 * Double.pi * 120 / 16_000)
    private static let upperSmoothing = 1 - exp(-2 * Double.pi * 3_850 / 16_000)

    mutating func analyze(_ frame: TranslationPCMFrame) -> TranslationFrameAnalysis {
        let count = frame.data.count / 2
        guard count > 0 else { return TranslationFrameAnalysis(energy: -100, isSpeech: false) }
        var sumSquares: Int64 = 0
        var speechPower = 0.0
        var crossingCount = 0
        let fullScale = 32_768.0
        frame.data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            for index in stride(from: 0, to: count * 2, by: 2) {
                let pcm = Int64(Int16(littleEndian: raw.loadUnaligned(fromByteOffset: index, as: Int16.self)))
                sumSquares += pcm * pcm
                let sample = Double(pcm) / fullScale
                if (sample > 0) != (priorSample > 0) { crossingCount += 1 }
                priorSample = sample
                lowBand += Self.lowerSmoothing * (sample - lowBand)
                let high = sample - lowBand
                speechBand += Self.upperSmoothing * (high - speechBand)
                speechPower += speechBand * speechBand
            }
        }
        let power = Double(sumSquares) / (fullScale * fullScale)
        let energy = 10 * log10(max(1e-10, power / Double(count)))
        let spectralRatio = speechPower / max(power, 1e-10)
        let zeroCrossing = Double(crossingCount) / Double(count)
        minimumEnergy = min(minimumEnergy, energy)
        minimumSamples += count
        if minimumSamples >= TranslationPCMFrame.sampleRate {
            let change = max(-3, min(1.5, (minimumEnergy - noiseFloor) * 0.15))
            noiseFloor = max(-75, min(-29, noiseFloor + change))
            minimumEnergy = .infinity
            minimumSamples = 0
        }
        let speech = energy > max(-56, noiseFloor + 7) &&
            spectralRatio >= 0.20 && (0.006...0.43).contains(zeroCrossing)
        if !speech {
            let weight = energy < noiseFloor ? 0.10 : 0.017
            noiseFloor = max(-75, min(-29, noiseFloor + (energy - noiseFloor) * weight))
        }
        return TranslationFrameAnalysis(energy: energy, isSpeech: speech)
    }
}

public struct LocalSpeechVAD: Sendable {
    private struct ClassifiedFrame: Sendable {
        let pcm: TranslationPCMFrame
        let energy: Double
        let isSpeech: Bool
    }

    private let skipSilence: Bool
    private var framer = TranslationPCMFramer()
    private var detector = TranslationSpeechDetector()
    private var lead: ArraySlice<ClassifiedFrame> = []
    private var utterance: ArraySlice<ClassifiedFrame> = []
    private var consecutiveSpeech = 0
    private var silentTail = 0
    private var shortFirst: Bool

    public init(skipSilence: Bool = true, shortFirst: Bool = false) {
        self.skipSilence = skipSilence
        self.shortFirst = shortFirst
    }

    public mutating func append(pcm data: Data, startTime: Double) -> [LocalSpeechSegment] {
        let (discontinuous, priorTail, frames) = framer.append(data, at: startTime)
        var result: [LocalSpeechSegment] = []
        if discontinuous {
            if let priorTail, let phrase = feed(priorTail) { result.append(phrase) }
            if let phrase = finishUtterance() { result.append(phrase) }
            detector = TranslationSpeechDetector()
        }
        for frame in frames {
            if let phrase = feed(frame) { result.append(phrase) }
        }
        return result
    }

    public mutating func finish() -> [LocalSpeechSegment] {
        let tail = framer.finish()
        var result: [LocalSpeechSegment] = []
        if let tail, let speech = feed(tail) { result.append(speech) }
        if let speech = finishUtterance() { result.append(speech) }
        return result
    }

    private mutating func feed(_ pcm: TranslationPCMFrame) -> LocalSpeechSegment? {
        let analysis = detector.analyze(pcm)
        let frame = ClassifiedFrame(pcm: pcm, energy: analysis.energy, isSpeech: !skipSilence || analysis.isSpeech)
        if utterance.isEmpty {
            lead.append(frame)
            if lead.count > 13 { lead.discardPrefix(1) }
            consecutiveSpeech = frame.isSpeech ? consecutiveSpeech + 1 : 0
            guard consecutiveSpeech >= 3 else { return nil }
            utterance = lead
            lead.removeAll(keepingCapacity: true)
            silentTail = 0
            return nil
        }

        utterance.append(frame)
        silentTail = frame.isSpeech ? 0 : silentTail + 1
        if silentTail >= 20 {
            let precedingSilence = Array(utterance.suffix(10))[...]
            let segment = finishUtterance()
            lead = precedingSilence
            return segment
        }

        let limit = shortFirst ? 150 : 325
        guard utterance.count >= limit else { return nil }
        let candidateStart = utterance.startIndex + limit - (shortFirst ? 24 : 45)
        let candidateEnd = utterance.startIndex + limit - 4
        let split = (candidateStart..<candidateEnd).min {
            utterance[$0].energy < utterance[$1].energy
        }.map { $0 + 1 - utterance.startIndex } ?? limit
        let segment = Self.segment(utterance.prefix(split))
        utterance.discardPrefix(split)
        silentTail = min(silentTail, utterance.count)
        shortFirst = false
        return segment
    }

    private mutating func finishUtterance() -> LocalSpeechSegment? {
        let keep = max(0, utterance.count - max(silentTail - 10, 0))
        let segment = Self.segment(utterance.prefix(keep))
        if segment != nil { shortFirst = false }
        utterance.removeAll(keepingCapacity: true)
        lead.removeAll(keepingCapacity: true)
        consecutiveSpeech = 0
        silentTail = 0
        return segment
    }

    private static func segment(_ frames: ArraySlice<ClassifiedFrame>) -> LocalSpeechSegment? {
        guard frames.lazy.filter(\.isSpeech).prefix(3).count == 3,
              let first = frames.first, let last = frames.last else { return nil }
        var pcm = Data()
        pcm.reserveCapacity(frames.count * TranslationPCMFrame.byteCount)
        for frame in frames { pcm.append(frame.pcm.data) }
        return LocalSpeechSegment(pcm: pcm, startTime: first.pcm.start, endTime: last.pcm.end)
    }
}

private extension ArraySlice {
    mutating func discardPrefix(_ count: Int) {
        self = dropFirst(count)
        if startIndex >= self.count { self = Array(self)[...] }
    }
}

struct LiveTranslationSpeechGate: Sendable {
    enum Packet: Sendable {
        case audio(Data, startTime: Double)
        case boundary

        var byteCount: Int {
            if case .audio(let data, _) = self { return data.count }
            return 0
        }
    }

    private let skipSilence: Bool
    private var framer = TranslationPCMFramer()
    private var detector = TranslationSpeechDetector()
    private var leadingFrames: ArraySlice<TranslationPCMFrame> = []
    private var packet = Data()
    private var packetStart: Double?
    private var inSpeech = false
    private var speechCount = 0
    private var silentCount = 0

    init(skipSilence: Bool) { self.skipSilence = skipSilence }

    mutating func append(_ data: Data, at position: Double) -> [Packet] {
        let input = framer.append(data, at: position)
        var output: [Packet] = []
        if input.discontinuous {
            if let tail = input.priorTail { feed(tail, into: &output) }
            if inSpeech { endSpeech(into: &output) }
            leadingFrames.removeAll(keepingCapacity: true)
            speechCount = 0
            detector = TranslationSpeechDetector()
        }
        for frame in input.frames { feed(frame, into: &output) }
        return output
    }

    mutating func finish() -> [Packet] {
        var output: [Packet] = []
        if let tail = framer.finish() { feed(tail, into: &output) }
        if inSpeech { endSpeech(into: &output) }
        return output
    }

    private mutating func feed(_ frame: TranslationPCMFrame, into output: inout [Packet]) {
        let speech = !skipSilence || detector.analyze(frame).isSpeech
        if !inSpeech {
            leadingFrames.append(frame)
            if leadingFrames.count > 13 { leadingFrames.discardPrefix(1) }
            speechCount = speech ? speechCount + 1 : 0
            guard speechCount >= (skipSilence ? 3 : 1) else { return }
            inSpeech = true
            for preceding in leadingFrames { send(preceding, into: &output) }
            leadingFrames.removeAll(keepingCapacity: true)
            return
        }
        if speech {
            silentCount = 0
            send(frame, into: &output)
        } else {
            silentCount += 1
            if silentCount <= 10 { send(frame, into: &output) }
            if silentCount == 11 { flush(into: &output) }
            if silentCount >= 25 { endSpeech(into: &output) }
        }
    }

    private mutating func send(_ frame: TranslationPCMFrame, into output: inout [Packet]) {
        if packetStart == nil { packetStart = frame.start }
        packet.append(frame.data)
        if packet.count >= TranslationPCMFrame.byteCount * 5 { flush(into: &output) }
    }

    private mutating func flush(into output: inout [Packet]) {
        guard let packetStart, !packet.isEmpty else { return }
        output.append(.audio(packet, startTime: packetStart))
        packet = Data()
        self.packetStart = nil
    }

    private mutating func endSpeech(into output: inout [Packet]) {
        flush(into: &output)
        output.append(.boundary)
        inSpeech = false
        speechCount = 0
        silentCount = 0
    }
}
