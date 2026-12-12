import Foundation
import Observation
import ViewArcPlaybackCore

struct AITranslationMedia: Equatable, Sendable {
    let serverID: String
    let itemID: String
    let sourceID: String
    let words: [String]
}

@MainActor @Observable
final class AITranslationPlayback {
    enum Status: Equatable {
        case off, buffering, ready, cacheHit, unconfigured, degraded, unavailable

        var title: String {
            switch self {
            case .off: "关闭"
            case .buffering: "预读中"
            case .ready: "已就绪"
            case .cacheHit: "使用已缓存字幕"
            case .unconfigured: "未配置"
            case .degraded: "同传中断"
            case .unavailable: "不可用"
            }
        }
    }

    private struct Input: Equatable {
        let media: AITranslationMedia
        let cache: RelayByteCache
        let audioStreamIndex: Int?

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.media == rhs.media && lhs.cache === rhs.cache && lhs.audioStreamIndex == rhs.audioStreamIndex
        }
    }

    private(set) var enabled = false
    private(set) var mode: AITranslationPreferences.Mode = .direct
    private(set) var bilingual = false
    private(set) var dubbing = false
    private(set) var rate: Float = 1
    private(set) var status: Status = .off
    private(set) var caption: String?
    private(set) var issue: String?
    private(set) var canExport = false

    @ObservationIgnored private var input: Input?
    @ObservationIgnored private var session: AITranslationSessionCoordinator?
    @ObservationIgnored private var activeSessionGeneration: UInt64?
    @ObservationIgnored private var extractorRevision: UInt64 = 0
    @ObservationIgnored private var isSeekingSession = false
    @ObservationIgnored private var extractor: AudioLookaheadExtractor?
    @ObservationIgnored private var worker: Task<Void, Never>?
    @ObservationIgnored private var reader: Task<Void, Never>?
    @ObservationIgnored private var cleanup: Task<Void, Never>?
    private(set) var timelineKey: AITranslationTimelineKey?
    var networkDescription: String {
        if !enabled || status == .unconfigured || status == .unavailable || status == .degraded { return "联网翻译未运行" }
        if requestsDubbing { return "实时配音会发送音频，包括已有译文的片段" }
        return "联网翻译已开启，仅补充未缓存的音频片段"
    }
    private(set) var timeline: [AITranslationCue] = []
    @ObservationIgnored private var draft: AITranslationCue?
    @ObservationIgnored private var preferences = AITranslationPreferences.load()
    @ObservationIgnored private var position = 0.0
    @ObservationIgnored private var lastPlayingPosition = 0.0
    @ObservationIgnored private var playing = false
    @ObservationIgnored private var pauseRevision: UInt64 = 0
    @ObservationIgnored private var audioAvailable = true
    @ObservationIgnored private var audioInterrupted = false
    @ObservationIgnored private var generation: UInt64 = 0
    @ObservationIgnored private var playbackWaiter: (id: UInt64, continuation: CheckedContinuation<Void, any Error>)?
    @ObservationIgnored private var gain: Float = 1
    @ObservationIgnored private var gainTask: Task<Void, Never>?
    @ObservationIgnored private var volume: Float = 1
    @ObservationIgnored private var output: (id: UUID, audio: TranslationDubbingAudio)?
    @ObservationIgnored var setOriginalAudioGain: ((Float) -> Void)?

    func setEnabled(_ value: Bool) {
        guard enabled != value else { return }
        enabled = value
        if value {
            preferences = .load()
            mode = preferences.mode
            bilingual = preferences.bilingual
            dubbing = preferences.dubbing && mode == .live
            status = .buffering
            if let input { start(input, at: position) }
        } else {
            stop()
            input = nil
            status = .off
        }
    }

    func attach(media: AITranslationMedia, cache: RelayByteCache?, audioStreamIndex: Int?, position: Double) {
        guard enabled else { return }
        guard let cache else {
            sourceUnavailable(RelayByteCache.Failure.unsupportedTransport.localizedDescription)
            return
        }
        let next = Input(media: media, cache: cache, audioStreamIndex: audioStreamIndex)
        guard input != next else { return }
        input = next
        start(next, at: position)
    }

    func sourceUnavailable(_ reason: String) {
        if input != nil { stop() }
        input = nil
        status = .unavailable
        issue = reason
    }

    func selectMode(_ value: AITranslationPreferences.Mode) {
        guard enabled, value != mode else { return }
        mode = value
        preferences.mode = value
        if value != .live { dubbing = false }
        if let input { start(input, at: position) }
    }

    func setBilingual(_ value: Bool) {
        bilingual = value
        updateCaption()
    }

    func setDubbing(_ value: Bool) {
        guard enabled, mode == .live, dubbing != value else { return }
        dubbing = value
        if rate == 1, let input { start(input, at: position, preserveTimeline: true) }
    }

    func setVolume(_ value: Float) {
        guard volume != value else { return }
        volume = value
        updateDubbingClock()
    }

    func update(position: Double, playing: Bool, rate: Float) {
        guard enabled else { return }
        if position.isFinite { self.position = max(0, position) }
        let changed = self.playing != playing
        let resumeJump = changed && playing && abs(self.position - lastPlayingPosition) > min(8, mode.lookahead)
        if playing { lastPlayingPosition = self.position }
        let wasRequestingDubbing = requestsDubbing
        self.playing = playing
        if changed {
            pauseRevision &+= 1
            if !playing, let timelineKey {
                Task { try? await AITranslationStorage.store.flush(for: timelineKey) }
            }
        }
        if self.rate != rate { self.rate = rate }
        if requestsDubbing != wasRequestingDubbing, let input {
            start(input, at: self.position, preserveTimeline: true)
        } else {
            if resumeJump { seek(to: self.position) }
            if changed, !isSeekingSession, let session {
                let id = generation
                let revision = pauseRevision
                Task { [weak self] in
                    guard let self, self.isCurrent(id), self.pauseRevision == revision else { return }
                    await session.setPaused(!playing, revision: revision)
                }
            }
        }
        extractor?.updatePlaybackTime(self.position, playing: playing)
        if playing, let waiter = playbackWaiter {
            playbackWaiter = nil
            waiter.continuation.resume()
        }
        updateCaption()
        updateDubbingClock()
    }

    func seek(to position: Double) {
        guard enabled, position.isFinite, let input else { return }
        let offset = max(0, position)
        guard let session else {
            start(input, at: offset, preserveTimeline: true)
            return
        }
        let previous = worker
        stopExtractor()
        isSeekingSession = true
        activeSessionGeneration = nil
        self.position = offset
        lastPlayingPosition = offset
        draft = nil
        issue = nil
        audioAvailable = true
        stopDubbingOutput()
        status = AITranslationCue.active(in: timeline, at: offset) == nil ? .buffering : .cacheHit
        updateCaption()

        let generation = generation
        let lookahead = mode.lookahead
        worker = Task { [weak self] in
            await previous?.value
            guard let self, self.isCurrent(generation) else { return }
            let sessionGeneration = await session.generation
            guard self.isCurrent(generation) else { return }
            // The previous worker has finished. Register this seek before it publishes events.
            self.activeSessionGeneration = sessionGeneration &+ 1
            let requestGeneration = await session.seek(to: offset)
            guard self.isCurrent(generation) else { return }
            self.isSeekingSession = false
            await session.setPaused(!self.playing, revision: self.pauseRevision)
            guard self.isCurrent(generation) else { return }
            await self.extract(input, at: offset, lookahead: lookahead, session: session,
                               generation: generation, requestGeneration: requestGeneration)
        }
    }

    func setAudioInterrupted(_ interrupted: Bool) {
        guard interrupted != audioInterrupted else { return }
        audioInterrupted = interrupted
        output?.audio.setInterrupted(interrupted)
        updateDubbingClock()
    }

    func detach(keepEnabled: Bool = true) {
        stop()
        input = nil
        playing = false
        if !keepEnabled { enabled = false }
        status = enabled ? .buffering : .off
    }

    var exportItem: TranslationSRT? {
        guard canExport, let timelineKey else { return nil }
        return TranslationSRT(key: timelineKey, bilingual: bilingual)
    }

    private func start(_ input: Input, at position: Double, preserveTimeline: Bool = false) {
        let retained = preserveTimeline ? timeline : []
        let key = preserveTimeline ? timelineKey : nil
        stop()
        self.position = max(0, position)
        lastPlayingPosition = self.position
        timeline = retained
        timelineKey = key
        canExport = !retained.isEmpty
        status = AITranslationCue.active(in: retained, at: self.position) == nil ? .buffering : .cacheHit
        updateCaption()
        let generation = generation
        preferences = AITranslationPreferences.load()
        preferences.mode = mode
        let settings = preferences
        let cleanup = cleanup
        worker = Task { [weak self] in
            await cleanup?.value
            guard let self, self.isCurrent(generation) else { return }
            await self.run(input, at: position, settings: settings, generation: generation)
        }
    }

    private func run(_ input: Input, at position: Double, settings: AITranslationPreferences, generation: UInt64) async {
        do {
            let language = try settings.languageCode()
            let words = settings.includeMediaVocabulary ? input.media.words : []
            let key = AITranslationTimelineKey(serverID: input.media.serverID, itemID: input.media.itemID,
                                               mediaSourceID: input.media.sourceID, audioStreamIndex: input.audioStreamIndex ?? -1,
                                               targetLanguage: language)
            timelineKey = key
            let engine: AITranslationEngine
            do { engine = try await settings.makeEngine(vocabulary: words) }
            catch {
                if let cached = try? await AITranslationStorage.store.load(for: key), isCurrent(generation) {
                    timeline = cached.cues
                    canExport = !cached.cues.isEmpty
                    updateCaption()
                }
                throw error
            }
            guard isCurrent(generation) else { return }
            let job = AITranslationSessionCoordinator(store: AITranslationStorage.store, key: key, engine: engine,
                                                      options: .init(targetLanguage: language, vocabulary: words,
                                                                     skipSilence: settings.skipSilence,
                                                                     playLiveAudio: requestsDubbing))
            let offset = max(0, position)
            let requestGeneration = await job.start(at: offset)
            guard isCurrent(generation) else { await job.stop(); return }
            session = job
            activeSessionGeneration = requestGeneration
            reader = Task { [weak self] in
                for await event in job.events {
                    guard let self, self.isCurrent(generation) else { return }
                    await self.consume(event, from: job, generation: generation)
                }
            }
            await job.setPaused(!playing, revision: pauseRevision)
            guard isCurrent(generation) else { return }
            await extract(input, at: offset, lookahead: settings.mode.lookahead, session: job,
                          generation: generation, requestGeneration: requestGeneration)
        } catch is CancellationError {
            return
        } catch {
            guard isCurrent(generation) else { return }
            if let configuration = error as? AITranslationConfigurationError {
                status = .unconfigured
                issue = translationErrorMessage(configuration)
            } else if let provider = error as? LiveTranslationError {
                status = .unavailable
                issue = translationErrorMessage(provider)
            } else {
                status = .unavailable
                issue = "播放缓存暂时无法提供这段音频。"
            }
        }
    }

    private func extract(_ input: Input, at offset: Double, lookahead: Double, session job: AITranslationSessionCoordinator,
                         generation: UInt64, requestGeneration: UInt64) async {
        let revision = extractorRevision
        do {
            let audio = AudioLookaheadExtractor(cache: input.cache, audioStreamIndex: input.audioStreamIndex,
                                                startTime: offset, generation: requestGeneration, lookaheadSeconds: lookahead)
            extractor = audio
            defer {
                audio.close()
                if extractorRevision == revision { extractor = nil }
            }
            audio.updatePlaybackTime(self.position, playing: playing)
            var delay = 250
            var statusBeforeDelay: Status?
            while isCurrent(generation) {
                try await waitForPlayback(generation, extractorRevision: revision)
                let chunk: AudioLookaheadChunk
                do {
                    guard let next = try await audio.next() else { break }
                    chunk = next
                    delay = 250
                } catch RelayByteCache.Failure.awaitingBytes {
                    guard isCurrent(generation), status != .unavailable, status != .degraded else { return }
                    if statusBeforeDelay == nil { statusBeforeDelay = status }
                    status = .buffering
                    try await Task.sleep(for: .milliseconds(delay))
                    delay = min(2_000, delay * 2)
                    continue
                }
                guard isCurrent(generation), chunk.generation == requestGeneration else { return }
                if status == .buffering, let statusBeforeDelay { status = statusBeforeDelay }
                statusBeforeDelay = nil
                try await waitForPlayback(generation, extractorRevision: revision)
                await job.append(pcm: chunk.pcm, startTime: chunk.startPTS, generation: requestGeneration)
            }
            if isCurrent(generation) { await job.endInput(generation: requestGeneration) }
        } catch is CancellationError {
            return
        } catch {
            if isCurrent(generation) {
                status = .unavailable
                switch error {
                case let cache as RelayByteCache.Failure: issue = cache.localizedDescription
                case let extractor as AudioLookaheadExtractor.Failure: issue = extractor.localizedDescription
                case let provider as LiveTranslationError: issue = translationErrorMessage(provider)
                default: issue = "播放缓存暂时无法提供这段音频。"
                }
                reader?.cancel()
                audioAvailable = false
                updateDubbingClock()
                session = nil
                await job.stop()
            }
        }
    }

    private func consume(_ event: AITranslationSessionEvent, from job: AITranslationSessionCoordinator, generation: UInt64) async {
        guard event.generation == activeSessionGeneration else { return }
        switch event.payload {
        case .status(let value):
            switch value {
            case .buffering: status = .buffering
            case .ready: status = .ready
            case .cacheHit: status = .cacheHit
            case .degraded, .failed:
                let failure = await job.lastFailure
                guard isCurrent(generation), event.generation == activeSessionGeneration else { return }
                status = value == .degraded ? .degraded : .unavailable
                issue = failure.map(translationErrorMessage) ?? "翻译未完成，可切换引擎。"
                stopExtractor()
                audioAvailable = false
                updateDubbingClock()
            }
        case .timeline(let cues):
            timeline = cues
            canExport = !cues.isEmpty
            updateCaption()
        case .draft(let cue):
            draft = cue
            updateCaption()
        case .audio(let pcm, let startTime):
            if canDub {
                updateDubbingClock()
                output?.audio.enqueue(pcm, at: startTime)
            }
        case .audioInterrupted:
            stopDubbingOutput()
        }
    }

    private func updateCaption() {
        let active = AITranslationCue.active(in: timeline, at: position)
        let currentDraft = draft.flatMap { cue in cue.startTime <= position && position < cue.endTime ? cue : nil }
        let value = (currentDraft ?? active)?.displayText(bilingual: bilingual)
        let next = enabled && value?.isEmpty == false ? value : nil
        if caption != next { caption = next }
    }

    private var requestsDubbing: Bool { rate == 1 && dubbing && mode == .live }
    private var canDub: Bool {
        enabled && playing && requestsDubbing && audioAvailable && !audioInterrupted && !isSeekingSession
    }

    private func updateDubbingClock() {
        guard canDub else {
            stopDubbingOutput()
            return
        }
        if output == nil {
            let id = UUID()
            let audio = TranslationDubbingAudio { [weak self] event in
                Task { @MainActor [weak self] in self?.dubbingEvent(event, outputID: id) }
            }
            output = (id, audio)
        }
        output?.audio.update(position: position, volume: volume)
    }

    private func dubbingEvent(_ event: TranslationDubbingAudio.Event, outputID: UUID) {
        guard output?.id == outputID, canDub else { return }
        switch event {
        case .started: rampGain(to: Float(min(1, max(0, preferences.originalAudioGain))))
        case .drained: rampGain(to: 1)
        case .unavailable:
            audioAvailable = false
            dubbing = false
            issue = "配音输出暂不可用，字幕可继续显示。"
            stopDubbingOutput()
        }
    }

    private func stopDubbingOutput() {
        output?.audio.stop()
        output = nil
        restoreGain()
    }

    private func rampGain(to target: Float) {
        gainTask?.cancel()
        let starting = gain
        guard starting != target else { return }
        gainTask = Task { [weak self] in
            for tick in 1...6 {
                do { try await Task.sleep(for: .milliseconds(20)) } catch { return }
                guard let self, !Task.isCancelled else { return }
                self.gain = starting + (target - starting) * Float(tick) / 6
                self.setOriginalAudioGain?(self.gain)
            }
        }
    }

    private func restoreGain() {
        gainTask?.cancel()
        gainTask = nil
        if gain != 1 {
            gain = 1
            setOriginalAudioGain?(1)
        }
    }

    private func waitForPlayback(_ generation: UInt64, extractorRevision: UInt64) async throws {
        guard isCurrent(generation) else { throw CancellationError() }
        if playing { return }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                if !isCurrent(generation) { continuation.resume(throwing: CancellationError()) }
                else if playing { continuation.resume() }
                else { playbackWaiter = (extractorRevision, continuation) }
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.cancelWaiter(extractorRevision) }
        }
    }

    private func isCurrent(_ generation: UInt64) -> Bool { enabled && self.generation == generation && !Task.isCancelled }

    private func cancelWaiter(_ generation: UInt64) {
        guard let waiter = playbackWaiter, waiter.id == generation else { return }
        playbackWaiter = nil
        waiter.continuation.resume(throwing: CancellationError())
    }

    private func stopExtractor() {
        isSeekingSession = false
        cancelWaiter(extractorRevision)
        extractorRevision &+= 1
        worker?.cancel()
        worker = nil
        extractor?.close()
        extractor = nil
    }

    private func stop() {
        generation &+= 1
        stopExtractor()
        reader?.cancel()
        reader = nil
        let session = session
        let key = timelineKey
        if session != nil || key != nil {
            let prior = cleanup
            cleanup = Task {
                await prior?.value
                await session?.stop()
                if let key { try? await AITranslationStorage.store.flush(for: key) }
            }
        }
        self.session = nil
        activeSessionGeneration = nil
        timelineKey = nil
        timeline.removeAll()
        draft = nil
        caption = nil
        canExport = false
        issue = nil
        audioAvailable = true
        stopDubbingOutput()
    }
}
