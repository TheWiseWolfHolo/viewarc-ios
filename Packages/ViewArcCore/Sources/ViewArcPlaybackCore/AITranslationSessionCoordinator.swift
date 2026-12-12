import Foundation

public enum AITranslationEngine: Sendable {
    case rest(any LiveTranslationProvider)
    case geminiLive(GeminiLiveTranslateProvider)
}

public struct AITranslationSessionOptions: Sendable {
    public let targetLanguage: String
    public let vocabulary: [String]
    public let skipSilence: Bool
    public let playLiveAudio: Bool

    public init(targetLanguage: String, vocabulary: [String] = [], skipSilence: Bool = true, playLiveAudio: Bool = false) {
        self.targetLanguage = targetLanguage
        self.vocabulary = Array(vocabulary.prefix(12))
        self.skipSilence = skipSilence
        self.playLiveAudio = playLiveAudio
    }
}

public enum AITranslationSessionStatus: Equatable, Sendable {
    case buffering, ready, cacheHit, degraded, failed
}

public struct AITranslationSessionEvent: Sendable {
    public enum Payload: Sendable {
        case status(AITranslationSessionStatus)
        case timeline([AITranslationCue])
        case draft(AITranslationCue?)
        case audio(pcm: Data, startTime: Double)
        case audioInterrupted
        case cacheWriteFailed
    }

    public let generation: UInt64
    public let payload: Payload
}

public actor AITranslationSessionCoordinator {
    public nonisolated let events: AsyncStream<AITranslationSessionEvent>
    public private(set) var generation: UInt64 = 0
    public private(set) var lastFailure: LiveTranslationError?

    private let continuation: AsyncStream<AITranslationSessionEvent>.Continuation
    private let store: AITranslationTimelineStore
    private let key: AITranslationTimelineKey
    private let engine: AITranslationEngine
    private let options: AITranslationSessionOptions
    private var snapshot = AITranslationTimelineSnapshot.empty
    private var status: AITranslationSessionStatus?
    private var started = false
    private var stopped = false
    private var paused = false
    private var pauseRevision: UInt64 = 0
    private var minimumPosition = 0.0

    private var vad: LocalSpeechVAD
    private var segments: [LocalSpeechSegment] = []
    private var requests: [UUID: Task<Void, Never>] = [:]
    private var restCapacityWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    private var consecutiveRESTFailures = 0
    private var liveSpeech: LiveTranslationSpeechGate
    private var packets: [LiveTranslationSpeechGate.Packet] = []
    private var packetBytes = 0
    private var liveSession: GeminiLiveTranslationSession?
    private var lastSentEnd: Double?
    private var lastDubEnd: Double?
    private var sending: Task<Void, Never>?
    private var listening: Task<Void, Never>?

    public init(store: AITranslationTimelineStore, key: AITranslationTimelineKey, engine: AITranslationEngine,
                options: AITranslationSessionOptions) {
        self.store = store
        self.key = key
        self.engine = engine
        self.options = options
        vad = LocalSpeechVAD(skipSilence: options.skipSilence)
        liveSpeech = LiveTranslationSpeechGate(skipSilence: options.skipSilence)
        let stream = AsyncStream.makeStream(of: AITranslationSessionEvent.self, bufferingPolicy: .bufferingNewest(64))
        events = stream.stream
        continuation = stream.continuation
    }

    deinit {
        for task in requests.values { task.cancel() }
        for waiter in restCapacityWaiters.values { waiter.resume() }
        sending?.cancel()
        listening?.cancel()
        if let connection = liveSession { Task { await connection.close() } }
        continuation.finish()
    }

    @discardableResult
    public func start(at seconds: Double = 0) async -> UInt64 {
        guard !started, !stopped else { return generation }
        started = true
        minimumPosition = seconds.isFinite ? max(0, seconds) : 0
        vad = LocalSpeechVAD(skipSilence: options.skipSilence, shortFirst: true)
        let loadingGeneration = generation
        let cached = (try? await store.load(for: key)) ?? .empty
        guard !stopped, generation == loadingGeneration else { return loadingGeneration }
        snapshot = cached
        emit(.timeline(snapshot.cues))
        publish(snapshot.contains(at: minimumPosition) ? .cacheHit : .buffering)
        return loadingGeneration
    }

    @discardableResult
    public func seek(to seconds: Double) async -> UInt64 {
        guard !stopped else { return generation }
        generation &+= 1
        let current = generation
        minimumPosition = seconds.isFinite ? max(0, seconds) : 0
        lastFailure = nil
        status = nil
        let connection = cancelWork(shortFirst: true)
        emit(.draft(nil))
        if let connection { await connection.close() }
        guard isCurrent(current) else { return current }
        let cached = (try? await store.load(for: key)) ?? snapshot
        guard isCurrent(current) else { return current }
        snapshot = cached
        emit(.timeline(snapshot.cues))
        publish(snapshot.contains(at: minimumPosition) ? .cacheHit : .buffering)
        return current
    }

    public func setPaused(_ paused: Bool, revision: UInt64) async {
        guard !stopped, revision >= pauseRevision else { return }
        pauseRevision = revision
        guard self.paused != paused else { return }
        self.paused = paused
        if paused {
            let current = generation
            do { try await store.flush(for: key) }
            catch { if isCurrent(current) { emit(.cacheWriteFailed) } }
            return
        }
        guard started, status != .failed, status != .degraded else { return }
        switch engine {
        case .rest(let provider):
            scheduleREST(provider, generation: generation)
        case .geminiLive(let provider):
            scheduleLive(provider, generation: generation)
        }
    }

    public func append(pcm: Data, startTime: Double, generation: UInt64) async {
        guard isCurrent(generation), startTime.isFinite, !pcm.isEmpty,
              status != .failed, status != .degraded else { return }
        let rate = Double(TranslationPCMFrame.sampleRate)
        let sampleCount = pcm.count / 2
        let endTime = startTime + Double(sampleCount) / rate
        let requested = AITranslationTimeRange(start: max(minimumPosition, startTime), end: endTime)
        guard requested.isValid else { return }
        let gaps = snapshot.uncovered(requested)
        if gaps.isEmpty {
            publish(.cacheHit)
        } else if status == .cacheHit {
            publish(.buffering)
        }
        for gap in options.playLiveAudio ? [requested] : gaps {
            guard isCurrent(generation), !Task.isCancelled, status != .failed, status != .degraded else { return }
            guard let (data, position) = fragment(pcm, startTime: startTime, range: gap) else { continue }
            switch engine {
            case .rest(let provider):
                let ready = vad.append(pcm: data, startTime: position)
                await enqueueREST(ready, using: provider, generation: generation)
            case .geminiLive(let provider):
                enqueue(liveSpeech.append(data, at: position), using: provider, generation: generation)
            }
        }
    }

    public func endInput(generation: UInt64) async {
        guard isCurrent(generation), status != .failed, status != .degraded else { return }
        switch engine {
        case .rest(let provider):
            let ready = vad.finish()
            await enqueueREST(ready, using: provider, generation: generation)
        case .geminiLive(let provider):
            enqueue(liveSpeech.finish(), using: provider, generation: generation)
        }
    }

    public func stop() async {
        guard !stopped else { return }
        stopped = true
        generation &+= 1
        let connection = cancelWork(shortFirst: false)
        continuation.finish()
        if let connection { await connection.close() }
        // Failed writes remain pending in the shared store and can be retried explicitly.
        try? await store.flush(for: key)
    }

    public func exportSRT(bilingual: Bool = false) async throws -> URL {
        try await store.exportSRT(for: key, bilingual: bilingual)
    }

    private func fragment(_ pcm: Data, startTime: Double, range: AITranslationTimeRange) -> (Data, Double)? {
        let rate = Double(TranslationPCMFrame.sampleRate)
        let sampleCount = Double(pcm.count / 2)
        let start = Int(max(0, min(sampleCount, ((range.start - startTime) * rate - 0.001).rounded(.up))))
        let end = Int(max(0, min(sampleCount, ((range.end - startTime) * rate + 0.001).rounded(.down))))
        guard end > start else { return nil }
        let fragment = pcm.subdata(in: (pcm.startIndex + start * 2)..<(pcm.startIndex + end * 2))
        return (fragment, max(0, startTime + Double(start) / rate))
    }

    private func enqueueREST(_ ready: [LocalSpeechSegment], using provider: any LiveTranslationProvider,
                             generation: UInt64) async {
        for segment in ready {
            while segments.count >= 4, isCurrent(generation), !Task.isCancelled, status != .failed {
                let id = UUID()
                await withTaskCancellationHandler {
                    await withCheckedContinuation { continuation in
                        if Task.isCancelled { continuation.resume() }
                        else { restCapacityWaiters[id] = continuation }
                    }
                } onCancel: {
                    Task { await self.cancelRESTWaiter(id) }
                }
            }
            guard isCurrent(generation), !Task.isCancelled, status != .failed else { return }
            segments.append(segment)
            scheduleREST(provider, generation: generation)
        }
    }

    private func scheduleREST(_ provider: any LiveTranslationProvider, generation: UInt64) {
        while !paused, requests.count < 2, !segments.isEmpty, isCurrent(generation) {
            let next = segments.removeFirst()
            let range = AITranslationTimeRange(start: next.startTime, end: next.endTime)
            if snapshot.uncovered(range).isEmpty { continue }
            var context: [LiveTranslationResult] = []
            for cue in snapshot.cues.reversed() where cue.endTime <= next.startTime + 0.25 {
                context.append(LiveTranslationResult(source: cue.source, translated: cue.translated))
                if context.count == 4 { break }
            }
            context.reverse()
            let id = UUID()
            let request = LiveTranslationRequest(wav: next.wav, targetLanguage: options.targetLanguage,
                                                 context: context, vocabulary: options.vocabulary)
            requests[id] = Task { [weak self] in
                guard await self?.beginREST(id, segment: next, generation: generation) == true else { return }
                let result: Result<LiveTranslationResult?, any Error>
                do {
                    let translation = try await provider.translate(request)
                    try Task.checkCancellation()
                    result = .success(translation)
                } catch {
                    result = .failure(error)
                }
                await self?.finishREST(id, result: result, provider: provider, range: range, generation: generation)
            }
        }
        if segments.count < 4 { resumeRESTInput() }
    }

    private func resumeRESTInput() {
        let waiters = restCapacityWaiters
        restCapacityWaiters.removeAll(keepingCapacity: true)
        for waiter in waiters.values { waiter.resume() }
    }

    private func cancelRESTWaiter(_ id: UUID) {
        restCapacityWaiters.removeValue(forKey: id)?.resume()
    }

    private func beginREST(_ id: UUID, segment: LocalSpeechSegment, generation: UInt64) -> Bool {
        guard isCurrent(generation), requests[id] != nil else { return false }
        if paused {
            requests.removeValue(forKey: id)
            segments.append(segment)
            segments.sort { $0.startTime < $1.startTime }
            return false
        }
        return true
    }

    private func finishREST(_ id: UUID, result: Result<LiveTranslationResult?, any Error>, provider: any LiveTranslationProvider,
                            range: AITranslationTimeRange, generation: UInt64) async {
        guard isCurrent(generation), requests[id] != nil else { return }
        switch result {
        case .success(let result):
            consecutiveRESTFailures = 0
            let polished = result.map { SubtitleCuePolisher.cues(source: $0.source, translated: $0.translated,
                                                                 startTime: range.start, endTime: range.end) } ?? []
            await persist(polished, covered: range, generation: generation)
            guard isCurrent(generation), requests.removeValue(forKey: id) != nil else { return }
            publish(.ready)
            scheduleREST(provider, generation: generation)
        case .failure(let error):
            requests.removeValue(forKey: id)
            guard !(error is CancellationError) else {
                scheduleREST(provider, generation: generation)
                return
            }
            let failure = (error as? LiveTranslationError) ?? .network
            switch failure {
            case .filtered, .outputLimit, .invalidResponse, .network, .timedOut, .interrupted, .httpStatus(500...599):
                consecutiveRESTFailures += 1
                if consecutiveRESTFailures < 3 {
                    scheduleREST(provider, generation: generation)
                    return
                }
            case .invalidConfiguration, .invalidAudio, .redirected, .httpStatus:
                break
            }
            lastFailure = failure
            let connection = cancelWork(shortFirst: true)
            publish(.failed)
            if let connection { await connection.close() }
        }
    }

    private func enqueue(_ ready: [LiveTranslationSpeechGate.Packet], using provider: GeminiLiveTranslateProvider,
                         generation: UInt64) {
        guard !ready.isEmpty else { return }
        packetBytes += ready.reduce(0) { $0 + $1.byteCount }
        // The live source is near the playhead, so do not retain a whole movie if the socket stalls.
        guard packetBytes <= 16 * TranslationPCMFrame.bytesPerSecond else {
            let connection = cancelWork(shortFirst: true)
            lastFailure = .timedOut
            publish(.degraded)
            if let connection { Task { await connection.close() } }
            return
        }
        packets += ready
        scheduleLive(provider, generation: generation)
    }

    private func scheduleLive(_ provider: GeminiLiveTranslateProvider, generation: UInt64) {
        guard !paused, !packets.isEmpty, sending == nil, isCurrent(generation) else { return }
        sending = Task { [weak self] in
            guard let self else { return }
            await self.sendPackets(using: provider, generation: generation)
        }
    }

    private func sendPackets(using provider: GeminiLiveTranslateProvider, generation: UInt64) async {
        defer { if isCurrent(generation) { sending = nil } }
        do {
            while isCurrent(generation), !paused, !packets.isEmpty {
                let connection = try await connection(using: provider, generation: generation)
                guard isCurrent(generation), !paused, !Task.isCancelled, !packets.isEmpty else { return }
                let packet = packets.removeFirst()
                packetBytes -= packet.byteCount
                switch packet {
                case .audio(let pcm, let time):
                    let duration = Double(pcm.count / 2) / Double(TranslationPCMFrame.sampleRate)
                    let span = AITranslationTimeRange(start: max(time, lastSentEnd ?? time), end: time + duration)
                    guard span.isValid else { continue }
                    let gaps = options.playLiveAudio ? [span] : snapshot.uncovered(span)
                    for gap in gaps {
                        guard isCurrent(generation), !Task.isCancelled else { return }
                        if paused {
                            let remainder = AITranslationTimeRange(start: gap.start, end: span.end)
                            if let (data, start) = fragment(pcm, startTime: time, range: remainder) {
                                packets.insert(.audio(data, startTime: start), at: 0)
                                packetBytes += data.count
                            }
                            return
                        }
                        guard let (part, start) = fragment(pcm, startTime: time, range: gap) else { continue }
                        let length = Double(part.count / 2) / Double(TranslationPCMFrame.sampleRate)
                        try await connection.sendAudio(part, startTime: start, duration: length)
                        guard isCurrent(generation), !Task.isCancelled else { return }
                        lastSentEnd = start + length
                    }
                case .boundary:
                    try await connection.endAudioStream()
                }
            }
        } catch is CancellationError {
            return
        } catch {
            await liveFailed(error, generation: generation)
        }
    }

    private func connection(using provider: GeminiLiveTranslateProvider, generation: UInt64) async throws -> GeminiLiveTranslationSession {
        if let liveSession { return liveSession }
        let connection = try await provider.connect()
        guard isCurrent(generation), !Task.isCancelled else {
            await connection.close()
            throw CancellationError()
        }
        liveSession = connection
        listening = Task { [weak self] in
            do {
                for try await event in connection.events {
                    try Task.checkCancellation()
                    await self?.handle(event, generation: generation)
                }
                if !Task.isCancelled { await self?.liveFailed(LiveTranslationError.interrupted, generation: generation) }
            } catch is CancellationError {
                return
            } catch {
                await self?.liveFailed(error, generation: generation)
            }
        }
        return connection
    }

    private func handle(_ event: GeminiLiveTranslationEvent, generation: UInt64) async {
        guard isCurrent(generation), !Task.isCancelled else { return }
        switch event {
        case .translation(let result, let startTime, let endTime, let isFinal, let hasInputCoverage):
            let range = AITranslationTimeRange(start: max(minimumPosition, startTime), end: endTime)
            guard range.isValid, !hasInputCoverage || !snapshot.uncovered(range).isEmpty else { return }
            let polished = SubtitleCuePolisher.cues(source: result.source, translated: result.translated,
                                                      startTime: range.start, endTime: range.end)
            if isFinal {
                await persist(polished, covered: hasInputCoverage ? range : nil, generation: generation)
                guard isCurrent(generation), !Task.isCancelled else { return }
                emit(.draft(nil))
            } else {
                emit(.draft(polished.first))
            }
            if !polished.isEmpty { publish(.ready) }
        case .audio(let pcm, let startTime):
            if options.playLiveAudio, startTime.isFinite, startTime >= minimumPosition {
                let delay = (lastDubEnd ?? startTime) - startTime
                let position = delay > 0 && delay <= 0.25 ? startTime + delay : startTime
                lastDubEnd = max(lastDubEnd ?? 0, position + Double(pcm.count) / 48_000)
                emit(.audio(pcm: pcm, startTime: position))
            }
        case .outputInterrupted:
            lastDubEnd = nil
            emit(.draft(nil))
            if options.playLiveAudio { emit(.audioInterrupted) }
        case .reconnecting:
            publish(.buffering)
        }
    }

    private func liveFailed(_ error: any Error, generation: UInt64) async {
        guard isCurrent(generation), status != .degraded else { return }
        let connection = cancelWork(shortFirst: true)
        lastFailure = (error as? LiveTranslationError) ?? .interrupted
        emit(.draft(nil))
        publish(.degraded)
        if let connection { await connection.close() }
    }

    private func persist(_ cues: [AITranslationCue], covered: AITranslationTimeRange?, generation: UInt64) async {
        let coverage = covered.map { [$0] } ?? []
        let saved: AITranslationTimelineSnapshot
        do {
            saved = try await store.append(cues, coverage: coverage, for: key)
        } catch {
            guard isCurrent(generation) else { return }
            emit(.cacheWriteFailed)
            saved = (try? await store.load(for: key)) ?? snapshot.adding(cues, coverage: coverage)
        }
        guard isCurrent(generation), saved.revision >= snapshot.revision else { return }
        snapshot = saved
        emit(.timeline(snapshot.cues))
    }

    private func cancelWork(shortFirst: Bool) -> GeminiLiveTranslationSession? {
        for task in requests.values { task.cancel() }
        requests.removeAll(keepingCapacity: true)
        segments.removeAll(keepingCapacity: true)
        resumeRESTInput()
        consecutiveRESTFailures = 0
        vad = LocalSpeechVAD(skipSilence: options.skipSilence, shortFirst: shortFirst)
        sending?.cancel()
        sending = nil
        listening?.cancel()
        listening = nil
        let connection = liveSession
        liveSession = nil
        lastSentEnd = nil
        lastDubEnd = nil
        packets.removeAll(keepingCapacity: true)
        packetBytes = 0
        liveSpeech = LiveTranslationSpeechGate(skipSilence: options.skipSilence)
        return connection
    }

    private func publish(_ newStatus: AITranslationSessionStatus) {
        guard status != newStatus else { return }
        status = newStatus
        emit(.status(newStatus))
    }

    private func emit(_ payload: AITranslationSessionEvent.Payload) {
        continuation.yield(.init(generation: generation, payload: payload))
    }

    private func isCurrent(_ value: UInt64) -> Bool { started && !stopped && generation == value }
}
