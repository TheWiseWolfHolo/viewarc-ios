import Foundation

struct AudioLookaheadChunk: Sendable {
    let pcm: Data
    let startPTS: Double
    let duration: Double
    let generation: UInt64
}

final class AudioLookaheadExtractor: @unchecked Sendable {
    enum Failure: LocalizedError {
        case decoder(Int32)

        var errorDescription: String? {
            switch self {
            case let .decoder(code): "无法从原片缓冲提取所选音轨（\(code)）。"
            }
        }
    }

    private static let rate = 16_000.0
    private static let samplesPerChunk = 1_600

    private final class Window: @unchecked Sendable {
        private let condition = NSCondition()
        private let lookahead: Double
        private var position: Double
        private var stopped = false

        init(position: Double, lookahead: Double) {
            self.position = position
            self.lookahead = lookahead.isFinite ? min(30, max(0.1, lookahead)) : 12
        }

        var isStopped: Bool {
            condition.lock()
            defer { condition.unlock() }
            return stopped
        }

        var playbackTime: Double {
            condition.lock()
            defer { condition.unlock() }
            return position
        }

        func update(_ position: Double) {
            guard position.isFinite else { return }
            condition.lock()
            self.position = max(0, position)
            condition.broadcast()
            condition.unlock()
        }

        @discardableResult
        func stop() -> Bool {
            condition.lock()
            defer { condition.unlock() }
            guard !stopped else { return false }
            stopped = true
            condition.broadcast()
            return true
        }

        func permittedSamples(after time: Double, wait: Bool) throws -> Int {
            condition.lock()
            defer { condition.unlock() }
            while !stopped {
                let seconds = min(1, max(0, position + lookahead - time))
                let samples = Int((seconds * AudioLookaheadExtractor.rate).rounded(.down))
                if samples > 0 || !wait { return samples }
                condition.wait()
            }
            throw CancellationError()
        }
    }

    // FFmpeg invokes these callbacks only while the serial worker is inside an open, read or close call.
    private final class CacheIO: @unchecked Sendable {
        let reader: RelayByteCache.Reader
        let window: Window
        var lastFailure: (any Error)?

        init(reader: RelayByteCache.Reader, window: Window) {
            self.reader = reader
            self.window = window
        }

        func read(offset: Int64, bytes: UnsafeMutablePointer<UInt8>, length: Int32) -> Int32 {
            do {
                let data = try reader.readCachedBytes(offset: offset, length: Int(length), waitUntilAvailable: true)
                _ = data.copyBytes(to: UnsafeMutableBufferPointer(start: bytes, count: Int(length)))
                return Int32(data.count)
            } catch is CancellationError {
                return -1
            } catch {
                lastFailure = error
                return -2
            }
        }
    }

    private final class Decoder: @unchecked Sendable {
        let handle: OpaquePointer
        private let io: CacheIO

        init(handle: OpaquePointer, io: CacheIO) {
            self.handle = handle
            self.io = io
        }

        deinit { withExtendedLifetime(io) { VAAudioLookaheadClose(handle) } }
    }

    private struct BufferedAudio {
        let bytes: Data
        let start: Double
        var consumedSamples = 0

        var remainingSamples: Int { bytes.count / 2 - consumedSamples }
        var position: Double { start + Double(consumedSamples) / AudioLookaheadExtractor.rate }
    }

    private let worker = DispatchQueue(label: "app.viewarc.audio-lookahead", qos: .utility)
    private let io: CacheIO
    private let streamIndex: Int32
    private let generation: UInt64
    private var decoder: Decoder?
    private var pending: BufferedAudio?
    private var ended = false
    private var nextDecodeTime: Double
    private var restartTime: Double

    init(cache: RelayByteCache, audioStreamIndex: Int?, startTime: Double, generation: UInt64, lookaheadSeconds: Double) {
        let position = startTime.isFinite ? max(0, startTime) : 0
        io = CacheIO(reader: cache.makeReader(), window: Window(position: position, lookahead: lookaheadSeconds))
        streamIndex = audioStreamIndex.map { $0 >= 0 ? Int32(exactly: $0) ?? .max : .max } ?? -1
        restartTime = position
        self.generation = generation
        nextDecodeTime = position
    }

    deinit {
        io.window.stop()
        io.reader.close()
        if let decoder { worker.async { withExtendedLifetime(decoder) {} } }
    }

    func updatePlaybackTime(_ seconds: Double, playing: Bool) {
        io.window.update(seconds)
        io.reader.setPlaybackActive(playing)
    }

    func close() {
        guard io.window.stop() else { return }
        io.reader.close()
        worker.async { [self] in
            pending = nil
            decoder = nil
        }
    }

    func next() async throws -> AudioLookaheadChunk? {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                worker.async { [self] in
                    do {
                        continuation.resume(returning: try readChunk())
                    } catch RelayByteCache.Failure.awaitingBytes {
                        pending = nil
                        decoder = nil
                        restartTime = max(restartTime, io.window.playbackTime)
                        nextDecodeTime = restartTime
                        continuation.resume(throwing: RelayByteCache.Failure.awaitingBytes)
                    } catch {
                        pending = nil
                        decoder = nil
                        ended = true
                        io.reader.close()
                        continuation.resume(throwing: error)
                    }
                }
            }
        } onCancel: {
            close()
        }
    }

    private func openDecoder() throws -> Decoder {
        io.lastFailure = nil
        var code: Int32 = 0
        let handle = VAAudioLookaheadOpen(Unmanaged.passUnretained(io).toOpaque(), { context, offset, bytes, length in
            Unmanaged<CacheIO>.fromOpaque(context).takeUnretainedValue().read(offset: offset, bytes: bytes, length: length)
        }, { context in
            Unmanaged<CacheIO>.fromOpaque(context).takeUnretainedValue().reader.fileLength ?? -1
        }, { context in
            Unmanaged<CacheIO>.fromOpaque(context).takeUnretainedValue().window.isStopped ? 1 : 0
        }, streamIndex, restartTime, &code)
        guard let handle else { try throwFailure(code) }
        let decoder = Decoder(handle: handle, io: io)
        if io.lastFailure != nil { try throwFailure(code) }
        return decoder
    }

    private func readAudioFrame() throws -> BufferedAudio? {
        if decoder == nil { decoder = try openDecoder() }
        guard let decoder else { return nil }
        io.lastFailure = nil
        var bytes: UnsafePointer<UInt8>?
        var time = 0.0
        let size = VAAudioLookaheadRead(decoder.handle, &bytes, &time)
        if io.window.isStopped { throw CancellationError() }
        if size < 0 || io.lastFailure != nil { try throwFailure(size) }
        if size == 0 { return nil }
        guard let bytes, size.isMultiple(of: 2), time.isFinite else { try throwFailure(-1) }
        return BufferedAudio(bytes: Data(bytes: bytes, count: Int(size)), start: time)
    }

    private func throwFailure(_ code: Int32) throws -> Never {
        if io.window.isStopped { throw CancellationError() }
        if let error = io.lastFailure { throw error }
        throw Failure.decoder(code)
    }

    private func readChunk() throws -> AudioLookaheadChunk? {
        if io.window.isStopped { throw CancellationError() }
        var output = Data(capacity: Self.samplesPerChunk * 2)
        var firstTime: Double?
        while !ended, output.count / 2 < Self.samplesPerChunk {
            if pending == nil {
                guard try io.window.permittedSamples(after: nextDecodeTime, wait: output.isEmpty) > 0 else { break }
                guard var frame = try readAudioFrame() else {
                    ended = true
                    decoder = nil
                    io.reader.close()
                    break
                }
                let preroll = ((restartTime - frame.start) * Self.rate - 0.001).rounded(.up)
                frame.consumedSamples = Int(min(Double(frame.bytes.count / 2), max(0, preroll)))
                nextDecodeTime = max(restartTime, frame.start + Double(frame.bytes.count / 2) / Self.rate)
                if frame.remainingSamples > 0 { pending = frame }
            }
            guard var frame = pending else { continue }
            if let firstTime, abs(frame.position - firstTime - Double(output.count / 2) / Self.rate) > 0.5 / Self.rate { break }
            let allowed = try io.window.permittedSamples(after: frame.position, wait: output.isEmpty)
            guard allowed > 0 else { break }
            let samples = min(allowed, frame.remainingSamples, Self.samplesPerChunk - output.count / 2)
            if firstTime == nil { firstTime = frame.position }
            let start = frame.consumedSamples * 2
            output.append(frame.bytes[start..<(start + samples * 2)])
            frame.consumedSamples += samples
            pending = frame.remainingSamples == 0 ? nil : frame
        }
        guard let firstTime else { return nil }
        let duration = Double(output.count / 2) / Self.rate
        restartTime = firstTime + duration
        return AudioLookaheadChunk(pcm: output, startPTS: firstTime, duration: duration, generation: generation)
    }
}
