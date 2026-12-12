import AVFoundation
import CoreMedia
import CoreVideo
import Foundation
import Observation
import QuartzCore
import SwiftUI
import UIKit
import VideoToolbox
import ViewArcCore
import ViewArcPlaybackCore

@MainActor
@Observable
final class PlaybackController {
    private enum PanoramaBuffer: String { case nv12 = "NV12", bgra = "BGRA", p010 = "P010" }

    @ObservationIgnored private let nativeEngine = AVPlaybackEngine()
    var player: AVPlayer { nativeEngine.player }
    private(set) var status: PlaybackStatus = .idle {
        didSet {
            guard status != oldValue else { return }
            if status == .buffering { trace.record(.buffering) }
            if oldValue == .buffering, status == .ready { trace.record(.resumed) }
            synchronizeTranslationClock()
        }
    }
    private(set) var errorMessage: String?
    private var failurePhase: PlaybackFailurePhase?
    private var relayFailures: [RelayPlaybackFailure] = []
    private var relayEvidence: String?
    private var systemErrors: [PlaybackSystemErrorCode] = []
    private(set) var panoramaPresentation: PanoramaPresentation = .disabled
    private(set) var manualVRFormat: VRVideoFormat?
    private var automaticVRFormat = VRVideoFormat(settings: VRSettings())
    private var nativeVideoReady = false
    private var nativeVideoTimedOut = false
    private var videoTrackCount: Int?
    private var enabledVideoTrackCount: Int?
    private var actualVideoTrackDecodable: Bool?
    private var actualVideoTrackFormat: String?
    private var enabledMissingVideoTrack = false
    private(set) var isExternalPlayback = false
    private(set) var directMetalPlayback: NativeVRPlayback?
    var hasDirectMetalPlayback: Bool { directMetalPlayback != nil }
    private var directCanSeek = false
    private var nativeCanSeek = false
    private var nativeAdvancing = false
    private var directMetadataLoaded = false
    private var directDroppedFrames = 0
    private var directVideoFPS = 0.0
    private var directHDR = false
    @ObservationIgnored private var directPresentationDeadline: TimeInterval?
    private var directErrorCode: Int32?
    @ObservationIgnored private var directTracks: [NativeVRTrack] = []
    @ObservationIgnored private var directRequest: NativeVRRequest?
    @ObservationIgnored private var finishMPVSeek: (@MainActor () -> Void)?
    @ObservationIgnored private var finishDirectSeek: (@MainActor () -> Void)?
    @ObservationIgnored private var pendingReplacementTracks: PlaybackTrackSelection?
    @ObservationIgnored private var importedNativeSubtitle: URL?
    @ObservationIgnored private var importedSidecarTitle: String?
    @ObservationIgnored private var externalResources: [Int: (url: URL, codec: String?)] = [:]
    private static let localSidecarTrackID = "local-subtitle"
    private static let externalSubtitlePrefix = "external-subtitle:"
    private static func externalSubtitleID(_ index: Int) -> String { externalSubtitlePrefix + String(index) }
    private var switchedFromNative = false
    private var mpvErrorCode: Int32?
    private var mpvUsesHardware = false
    private var mpvDroppedFrames: Int64?
    private var mpvHardwareFormat: String?
    private var mpvProjectingVideoPlanes = false
    private var mpvSurfaceSize: CGSize?
    private var mpvDecodedSize: String?
    private var mpvFramesPerSecond: Double?
    private var mpvMeasuredBitrate: Double?
    private var mpvHDRTransfer: String?
    private var mpvDisplaySupportsEDR = false
    private var mpvWarningCounts: String?
    private var mpvPaused = true
    private var mpvBuffering = false
    private var mpvCanSeek = false
    private var mpvSeekError: Int32?
    private var mpvSeekTimedOut = false
    @ObservationIgnored private var mpvSeekDeadline: Task<Void, Never>?
    private(set) var isSeekingMPV = false {
        didSet { synchronizeTranslationClock() }
    }
    var isAwaitingSeek: Bool { isSeekingMPV || seeking }
    var advancingRate: Float {
        guard isPlaying, status == .ready, !isAwaitingSeek else { return 0 }
        if isExternalPlayback { return mpvPaused || mpvBuffering ? 0 : rate }
        return hasDirectMetalPlayback || nativeAdvancing ? rate : 0
    }
    private(set) var completedSeek: UUID?
    private var seekID: UUID?
    private var nativeSeekInterrupted = false
    private var failureTracks: PlaybackTrackSelection?
    private var failureReport: String?
    @ObservationIgnored private var trace = PlaybackTrace()
    var seekIssue: String? {
        if nativeSeekInterrupted { return "跳转已中断，已恢复实际进度。" }
        if mpvSeekTimedOut { return "跳转超时，已显示播放器最近确认的进度。" }
        return mpvSeekError == nil ? nil : "未能跳到所选进度。"
    }
    private var mpvSeekTarget: Double?
    private var panoramaDiagnostics: PanoramaSurfaceDiagnostics?
    private(set) var position: Double = 0 {
        didSet { synchronizeTranslationClock() }
    }
    var sliderPosition: Double { mpvSeekTarget ?? pendingSeekTarget ?? position }
    var canSeek: Bool {
        if status == .ended { return true }
        return (status == .ready || status == .buffering) && supportsSeeking
    }
    private var supportsSeeking: Bool {
        if isExternalPlayback { return mpvCanSeek }
        if hasDirectMetalPlayback { return directCanSeek }
        return nativeCanSeek
    }
    private(set) var duration: Double = 0
    private(set) var bufferedPosition: Double = 0
    private(set) var rate: Float = 1 {
        didSet { synchronizeTranslationClock() }
    }
    private(set) var isPlaying = false {
        didSet { synchronizeTranslationClock() }
    }
    private(set) var audioOptions: [PlaybackTrack] = []
    private(set) var subtitleOptions: [PlaybackTrack] = []
    private(set) var selectedAudioID: String? {
        didSet { if selectedAudioID != oldValue { synchronizeTranslationSource() } }
    }
    private(set) var selectedSubtitleID: String? {
        didSet { if oldValue != selectedSubtitleID { selectSubtitleTiming() } }
    }
    private var changedTracks = false
    private var nativeCues: [(time: Double, text: String)] = []
    @ObservationIgnored private var nativeCueObserver: Any?
    var canRememberSeries: Bool { currentInput?.choices?.series != nil }

    func rememberTracks(forSeries: Bool) {
        guard let input = currentInput else { return }
        input.choices?.save(source: input.route.source, selection: currentTrackSelection(), forSeries: forSeries)
        if !forSeries { changedTracks = false }
    }

    func forgetTracks(forSeries: Bool) {
        currentInput?.choices?.clear(forSeries: forSeries)
        changedTracks = false
    }

    private func selectSubtitleTiming() {
        let track: String?
        if selectedSubtitleID == Self.localSidecarTrackID {
            track = subtitles.document?.contentID ?? importedSidecarTitle
        } else if let index = activeExternalSubtitleIndex {
            track = "stream/\(index)"
        } else if let id = selectedSubtitleID, let direct = directTracks.first(where: { $0.id == id && $0.kind == VA_NATIVE_VR_SUBTITLE }) {
            track = "stream/\(direct.index)"
        } else if let index = currentTrackSelection().subtitleStreamIndex {
            track = "stream/\(index)"
        } else { track = selectedSubtitleID }
        subtitles.selectTiming(media: currentInput?.choices?.key, track: track)
    }
    private(set) var canDisableSubtitle = false
    private(set) var trackSelectionNotice: String?
    private(set) var resetGeneration = 0
    private(set) var transportGeneration = 0
    private(set) var videoOutput: AVPlayerItemVideoOutput?
    private(set) var videoOutputGeneration = 0
    private(set) var wantsEDR = false
    private(set) var subtitleText = ""
    private(set) var bitmapSubtitleInHeadset = false
    let subtitles = SubtitleController()
    let aiTranslation = AITranslationPlayback()
    let dialogue = PlaybackDialogue()
    var translatedCaption: String? {
        if aiTranslation.enabled { return aiTranslation.caption }
        guard dialogue.selected != nil else { return nil }
        return dialogue.caption(at: position, subtitles: subtitles)
    }
    var displayedSubtitleText: String { subtitles.displayedText(original: subtitleText, translated: translatedCaption) }
    var displayedSubtitleIsItalic: Bool { translatedCaption == nil && subtitles.currentCueIsItalic }

    func restoreView(_ mark: ViewingMark) {
        if let format = mark.format, format != VRVideoFormat(settings: vrSettings) { setManualFormat(format) }
        if let eye = mark.eye, mark.view != nil { vrSettings.eye = eye }
        if let view = mark.view { VRStateController.shared.restore(view, settings: vrSettings) }
    }

    var dialogueSource: PlaybackDialogue.Source? {
        guard status == .ready || status == .buffering || status == .ended,
              itemReachedReady, let input = currentInput, let choices = input.choices else { return nil }
        _ = selectedAudioID
        let streams = input.route.source.audioStreams
        let stream = currentTrackSelection().audioStreamIndex ?? (streams.count == 1 ? streams.first?.index : nil)
        return PlaybackDialogue.Source(media: input.translationMedia, choices: choices, audio: stream,
                                       documentID: subtitles.document?.contentID,
                                       allowAudio: input.translationMedia != nil && (streams.count <= 1 || stream != nil))
    }

    func useSavedTranslation(_ kind: PlaybackDialogue.Kind?) {
        if aiTranslation.enabled { setAITranslationEnabled(false) }
        dialogue.select(kind)
        refreshSubtitleAppearance()
    }
    @ObservationIgnored private var translationGain: Float = 1
    var audioDelay: Double = 0 {
        didSet {
            if audioDelay != oldValue { currentInput?.choices?.saveAudioDelay(audioDelay) }
            directMetalPlayback?.setAudioDelay(audioDelay)
            if audioDelay.isFinite { mpvPlayback?.setProperty("audio-delay", String(audioDelay)) }
        }
    }
    var speechEnhancement = false {
        didSet {
            if speechEnhancement != oldValue {
                mpvPlayback?.setSpeechEnhancement(speechEnhancement)
                directMetalPlayback?.setSpeechEnhancement(speechEnhancement)
            }
        }
    }
    var backgroundAudioEnabled = false
    var isPictureInPictureActive = false {
        didSet {
            guard oldValue != isPictureInPictureActive, status != .failed, scenePhase != .active, !isExternalPlayback else { return }
            if isPictureInPictureActive, resumeAfterInactive, !isAudioInterrupted, !isPlaying {
                isPlaying = true
                activatePlayback()
            } else if !isPictureInPictureActive, !backgroundAudioEnabled {
                pause()
                if scenePhase == .background { deactivateAudio() }
            }
        }
    }
    var volume: Float = 1 {
        didSet {
            let level = volume.isFinite ? min(max(volume, 0), 1) : oldValue
            volume = level
            applyOriginalVolume()
        }
    }
    var supportsAudioAdjustments: Bool { isExternalPlayback || hasDirectMetalPlayback }
    var allowsNativeVideoSurface: Bool { !backgroundAudioEnabled || scenePhase != .background || isPictureInPictureActive }
    var vrSettings = VRSettings() {
        didSet {
            if vrSettings.requiresProjection != oldValue.requiresProjection { synchronizeEngineForProjection() }
            if vrSettings.display != oldValue.display { refreshSubtitleAppearance() }
        }
    }

    var showsPanoramaSurface: Bool {
        if case .failed = panoramaPresentation { return false }
        return needsVideoOutput
    }

    private var needsVideoOutput: Bool { vrSettings.requiresProjection || isExternalPlayback || hasDirectMetalPlayback }

    var suggestsFisheyeCalibration: Bool {
        status == .ready && manualVRFormat == nil && vrSettings.projection == .flat
            && currentInput?.nameIndicatesUnsupportedProjection == true
    }

    var nativePictureIssue: String? {
        guard !isExternalPlayback, !showsPanoramaSurface, nativeVideoTimedOut, !nativeVideoReady else { return nil }
        if videoTrackCount == 0 { return "收到的媒体没有视频轨。" }
        if actualVideoTrackDecodable == false { return "系统播放器无法解码这条原片视频轨。" }
        if enabledVideoTrackCount == 0 { return "系统播放器没有启用可显示的视频轨。" }
        return "系统播放器还没有收到可显示的视频帧。"
    }

    var awaitingFirstVideoFrame: Bool { panoramaPresentation == .waiting }
    var renderingError: String? {
        guard needsVideoOutput, case let .failed(issue) = panoramaPresentation else { return nil }
        if isExternalPlayback, videoTrackCount == 0 { return "原片没有视频轨。" }
        if isExternalPlayback, issue == .noFrame { return "mpv 还没有输出可显示的视频帧。" }
        return issue.message
    }

    @ObservationIgnored private var currentInput: PlaybackInput?
    @ObservationIgnored private var relay: MediaRelay?
    @ObservationIgnored private var localFileAccess: LocalPlaybackFileAccess?
    @ObservationIgnored private var relayID: UUID?
    @ObservationIgnored private var relayResumeTask: Task<Void, Never>?
    @ObservationIgnored private var localMediaURL: URL?
    @ObservationIgnored private var mpvPlayback: MPVPlayback?
    @ObservationIgnored private var lastMPVSnapshot: MPVPlayback.Snapshot?
    @ObservationIgnored private var lastMPVTimelineUpdate: TimeInterval = 0
    @ObservationIgnored private var lastMPVMetricsUpdate: TimeInterval = 0
    @ObservationIgnored private var mpvTracks: [MPVPlayback.Track] = []
    @ObservationIgnored private var reporter: PlaybackReportQueue?
    @ObservationIgnored private var previousPlaybackReport: Task<Void, Never>?
    @ObservationIgnored private var didReportStart = false
    @ObservationIgnored private var itemReachedReady = false
    @ObservationIgnored private var lastReport: TimeInterval = 0
    @ObservationIgnored private var statusObservation: NSKeyValueObservation?
    @ObservationIgnored private var timeControlObservation: NSKeyValueObservation?
    @ObservationIgnored private var timeObserver: Any?
    @ObservationIgnored private var notifications: [NSObjectProtocol] = []
    @ObservationIgnored private let audioLifecycle = AudioLifecycleController()
    @ObservationIgnored private var memoryObserver: NSObjectProtocol?
    @ObservationIgnored private var tracksTask: Task<Void, Never>?
    @ObservationIgnored private var colorProbeTask: Task<Void, Never>?
    @ObservationIgnored private var subtitleTask: Task<Void, Never>?
    @ObservationIgnored private var mountedSubtitleOptions: [String: String] = [:]
    @ObservationIgnored private var subtitleRenderSettings: SubtitleRenderSettings?
    @ObservationIgnored private var subtitleBottomFraction: Double = 0
    @ObservationIgnored private var lastNativeSubtitleText = ""
    @ObservationIgnored private var activeExternalSubtitleIndex: Int?
    @ObservationIgnored private var requestedExternalSubtitleOnEngineChange: Int?
    @ObservationIgnored private var importedSubtitleOnEngineChange: URL?
    @ObservationIgnored private var explicitlyDisabledSubtitles = false
    @ObservationIgnored private var nativeTracks: NativePlaybackTracks?
    @ObservationIgnored private var lastReportedTracks: PlaybackTrackSelection?
    @ObservationIgnored private var subtitleOutput: AVPlayerItemLegibleOutput?
    @ObservationIgnored private var subtitleDelegate: SubtitleOutputDelegate?
    @ObservationIgnored private var subtitleOutputGeneration = 0
    @ObservationIgnored private var streamDynamicRange = VideoDynamicRange.unknown
    @ObservationIgnored private var displaySupportsEDR = false
    @ObservationIgnored private var frameDeadline = FirstPanoramaFrameDeadline()
    @ObservationIgnored private var nativeVideoDeadline = FirstPanoramaFrameDeadline()
    @ObservationIgnored private var outputBuffer: PanoramaBuffer?
    @ObservationIgnored private var alternateOutput: PanoramaBuffer?
    @ObservationIgnored private var pendingResume: Double?
    private var seeking = false
    private var pendingSeekTarget: Double?
    @ObservationIgnored private var seekGeneration = 0
    @ObservationIgnored private var interruptedWhilePlaying = false
    @ObservationIgnored private var isAudioInterrupted = false
    private var scenePhase: ScenePhase = .active
    @ObservationIgnored private var resumeAfterInactive = false
    @ObservationIgnored private var directVideoNeedsForegroundReopen = false

    private var allowsPlaybackInCurrentScene: Bool { scenePhase == .active || backgroundAudioEnabled || isPictureInPictureActive }

    private var activeEngine: any PlaybackEngine {
        if let directMetalPlayback { return directMetalPlayback }
        if let mpvPlayback { return mpvPlayback }
        return nativeEngine
    }

    func open(_ input: PlaybackInput, preserveViewport: Bool = false, preservingIntent: Bool = false) async {
        let shouldPlay = !preservingIntent || isPlaying || resumeAfterInactive || interruptedWhilePlaying
        let interrupted = isAudioInterrupted
        close(keepTranslationEnabled: true)
        if !preserveViewport { VRStateController.shared.resetViewport() }
        _ = DiagnosticsRecorder.shared
        trace = PlaybackTrace(started: input.preparationStarted)
        trace.record(.opening)
        currentInput = input
        audioDelay = input.choices?.audioDelay ?? 0
        changedTracks = input.explicitTracks
        subtitles.selectTiming(media: input.choices?.key, track: input.route.subtitleStreamIndex.map { "stream/\($0)" })
        isAudioInterrupted = interrupted
        interruptedWhilePlaying = interrupted && shouldPlay
        failureTracks = nil
        failureReport = nil
        completedSeek = nil
        nativeSeekInterrupted = false
        automaticVRFormat = VRVideoFormat(settings: input.settings)
        manualVRFormat = input.manualVRFormat
        var settings = input.settings
        (manualVRFormat ?? automaticVRFormat).apply(to: &settings)
        vrSettings = settings
        if let report = input.report { reporter = PlaybackReportQueue(after: previousPlaybackReport, lane: input.reportLane, report: report) }
        await startTransport(input, from: input.resumeSeconds, shouldPlay: shouldPlay)
    }

    func close(keepTranslationEnabled: Bool = false) {
        reportPlaybackStopped()
        if let reporter { previousPlaybackReport = reporter.previous }
        reporter = nil
        currentInput = nil
        dialogue.reset()
        subtitles.clearSidecar()
        importedSidecarTitle = nil
        releaseTransport(keepTranslationEnabled: keepTranslationEnabled)
        subtitles.clearNativeFiles()
        position = 0
        duration = 0
        status = .idle
    }

    private func startTransport(_ input: PlaybackInput, from resume: Double, shouldPlay: Bool) async {
        let generation = transportGeneration
        status = .loading
        errorMessage = nil
        failurePhase = nil
        relayFailures = []
        relayEvidence = nil
        systemErrors = []
        nativeVideoReady = false
        nativeVideoTimedOut = false
        nativeVideoDeadline.reset()
        videoTrackCount = nil
        enabledVideoTrackCount = nil
        actualVideoTrackDecodable = nil
        actualVideoTrackFormat = nil
        enabledMissingVideoTrack = false
        switchedFromNative = false
        mpvErrorCode = nil
        mpvUsesHardware = false
        mpvDroppedFrames = nil
        mpvHardwareFormat = nil
        mpvProjectingVideoPlanes = false
        mpvSurfaceSize = nil
        lastMPVTimelineUpdate = 0
        lastMPVMetricsUpdate = 0
        mpvDecodedSize = nil
        mpvFramesPerSecond = nil
        mpvMeasuredBitrate = nil
        mpvHDRTransfer = nil
        mpvDisplaySupportsEDR = false
        mpvWarningCounts = nil
        mpvPaused = true
        mpvBuffering = false
        mpvCanSeek = false
        mpvSeekError = nil
        mpvSeekTimedOut = false
        directErrorCode = nil
        panoramaDiagnostics = nil
        itemReachedReady = false
        position = resume.isFinite ? max(0, resume) : 0
        duration = Double(max(0, input.route.source.runtimeTicks ?? 0)) / 10_000_000
        lastReport = ProcessInfo.processInfo.systemUptime
        isPlaying = shouldPlay && allowsPlaybackInCurrentScene && !isAudioInterrupted
        resumeAfterInactive = shouldPlay && !isPlaying && !isAudioInterrupted && scenePhase != .active
        pendingResume = position
        if input.route.url.isFileURL {
            guard !Task.isCancelled else { close(); return }
            localFileAccess = LocalPlaybackFileAccess(input.route.url)
            synchronizeTranslationSource()
            beginPlayback(input, url: input.route.url)
            return
        }
        guard let authorization = input.authorization else {
            fail(.relayStartup, error: nil)
            return
        }
        let relayID = UUID()
        self.relayID = relayID
        let relay = MediaRelay(authorization: authorization, mode: input.route.mode,
                               allowsExternalMediaRedirects: input.allowsExternalMediaRedirects) { [weak self] failure in
            Task { @MainActor in
                guard let self, self.relayID == relayID else { return }
                self.recordRelayFailure(failure)
            }
        }
        relay.setByteCaptureEnabled(aiTranslation.enabled)
        self.relay = relay
        do {
            let localURL = try await relay.start(with: input.route.url)
            try Task.checkCancellation()
            guard generation == transportGeneration else { return }
            trace.record(.relayReady)
            beginPlayback(input, url: localURL)
        } catch is CancellationError {
            if generation == transportGeneration { close() }
        } catch {
            guard generation == transportGeneration else { return }
            fail(.relayStartup, error: error)
        }
    }

    private func beginPlayback(_ input: PlaybackInput, url: URL) {
        localMediaURL = url
        observeAudioLifecycle(generation: transportGeneration)
        observeMemoryPressure()
        if isPlaying {
            do { try audioLifecycle.activate() }
            catch { fail(.audioSession, error: error); return }
        }
        switch PlaybackEngineSelection.engine(for: input.route, settings: vrSettings, subtitles: subtitles.preferences) {
        case .directMetal: startDirectMetal(at: position)
        case .mpv: startMPV(at: position)
        case .avPlayer: startAVPlayer(at: position, url: url)
        }
    }

    private func startAVPlayer(at playhead: Double, url: URL) {
        status = .loading
        pendingResume = playhead
        itemReachedReady = false
        nativeCanSeek = url.isFileURL
        nativeAdvancing = false
        player.allowsExternalPlayback = !url.isFileURL && !vrSettings.requiresProjection
        let item: AVPlayerItem
        if url.isFileURL {
            let asset = AVURLAsset(url: url, options: [
                AVURLAssetReferenceRestrictionsKey: NSNumber(value: AVAssetReferenceRestrictions.forbidAll.rawValue)
            ])
            item = AVPlayerItem(asset: asset)
        } else {
            item = AVPlayerItem(url: url)
        }
        if vrSettings.requiresProjection { synchronizeVideoOutput(on: item) }
        player.replaceCurrentItem(with: item)
        observe(item, generation: transportGeneration)
    }

    private func synchronizeEngineForProjection() {
        defer { synchronizeVideoOutput() }
        guard let input = currentInput, let localMediaURL, !isPictureInPictureActive,
              itemReachedReady, status == .ready || status == .buffering else { return }
        if localMediaURL.isFileURL {
            let active: PlaybackEngineSelection.Engine = if isExternalPlayback { .mpv }
                else if directMetalPlayback != nil { .directMetal } else { .avPlayer }
            let tracks = currentTrackSelection()
            var preferred = PlaybackEngineSelection.engine(for: input.route, settings: vrSettings,
                                                           subtitles: subtitles.preferences, tracks: tracks)
            // 原生引擎在这个文件上失败过，或导入的字幕正由 mpv 渲染，改投影时不再切回去。
            if switchedFromNative || importedNativeSubtitle != nil { preferred = .mpv }
            guard preferred != active else { return }
            let playhead = sliderPosition
            preserveTrackSelection()
            prepareEngineReplacement()
            detachNativePlayer()
            stopDirectMetal()
            stopMPV()
            isExternalPlayback = false
            switch preferred {
            case .directMetal: startDirectMetal(at: playhead)
            case .mpv: startMPV(at: playhead)
            case .avPlayer:
                resetVideoOutput()
                startAVPlayer(at: playhead, url: localMediaURL)
            }
            return
        }
        guard !isExternalPlayback else { return }
        let preferred = PlaybackEngineSelection.engine(for: input.route, settings: vrSettings, subtitles: subtitles.preferences)
        if preferred == .directMetal, directMetalPlayback == nil {
            preserveTrackSelection()
            prepareEngineReplacement()
            detachNativePlayer()
            startDirectMetal(at: position)
        } else if preferred == .avPlayer, directMetalPlayback != nil {
            preserveTrackSelection()
            prepareEngineReplacement()
            stopDirectMetal()
            resetVideoOutput()
            startAVPlayer(at: position, url: localMediaURL)
        }
        if player.currentItem != nil { player.allowsExternalPlayback = !vrSettings.requiresProjection }
    }

    private func prepareEngineReplacement() {
        trace.record(.engineChanged)
        transportGeneration += 1
        seekGeneration += 1
        seeking = false
        pendingSeekTarget = nil
        seekID = nil
        subtitleTask?.cancel()
        subtitleTask = nil
        tracksTask?.cancel()
        tracksTask = nil
        colorProbeTask?.cancel()
        colorProbeTask = nil
        observeAudioLifecycle(generation: transportGeneration)
    }

    private func observe(_ item: AVPlayerItem, generation: Int) {
        let identity = ObjectIdentifier(item)
        statusObservation = item.observe(\.status, options: [.initial, .new]) { [weak self] _, _ in
            Task { @MainActor in
                guard let self, self.isCurrentAVItem(identity, generation: generation) else { return }
                self.itemStatusChanged(generation: generation)
            }
        }
        timeControlObservation = player.observe(\.timeControlStatus, options: [.new]) { [weak self] _, _ in
            Task { @MainActor in
                guard let self, self.isCurrentAVItem(identity, generation: generation) else { return }
                self.updateTimeControl()
            }
        }
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.25, preferredTimescale: 600), queue: .main) { [weak self] time in
            Task { @MainActor in
                guard let self, self.isCurrentAVItem(identity, generation: generation) else { return }
                self.updateTiming(time.seconds)
            }
        }
        let center = NotificationCenter.default
        notifications = [
            center.addObserver(forName: AVPlayerItem.didPlayToEndTimeNotification, object: item, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    guard let self, self.isCurrentAVItem(identity, generation: generation) else { return }
                    self.status = .ended
                    self.isPlaying = false
                    self.updateTiming(self.player.currentTime().seconds)
                    if self.panoramaPresentation == .waiting { self.finishPanoramaWithFailure(.noFrame) }
                    if !self.nativeVideoReady { self.nativeVideoTimedOut = true }
                    self.reportPlaybackStopped()
                    self.deactivateAudio()
                }
            },
            center.addObserver(forName: AVPlayerItem.failedToPlayToEndTimeNotification, object: item, queue: .main) { [weak self] notice in
                let error = notice.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? any Error
                Task { @MainActor in
                    guard let self, self.isCurrentAVItem(identity, generation: generation) else { return }
                    self.handleNativeFailure(error)
                }
            },
            center.addObserver(forName: AVPlayerItem.playbackStalledNotification, object: item, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    guard let self, self.isCurrentAVItem(identity, generation: generation), self.isPlaying else { return }
                    self.status = .buffering
                }
            },
            center.addObserver(forName: AVPlayerItem.mediaSelectionDidChangeNotification, object: item, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    guard let self, self.isCurrentAVItem(identity, generation: generation) else { return }
                    self.refreshTrackSelection()
                }
            }
        ]
    }

    private func isCurrentAVItem(_ identity: ObjectIdentifier, generation: Int) -> Bool {
        generation == transportGeneration && player.currentItem.map(ObjectIdentifier.init) == identity
    }

    private func observeAudioLifecycle(generation: Int) {
        audioLifecycle.observe { [weak self] event in
            guard let self, generation == self.transportGeneration else { return }
            switch event {
            case .interruptionBegan, .interruptionEnded:
                self.audioInterrupted(event)
            case .disconnectedOutput:
                self.trace.record(.audioDisconnected)
                self.resumeAfterInactive = false
                self.interruptedWhilePlaying = false
                self.pause()
            case .servicesReset:
                self.trace.record(.audioServicesReset)
                self.audioLifecycle.invalidateActivation()
                self.aiTranslation.setAudioInterrupted(true)
                if self.hasDirectMetalPlayback, let url = self.localMediaURL {
                    self.reloadAfterRelayMoved(to: url, shouldResume: self.isPlaying)
                    return
                }
                self.mpvPlayback?.reloadAudio()
                if self.isPlaying { self.activatePlayback() }
            }
        }
    }

    private func observeMemoryPressure() {
        if let memoryObserver { NotificationCenter.default.removeObserver(memoryObserver) }
        memoryObserver = NotificationCenter.default.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification,
                                                               object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.trace.record(.memoryWarning)
                self?.mpvPlayback?.setProperty("demuxer-max-bytes", "64MiB")
                self?.mpvPlayback?.setProperty("demuxer-max-back-bytes", "16MiB")
                self?.directMetalPlayback?.constrainMemory()
                self?.relay?.audioLookaheadCache?.shrink()
            }
        }
    }

    private func itemStatusChanged(generation: Int) {
        guard generation == transportGeneration, let item = player.currentItem else { return }
        switch item.status {
        case .readyToPlay:
            itemReachedReady = true
            synchronizeTranslationSource()
            self.trace.record(.engineOpened)
            installNativeSubtitleOutput(on: item)
            guard let resume = pendingResume else { return }
            pendingResume = nil
            let mediaDuration = item.duration.seconds
            if mediaDuration.isFinite, mediaDuration > 0 { duration = mediaDuration }
            updateNativeSeekability(item)
            synchronizeVideoOutput()
            detectStreamRange(for: item, generation: generation)
            if currentInput?.waitForRequestedNativeTracks == true, currentInput?.route.mode == .directPlay {
                loadTrackGroups(from: item, generation: generation) { [weak self] in self?.initialPlayback(from: resume) }
            } else {
                initialPlayback(from: resume)
                if generation == transportGeneration { loadTrackGroups(from: item, generation: generation) }
            }
        case .failed:
            handleNativeFailure(item.error)
        case .unknown:
            break
        @unknown default:
            fail(.playerState, error: item.error)
        }
    }

    private func initialPlayback(from resume: Double) {
        guard status == .loading || status == .buffering else { return }
        let generation = transportGeneration
        status = .ready
        synchronizeEngineForProjection()
        guard generation == transportGeneration else { return }
        if resume > 0.1 {
            seekInternal(to: resume, precise: currentInput?.preciseStart == true) { [weak self] in self?.activatePlayback() }
        } else {
            activatePlayback()
        }
    }

    private func activatePlayback() {
        guard status != .failed else { return }
        if isPlaying {
            do {
                try audioLifecycle.activate()
                aiTranslation.setAudioInterrupted(false)
                activeEngine.resume(at: rate)
            } catch {
                fail(.audioSession, error: error)
                return
            }
        }
        if !didReportStart {
            let tracks = currentTrackSelection()
            emit(.started(seconds: position, isPaused: !isPlaying, tracks: tracks))
            didReportStart = true
            lastReportedTracks = tracks
        }
    }

    private func updateTimeControl() {
        nativeAdvancing = player.timeControlStatus == .playing
        defer { synchronizeTranslationClock() }
        guard status == .ready || status == .buffering else { return }
        if isPictureInPictureActive {
            switch player.timeControlStatus {
            case .playing, .waitingToPlayAtSpecifiedRate: if !isPlaying { isPlaying = true }
            case .paused:
                resumeAfterInactive = false
                if isPlaying { isPlaying = false }
            @unknown default: break
            }
        }
        status = isPlaying && player.timeControlStatus == .waitingToPlayAtSpecifiedRate ? .buffering : .ready
    }

    private func updateNativeSeekability(_ item: AVPlayerItem) {
        let supported = localMediaURL?.isFileURL == true || item.seekableTimeRanges.contains { range in
            let seconds = range.timeRangeValue.duration.seconds
            return seconds.isFinite && seconds > 0
        }
        if nativeCanSeek != supported { nativeCanSeek = supported }
    }

    private func updateTiming(_ seconds: Double) {
        guard let item = player.currentItem, pendingResume == nil, status != .loading else { return }
        updateNativeSeekability(item)
        let itemDuration = item.duration.seconds
        if itemDuration.isFinite, itemDuration > 0 { duration = itemDuration }
        if !seeking, seconds.isFinite {
            position = max(0, seconds)
            if !nativeCues.isEmpty {
                let target = position - subtitles.preferences.delaySeconds
                lastNativeSubtitleText = nativeCues.last { $0.time <= target }?.text ?? ""
            }
        }
        subtitleText = subtitles.text(at: position, engineText: lastNativeSubtitleText)
        let clockAdvancing = !seeking && scenePhase == .active && player.timeControlStatus == .playing
        if panoramaPresentation == .waiting, frameDeadline.reached(playhead: seconds, isPlaying: clockAdvancing) {
            recoverPanorama(.noFrame)
            if isExternalPlayback { return }
        }
        if !nativeVideoReady, !nativeVideoTimedOut,
           nativeVideoDeadline.reached(playhead: seconds, isPlaying: clockAdvancing) {
            nativeVideoTimedOut = true
            if let relay { captureRelayEvidence(from: relay) }
            if !vrSettings.requiresProjection, switchFromNativeToMPV() { return }
        }
        let containing = item.loadedTimeRanges.lazy.map(\.timeRangeValue).first {
            $0.start.seconds <= seconds && CMTimeRangeGetEnd($0).seconds >= seconds
        }
        if let containing {
            let endpoint = CMTimeRangeGetEnd(containing).seconds
            bufferedPosition = endpoint.isFinite ? endpoint : position
        } else {
            bufferedPosition = position
        }
        let now = ProcessInfo.processInfo.systemUptime
        if didReportStart, isPlaying, now - lastReport >= 10 { sendProgress() }
    }

    private func handleNativeFailure(_ error: (any Error)?) {
        let codes = PlaybackSystemErrorCode.chain(for: error)
        if let first = codes.first, first.category == "AVFoundation" || first.category == "Core Media",
           !codes.contains(where: { $0.category == "URLSession" }), switchFromNativeToMPV() {
            for code in codes where !systemErrors.contains(code) { systemErrors.append(code) }
            return
        }
        fail(itemReachedReady ? .reading : .opening, error: error)
    }

    @discardableResult
    private func switchFromNativeToMPV(allowCompatibilityRoute: Bool = false) -> Bool {
        guard status != .failed,
              PlaybackEngineSelection.canSwitchToMPV(permitted: currentInput?.route.mode == .directPlay || allowCompatibilityRoute,
                                                     usingMPV: isExternalPlayback, switchedBefore: switchedFromNative,
                                                     hasVideo: videoTrackCount != 0, relayHadIssue: primaryRelayFailure != nil,
                                                     localURLAvailable: localMediaURL != nil) else { return false }
        switchedFromNative = true
        let playhead = sliderPosition
        preserveTrackSelection()
        prepareEngineReplacement()
        detachNativePlayer()
        stopDirectMetal()
        startMPV(at: playhead)
        return true
    }

    private func startDirectMetal(at playhead: Double) {
        guard let input = currentInput, let localMediaURL else { return }
        let route = input.route
        let subtitle = pendingReplacementTracks?.subtitleStreamIndex ?? route.subtitleStreamIndex ?? route.source.defaultSubtitleStreamIndex
        let embedded = subtitle.flatMap { index in route.source.subtitleStreams.first { $0.index == index && !$0.isExternal } }
        guard let engine = NativeVRPlayback(url: localMediaURL, position: playhead,
                audioIndex: pendingReplacementTracks?.audioStreamIndex ?? route.audioStreamIndex ?? route.source.defaultAudioStreamIndex,
                subtitleIndex: importedNativeSubtitle != nil || subtitles.hasSidecar ? nil : embedded?.index,
                preciseStart: input.preciseStart) else {
            startMPV(at: playhead)
            return
        }
        let generation = transportGeneration
        status = .loading
        itemReachedReady = false
        pendingResume = nil
        resetVideoOutput()
        panoramaPresentation = .waiting
        directMetalPlayback = engine
        let vr = VRStateController.shared
        let view = vr.hasView ? vr.currentView(settings: vrSettings) : nil
        vr.directViewport = engine.viewport
        if let view, vrSettings.projection != .flat { vr.restore(view, settings: vrSettings) }
        directVideoNeedsForegroundReopen = scenePhase == .background
        let audioOnly = scenePhase == .background && backgroundAudioEnabled && !isPictureInPictureActive
        engine.setVideoEnabled(!audioOnly)
        engine.setAudioDelay(audioDelay)
        engine.setSpeechEnhancement(speechEnhancement)
        engine.setSubtitleDelay(subtitles.preferences.delaySeconds)
        applyOriginalVolume()
        engine.startEvents { [weak self, weak engine] snapshot in
            guard let self, let engine, self.directMetalPlayback === engine, self.transportGeneration == generation else { return }
            self.sampleDirectMetal(snapshot)
        }
    }

    private func sampleDirectMetal(_ snapshot: NativeVRPlayback.Snapshot) {
        if let failure = snapshot.failure {
            directErrorCode = failure
            if !switchFromNativeToMPV() { fail(itemReachedReady ? .reading : .opening, error: nil) }
            return
        }
        guard status != .ended, let media = snapshot.media else { return }
        if !directMetadataLoaded {
            directMetadataLoaded = true
            videoTrackCount = 1
            directTracks = media.tracks
            directCanSeek = media.info.seekable
            directVideoFPS = media.info.framesPerSecond
            audioOptions = media.tracks.filter { $0.kind == VA_NATIVE_VR_AUDIO }.map { PlaybackTrack(id: $0.id, title: $0.title) }
            subtitleOptions = media.tracks.filter { $0.kind == VA_NATIVE_VR_SUBTITLE }.map { PlaybackTrack(id: $0.id, title: $0.title) }
                + sidecarSubtitleOptions
            canDisableSubtitle = !subtitleOptions.isEmpty
            if media.info.duration.isFinite, media.info.duration > 0 { duration = media.info.duration }
            let format = media.info.embeddedVRFormat
            automaticVRFormat = format.refining(automaticVRFormat,
                nameIndicatesUnsupportedProjection: currentInput?.nameIndicatesUnsupportedProjection == true)
            if manualVRFormat == nil { applyVRFormat(automaticVRFormat) }
            guard hasDirectMetalPlayback else { return }
            if format.projection == nil || format.stereo == nil { probeRelayContainerFormat() }
        }
        if let request = snapshot.request, request != directRequest {
            directRequest = request
            selectedAudioID = directTracks.first { $0.index == request.audioIndex }?.id
            if !explicitlyDisabledSubtitles, !subtitles.hasSidecar, activeExternalSubtitleIndex == nil {
                selectedSubtitleID = directTracks.first { $0.index == request.subtitleIndex }?.id
            }
        }
        if let request = snapshot.request {
            let value = !snapshot.ready && (seeking || !itemReachedReady) ? position : max(0, snapshot.position)
            if position != value { position = value }
            if abs(bufferedPosition - snapshot.bufferedPosition) >= 0.15 { bufferedPosition = snapshot.bufferedPosition }
            if directDroppedFrames != snapshot.droppedFrames { directDroppedFrames = snapshot.droppedFrames }
            if directHDR != snapshot.hdr { directHDR = snapshot.hdr }
            let original = explicitlyDisabledSubtitles || request.subtitleIndex < 0 ? "" : snapshot.subtitle
            lastNativeSubtitleText = original
            let text = subtitles.text(at: value, engineText: original)
            if subtitleText != text { subtitleText = text }
        }
        if snapshot.ended, !seeking {
            if duration > 0 { position = duration }
            status = .ended
            isPlaying = false
            directMetalPlayback?.setPaused(true)
            reportPlaybackStopped()
            deactivateAudio()
            return
        }
        if !itemReachedReady, snapshot.ready {
            itemReachedReady = true
            status = .ready
            self.trace.record(.engineOpened)
            loadSelectedExternalSubtitle()
            pendingReplacementTracks = nil
            activatePlayback()
            synchronizeTranslationSource()
        } else if itemReachedReady {
            let next: PlaybackStatus = snapshot.ready || !isPlaying ? .ready : .buffering
            if status != next { status = next }
        }
        if panoramaPresentation == .waiting, snapshot.hasVideoFrame, itemReachedReady, scenePhase == .active {
            let now = ProcessInfo.processInfo.systemUptime
            if let deadline = directPresentationDeadline, now >= deadline {
                if !switchFromNativeToMPV() { finishPanoramaWithFailure(.noFrame) }
                return
            }
            if directPresentationDeadline == nil { directPresentationDeadline = now + 3 }
        } else {
            directPresentationDeadline = nil
        }
        if seeking, snapshot.ready {
            seeking = false
            aiTranslation.seek(to: position)
            pendingSeekTarget = nil
            self.trace.record(.seekCompleted)
            let complete = finishDirectSeek
            finishDirectSeek = nil
            synchronizeTranslationClock()
            complete?()
        }
        if itemReachedReady, didReportStart, !seeking,
           currentTrackSelection() != lastReportedTracks || (isPlaying && ProcessInfo.processInfo.systemUptime - lastReport >= 10) {
            sendProgress()
        }
    }

    func directMetalEvent(_ event: PanoramaSurfaceEvent, playback: NativeVRPlayback, generation: Int) {
        guard generation == transportGeneration, directMetalPlayback === playback, status != .failed else { return }
        switch event {
        case .frameDisplayed:
            panoramaPresentation = .displayed
            self.trace.record(.framePresented)
        case let .issue(issue):
            if !switchFromNativeToMPV() { finishPanoramaWithFailure(issue) }
        case let .diagnostics(snapshot): panoramaDiagnostics = snapshot
        case let .displaySupportsEDR(support): displaySupportsEDR = support
        }
    }

    private func stopDirectMetal() {
        if let directMetalPlayback {
            let vr = VRStateController.shared
            if vr.directViewport === directMetalPlayback.viewport {
                let view = vr.currentView(settings: vrSettings)
                vr.directViewport = nil
                if vrSettings.projection != .flat { vr.restore(view, settings: vrSettings) }
            }
            directMetalPlayback.close()
        }
        directMetalPlayback = nil
        directMetadataLoaded = false
        directCanSeek = false
        directTracks = []
        directRequest = nil
        pendingSeekTarget = nil
        directVideoNeedsForegroundReopen = false
        finishDirectSeek = nil
        directDroppedFrames = 0
        directVideoFPS = 0
        directHDR = false
        directPresentationDeadline = nil
    }

    private func preserveTrackSelection() {
        guard itemReachedReady else { return }
        pendingReplacementTracks = currentTrackSelection()
        requestedExternalSubtitleOnEngineChange = activeExternalSubtitleIndex
        importedSubtitleOnEngineChange = importedNativeSubtitle
    }

    private func startMPV(at playhead: Double) {
        status = .loading
        pendingResume = playhead
        itemReachedReady = false
        mpvTracks = []
        resetVideoOutput()
        panoramaPresentation = .waiting
        isExternalPlayback = true
        if let relay { captureRelayEvidence(from: relay) }
    }

    func attachMPVSurface(_ layer: MPVMetalLayer, generation: Int, projection: MPVProjection,
                          displayFPS: Int, extendedDisplay: Bool, wideDisplay: Bool) {
        guard generation == transportGeneration, isExternalPlayback, status == .loading,
              mpvPlayback == nil, let localMediaURL, let resume = pendingResume else { return }
        guard let shader = Bundle.main.url(forResource: "PanoramaGPU", withExtension: "glsl") else {
            fail(.externalOpening, error: nil)
            return
        }
        pendingResume = nil
        layer.observeFirstPresentation { [weak self] size in
            Task { @MainActor in
                guard let self, self.transportGeneration == generation, self.mpvPlayback != nil,
                      self.status != .failed else { return }
                self.mpvSurfaceSize = size
                self.panoramaPresentation = .displayed
                self.trace.record(.framePresented)
                self.probeRelayContainerFormat(includeMatroska: true)
                if let relay = self.relay { self.captureRelayEvidence(from: relay) }
            }
        }
        do {
            let playback = try MPVPlayback(localURL: localMediaURL, resume: resume, rate: rate,
                                           stream: currentInput?.route.source.videoStream, layer: layer,
                                           shader: shader, projection: projection, startingDisplayFPS: displayFPS,
                                           extendedDisplay: extendedDisplay, wideDisplay: wideDisplay,
                                           preciseStart: currentInput?.preciseStart == true)
            mpvPlayback = playback
            applyOriginalVolume()
            if audioDelay != 0, audioDelay.isFinite { playback.setProperty("audio-delay", String(audioDelay)) }
            if speechEnhancement { playback.setSpeechEnhancement(true) }
            playback.startEvents { [weak self] playback in
                guard let self, self.transportGeneration == generation, self.mpvPlayback === playback else { return }
                self.sampleMPV(playback)
            }
        } catch {
            mpvErrorCode = (error as? MPVPlayback.Failure)?.code
            fail(.externalOpening, error: nil)
        }
    }

    func updateMPVProjection(_ projection: MPVProjection, generation: Int, timestamp: CFTimeInterval) {
        guard generation == transportGeneration else { return }
        mpvPlayback?.updateProjection(projection, playing: isPlaying, timestamp: timestamp)
    }

    func resizeMPVSurface(to size: CGSize, generation: Int) {
        guard generation == transportGeneration else { return }
        mpvPlayback?.resizeSurface(to: size)
    }

    func updateMPVRefreshRate(_ fps: Int, generation: Int) {
        guard generation == transportGeneration else { return }
        mpvPlayback?.setDisplayRefreshRate(fps)
    }

    func updateMPVDisplay(extended: Bool, wideGamut: Bool, generation: Int) {
        guard generation == transportGeneration else { return }
        mpvDisplaySupportsEDR = extended
        mpvPlayback?.setDisplay(extended: extended, wideGamut: wideGamut)
    }

    private func sampleMPV(_ playback: MPVPlayback, force: Bool = false) {
        let snapshot = playback.sample()
        let previous = lastMPVSnapshot
        guard force || previous != snapshot || snapshot.seekCompleted || snapshot.seekError != nil
                || snapshot.subtitleError != nil else { return }
        lastMPVSnapshot = snapshot
        if let code = snapshot.errorCode {
            mpvErrorCode = code
            fail(itemReachedReady ? .reading : .externalOpening, error: nil)
            return
        }
        if let seconds = snapshot.duration, seconds > 0, duration != seconds { duration = seconds }
        let now = ProcessInfo.processInfo.systemUptime
        let previousPosition = position
        if let seconds = snapshot.position, seconds.isFinite, snapshot.seekError == nil, !snapshot.seeking || snapshot.seekCompleted,
           snapshot.seekCompleted || snapshot.seekError != nil || previous?.paused != snapshot.paused
               || now - lastMPVTimelineUpdate >= 0.1 {
            if position != max(0, seconds) { position = max(0, seconds) }
            lastMPVTimelineUpdate = now
        }
        if mpvPaused != snapshot.paused { mpvPaused = snapshot.paused; synchronizeTranslationClock() }
        if mpvBuffering != snapshot.buffering { mpvBuffering = snapshot.buffering }
        if mpvCanSeek != snapshot.canSeek { mpvCanSeek = snapshot.canSeek }
        let seeking = snapshot.loaded && snapshot.seeking && !mpvSeekTimedOut
        let seekChanged = isSeekingMPV != seeking || snapshot.seekCompleted || snapshot.seekError != nil
        if seekChanged || now - lastMPVMetricsUpdate >= 0.25 {
            lastMPVMetricsUpdate = now
            let buffered = position + (seeking ? 0 : max(0, snapshot.cacheDuration))
            if seekChanged || abs(bufferedPosition - buffered) >= 0.25 { bufferedPosition = buffered }
            if Self.changed(mpvFramesPerSecond, snapshot.framesPerSecond, by: 0.25) { mpvFramesPerSecond = snapshot.framesPerSecond }
            if Self.changed(mpvMeasuredBitrate, snapshot.bitrate, by: 50_000) { mpvMeasuredBitrate = snapshot.bitrate }
        }
        let completedSeek = snapshot.seekCompleted ? finishMPVSeek : nil
        if snapshot.seekCompleted || snapshot.seekError != nil {
            finishMPVSeek = nil
            mpvSeekDeadline?.cancel()
            mpvSeekDeadline = nil
            if snapshot.seekCompleted { self.trace.record(.seekCompleted) }
            let hadSeek = mpvSeekTarget != nil
            mpvSeekTarget = nil
            if hadSeek { aiTranslation.seek(to: position) }
            if let relay { captureRelayEvidence(from: relay) }
        }
        if isSeekingMPV != seeking { isSeekingMPV = seeking }
        else if snapshot.seekCompleted || snapshot.seekError != nil { synchronizeTranslationClock() }
        if let code = snapshot.seekError { mpvSeekError = code; trace.record(.seekFailed) }
        if snapshot.ended {
            completedSeek?()
            if duration > 0 { position = duration }
            status = .ended
            isPlaying = false
            if panoramaPresentation == .waiting { finishPanoramaWithFailure(.noFrame) }
            reportPlaybackStopped()
            stopMPV()
            deactivateAudio()
            return
        }
        guard snapshot.loaded else { return }
        let becameReady = !itemReachedReady
        if becameReady {
            itemReachedReady = true
            self.trace.record(.engineOpened)
            status = .ready
            if let route = currentInput?.route {
                trackSelectionNotice = playback.applyRequestedTracks(route)
                if let pendingReplacementTracks {
                    if let index = pendingReplacementTracks.audioStreamIndex,
                       let track = snapshot.tracks.first(where: { $0.type == "audio" && $0.streamIndex == index }) {
                        playback.selectAudio(track.id)
                    }
                    if let index = pendingReplacementTracks.subtitleStreamIndex,
                       requestedExternalSubtitleOnEngineChange == nil {
                        playback.selectSubtitle(snapshot.tracks.first { $0.type == "sub" && $0.streamIndex == index }?.id)
                    }
                }
                loadSelectedExternalSubtitle()
                pendingReplacementTracks = nil
            }
            if let importedSubtitleOnEngineChange {
                self.importedSubtitleOnEngineChange = nil
                explicitlyDisabledSubtitles = false
                playback.addSubtitle(importedSubtitleOnEngineChange)
            }
        }
        let tracksChanged = mpvTracks != snapshot.tracks
        if tracksChanged {
            mpvTracks = snapshot.tracks
            audioOptions = mpvTracks.filter { $0.type == "audio" }.map(\.option)
            subtitleOptions = mpvTracks.filter { $0.type == "sub" && ($0.externalPath == nil || $0.streamIndex == nil) }.map(\.option)
                + sidecarSubtitleOptions
            canDisableSubtitle = !subtitleOptions.isEmpty
        }
        if selectedAudioID != snapshot.selectedAudio { selectedAudioID = snapshot.selectedAudio }
        let subtitleChanged = tracksChanged || previous?.selectedSubtitle != snapshot.selectedSubtitle
        if subtitleChanged {
            let activeSidecar = mpvTracks.first { $0.type == "sub" && $0.id == snapshot.selectedSubtitle && $0.externalPath != nil }
            activeExternalSubtitleIndex = activeSidecar?.streamIndex
            if subtitles.hasSidecar, importedSidecarTitle != nil, activeSidecar == nil, snapshot.selectedSubtitle == nil {
                selectedSubtitleID = Self.localSidecarTrackID
            } else {
                selectedSubtitleID = activeExternalSubtitleIndex.map(Self.externalSubtitleID) ?? snapshot.selectedSubtitle
            }
        }
        if becameReady || subtitleChanged || position != previousPosition || previous?.subtitleText != snapshot.subtitleText {
            updateMPVSubtitle(snapshot.subtitleText)
        }
        if snapshot.subtitleError != nil { trackSelectionNotice = "当前字幕未能加载。" }
        if videoTrackCount != snapshot.videoTrackCount { videoTrackCount = snapshot.videoTrackCount }
        if mpvUsesHardware != snapshot.hardwareDecode { mpvUsesHardware = snapshot.hardwareDecode }
        if mpvDroppedFrames != snapshot.droppedFrames { mpvDroppedFrames = snapshot.droppedFrames }
        if mpvHardwareFormat != snapshot.hardwareFormat { mpvHardwareFormat = snapshot.hardwareFormat }
        if mpvProjectingVideoPlanes != snapshot.projectingVideoPlanes { mpvProjectingVideoPlanes = snapshot.projectingVideoPlanes }
        if mpvHDRTransfer != snapshot.hdrTransfer { mpvHDRTransfer = snapshot.hdrTransfer }
        if snapshot.decoderWarnings + snapshot.audioWarnings + snapshot.videoWarnings > 0,
           previous?.decoderWarnings != snapshot.decoderWarnings || previous?.audioWarnings != snapshot.audioWarnings
            || previous?.videoWarnings != snapshot.videoWarnings {
            mpvWarningCounts = "mpv 警告 · 解码 \(snapshot.decoderWarnings) · 音频 \(snapshot.audioWarnings) · 视频输出 \(snapshot.videoWarnings)"
        }
        if let width = snapshot.decodedWidth, let height = snapshot.decodedHeight, width > 0, height > 0,
           previous?.decodedWidth != width || previous?.decodedHeight != height {
            mpvDecodedSize = "\(width) × \(height)"
        }
        if let stereo = snapshot.stereo {
            let aspect: Double? = if let width = snapshot.decodedWidth, let height = snapshot.decodedHeight,
                                      width > 0, height > 0 { Double(width) / Double(height) } else { nil }
            let format = EmbeddedVRVideoFormat(projection: nil, stereo: stereo, eyeSwap: snapshot.reversedStereo, aspect: aspect)
                .refining(automaticVRFormat, nameIndicatesUnsupportedProjection: false)
            if format != automaticVRFormat {
                automaticVRFormat = format
                if manualVRFormat == nil { applyVRFormat(format) }
            }
        }
        // 认出立体格式后本机文件可能当场换到原生引擎，旧引擎这次回调到此为止。
        guard mpvPlayback === playback else { return }
        if becameReady { activatePlayback() }
        if becameReady || tracksChanged { synchronizeTranslationSource() }
        guard status != .failed else { return }
        let playbackStatus: PlaybackStatus = isPlaying && snapshot.buffering ? .buffering : .ready
        if status != playbackStatus { status = playbackStatus }
#if targetEnvironment(simulator)
        if snapshot.videoConfigured, snapshot.videoTrackCount > 0 { panoramaPresentation = .displayed }
#endif
        if panoramaPresentation == .waiting {
            if snapshot.videoTrackCount == 0 {
                finishPanoramaWithFailure(.noFrame)
            } else if frameDeadline.reached(playhead: position, isPlaying: isPlaying && !snapshot.buffering && !snapshot.seeking) {
                finishPanoramaWithFailure(.noFrame)
            }
        }
        if let completedSeek { completedSeek() }
        else if didReportStart, mpvSeekTarget == nil, currentTrackSelection() != lastReportedTracks
            || (isPlaying && now - lastReport >= 10) { sendProgress() }
    }

    private static func changed(_ previous: Double?, _ current: Double?, by threshold: Double) -> Bool {
        if let previous, let current { return abs(current - previous) >= threshold }
        return previous != current
    }

    private func stopMPV() {
        if let mpvPlayback {
            mpvPlayback.close()
            deactivateAudio()
            audioLifecycle.invalidateActivation()
        }
        finishMPVSeek = nil
        lastMPVSnapshot = nil
        mpvPlayback = nil
        mpvSeekTarget = nil
        isSeekingMPV = false
        mpvSeekDeadline?.cancel()
        mpvSeekDeadline = nil
        externalResources.removeAll()
        mountedSubtitleOptions.removeAll()
        subtitleRenderSettings = nil
        bitmapSubtitleInHeadset = false
    }

    private func emit(_ event: PlaybackEvent) {
        currentInput?.checkpoint?(event, supportsSeeking)
        reporter?.send(event)
    }

    private func sendProgress() {
        guard didReportStart else { return }
        lastReport = ProcessInfo.processInfo.systemUptime
        let tracks = currentTrackSelection()
        emit(.progress(seconds: position, isPaused: !isPlaying, tracks: tracks, duration: duration > 0 ? duration : nil))
        lastReportedTracks = tracks
    }

    private func reportPlaybackStopped() {
        guard didReportStart else { return }
        if changedTracks { rememberTracks(forSeries: false) }
        emit(.stopped(seconds: position, tracks: currentTrackSelection(),
                                duration: duration > 0 ? duration : nil, completed: status == .ended))
        didReportStart = false
    }

    func togglePlayback() {
        guard status == .ready || status == .buffering else { return }
        if isPlaying {
            resumeAfterInactive = false
            pause()
        } else {
            resume()
        }
    }

    private func pause() {
        frameDeadline.reset()
        guard isPlaying else { return }
        isPlaying = false
        PlaybackEngineSuspension.pause.apply(to: activeEngine)
        if status == .buffering { status = .ready }
        sendProgress()
    }

    private func resume() {
        guard allowsPlaybackInCurrentScene, !isAudioInterrupted else { return }
        guard status == .ready || status == .buffering || status == .loading else { return }
        isPlaying = true
        guard status != .loading, !seeking || didReportStart else { return }
        activatePlayback()
        if status != .failed { sendProgress() }
    }

    func setRate(_ newRate: Float) {
        guard newRate.isFinite, (0.5...3).contains(newRate), rate != newRate else { return }
        rate = newRate
        activeEngine.setRate(newRate)
    }

    func skip(_ seconds: Double) { seek(to: sliderPosition + seconds) }

    /// 播完后在原会话里重播。远端条目要换新的播放会话，由播放页走切换流程。
    func replay(from seconds: Double) {
        guard status == .ended else { return }
        seek(to: seconds)
        resume()
    }

    @discardableResult
    func seek(to seconds: Double, precise: Bool = false) -> UUID? {
        guard canSeek, seconds.isFinite else { return nil }
        let id = UUID()
        nativeSeekInterrupted = false
        if status == .ended {
            if isExternalPlayback, mpvPlayback == nil {
                let target = duration > 0 ? min(duration, max(0, seconds)) : max(0, seconds)
                preserveTrackSelection()
                prepareEngineReplacement()
                startMPV(at: target)
                bufferedPosition = target
                subtitleText = ""
                aiTranslation.seek(to: target)
                return id
            }
            status = .ready
        }
        seekInternal(to: seconds, precise: precise, requestID: id) { [weak self] in
            guard let self else { return }
            if self.seekID == id { self.completedSeek = id }
            if self.didReportStart { self.sendProgress() }
            else { self.activatePlayback() }
        }
        return seekID == id && isAwaitingSeek ? id : nil
    }

    private func seekInternal(to seconds: Double, precise: Bool = false, requestID: UUID? = nil, then: @escaping @MainActor @Sendable () -> Void) {
        guard seconds.isFinite else { return }
        let target = duration > 0 ? min(duration, max(0, seconds)) : max(0, seconds)
        if let directMetalPlayback {
            self.trace.record(.seekSubmitted)
            seekID = requestID
            seeking = true
            pendingSeekTarget = target
            bufferedPosition = target
            subtitleText = ""
            finishDirectSeek = then
            directMetalPlayback.seek(to: target, precise: precise)
            synchronizeTranslationClock()
            return
        }
        if let mpvPlayback {
            let result = mpvPlayback.seek(to: target, precise: precise)
            mpvSeekError = result.code < 0 ? result.code : nil
            mpvSeekTimedOut = false
            guard result.code >= 0 else { trace.record(.seekFailed); return }
            self.trace.record(.seekSubmitted)
            seekID = requestID
            frameDeadline.reset()
            subtitleText = ""
            bufferedPosition = position
            mpvSeekTarget = target
            finishMPVSeek = then
            isSeekingMPV = true
            monitorSeekDeadline(mpvPlayback, id: result.id)
            if let relay { captureRelayEvidence(from: relay) }
            return
        }
        seekGeneration += 1
        seekID = requestID
        let revision = seekGeneration
        let transport = transportGeneration
        seeking = true
        frameDeadline.reset()
        subtitleText = ""
        pendingSeekTarget = target
        clearNativeCues()
        self.trace.record(.seekSubmitted)
        let stream = currentInput?.route.source.videoStream
        let highResolution = MPVSeekState.usesKeyframes(width: stream?.width.map { Int64($0) }, height: stream?.height.map { Int64($0) })
        let tolerance: CMTime = highResolution && !precise ? .positiveInfinity : .zero
        player.seek(to: CMTime(seconds: target, preferredTimescale: 600), toleranceBefore: tolerance, toleranceAfter: tolerance) { [weak self] finished in
            Task { @MainActor in
                guard let self, revision == self.seekGeneration, transport == self.transportGeneration else { return }
                let actual = self.player.currentTime().seconds
                self.aiTranslation.seek(to: actual.isFinite ? actual : target)
                self.pendingSeekTarget = nil
                self.seeking = false
                self.trace.record(finished ? .seekCompleted : .seekFailed)
                self.nativeSeekInterrupted = !finished && requestID != nil
                if !finished { self.seekID = nil }
                self.updateTiming(actual)
                self.synchronizeTranslationClock()
                if finished || !self.didReportStart { then() }
            }
        }
    }

    private func monitorSeekDeadline(_ playback: MPVPlayback, id: UInt64) {
        mpvSeekDeadline?.cancel()
        mpvSeekDeadline = Task { [weak self, weak playback] in
            do { try await Task.sleep(for: .seconds(15)) }
            catch { return }
            guard let self, let playback, self.mpvPlayback === playback else { return }
            self.sampleMPV(playback, force: true)
            guard !Task.isCancelled, self.mpvPlayback === playback, playback.expireSeek(id: id) else { return }
            self.mpvSeekDeadline = nil
            self.finishMPVSeek = nil
            self.mpvSeekTimedOut = true
            self.mpvSeekTarget = nil
            self.aiTranslation.seek(to: self.position)
            self.isSeekingMPV = false
            // `position` only follows mpv while a seek is settled; during a seek `time-pos` may be its target.
            self.bufferedPosition = self.position
            self.trace.record(.seekTimedOut)
            self.sendProgress()
        }
    }

    func resetView() {
        resetGeneration += 1
        VRStateController.shared.recenter(generation: resetGeneration)
    }

    func selectProjection(_ projection: VRProjection) {
        var format = VRVideoFormat(settings: vrSettings)
        format.selectProjection(projection)
        if projection == .flat { format.stereo = .mono; format.packing = .automatic }
        setManualFormat(format)
    }

    func selectVR180SideBySide() {
        var format = VRVideoFormat(settings: vrSettings)
        format.selectProjection(.vr180)
        format.stereo = .sideBySide
        format.packing = .full
        setManualFormat(format)
    }

    func selectFisheyeLens(_ lens: VRFisheyeLensProfile) {
        var format = VRVideoFormat(settings: vrSettings)
        let usedRawEyeOrder = format.fisheyeLens?.swapsEyes == true
        format.selectProjection(lens.projection)
        format.fisheyeLens = lens
        format.fisheye = lens.calibration
        let video = currentInput?.route.source.videoStream
        let wideImage: Bool = if let width = video?.width, let height = video?.height, height > 0 {
            Double(width) / Double(height) >= 1.55
        } else { false }
        if lens.swapsEyes || format.stereo == .mono && !format.sourceDeclaresMono && (lens.isDualLens || wideImage) {
            format.stereo = .sideBySide
            format.packing = .full
        }
        if lens.swapsEyes || usedRawEyeOrder { format.eyeSwap = lens.swapsEyes }
        setManualFormat(format)
    }

    func updateFisheyeCalibration(_ calibration: VRFisheyeCalibration) {
        guard vrSettings.projection.isFisheye else { return }
        var format = VRVideoFormat(settings: vrSettings)
        format.fisheye = calibration.constrained
        setManualFormat(format)
    }

    func resetFisheyeCalibration() {
        if let lens = vrSettings.fisheyeLens {
            selectFisheyeLens(lens)
        } else {
            updateFisheyeCalibration(.default(for: vrSettings.projection))
        }
    }

    func selectEyeSwap(_ swapped: Bool) {
        var format = VRVideoFormat(settings: vrSettings)
        format.eyeSwap = swapped
        setManualFormat(format)
    }

    func selectStereo(_ stereo: VRStereoLayout) {
        var format = VRVideoFormat(settings: vrSettings)
        format.stereo = stereo
        format.packing = .automatic
        setManualFormat(format)
    }

    func selectPacking(_ packing: StereoPacking) {
        var format = VRVideoFormat(settings: vrSettings)
        format.packing = packing
        setManualFormat(format)
    }

    func useAutomaticVRFormat() {
        manualVRFormat = nil
        applyVRFormat(automaticVRFormat)
    }

    private func setManualFormat(_ format: VRVideoFormat) {
        manualVRFormat = format
        applyVRFormat(format)
    }

    private func applyVRFormat(_ format: VRVideoFormat) {
        let prior = VRVideoFormat(settings: vrSettings)
        var settings = vrSettings
        format.apply(to: &settings)
        let manuallyChangedView = prior.projection != format.projection
        vrSettings = settings
        if manuallyChangedView { resetView() }
        if settings.requiresProjection, prior != format, case .failed = panoramaPresentation { retryPanorama() }
    }

    func setScenePhase(_ phase: ScenePhase) {
        guard phase != scenePhase else { return }
        let prior = scenePhase
        scenePhase = phase
        defer { synchronizeTranslationClock() }
        let suspension = PlaybackEngineSuspension(backgroundAudio: backgroundAudioEnabled,
                                                   pictureInPicture: isPictureInPictureActive)
        switch phase {
        case .active:
            self.trace.record(.foreground)
            restoreRelayAfterForeground()
        case .inactive:
            if suspension == .pause {
                if prior == .active, isPlaying { resumeAfterInactive = true }
                pause()
            }
        case .background:
            if dialogue.translating {
                dialogue.stop()
                dialogue.issue = "进入后台后已停止字幕翻译，可从已保存的进度继续。"
            }
            self.trace.record(.background)
            if directMetalPlayback != nil { directVideoNeedsForegroundReopen = true }
            if suspension == .pause {
                if isPlaying { resumeAfterInactive = true }
                interruptedWhilePlaying = false
                pause()
                deactivateAudio()
            } else {
                suspension.apply(to: activeEngine)
            }
        @unknown default:
            resumeAfterInactive = false
            pause()
        }
    }

    private func restoreRelayAfterForeground() {
        if currentInput?.route.url.isFileURL == true, status != .failed, status != .ended {
            restoreVideoAfterForeground()
            return
        }
        guard let relay, let previousURL = localMediaURL, status != .failed, status != .ended else {
            let shouldResume = resumeAfterInactive
            resumeAfterInactive = false
            if shouldResume { resume() }
            return
        }
        relayResumeTask?.cancel()
        relayResumeTask = Task { [weak self] in
            do {
                let binding = try await relay.resumeListening()
                guard let self, !Task.isCancelled, self.relay === relay, self.scenePhase == .active else { return }
                if binding.url == previousURL, !binding.reconnected {
                    self.restoreVideoAfterForeground()
                } else {
                    let shouldResume = self.resumeAfterInactive
                    self.resumeAfterInactive = false
                    self.reloadAfterRelayMoved(to: binding.url, shouldResume: shouldResume || self.isPlaying)
                }
            } catch is CancellationError {
                return
            } catch {
                guard let self, !Task.isCancelled, self.relay === relay, self.scenePhase == .active else { return }
                self.fail(.relayStartup, error: error)
            }
        }
    }

    private func restoreVideoAfterForeground() {
        let shouldResume = resumeAfterInactive
        resumeAfterInactive = false
        if directVideoNeedsForegroundReopen, let playback = directMetalPlayback {
            directVideoNeedsForegroundReopen = false
            playback.reopenVideoIfNeeded()
        } else {
            activeEngine.setVideoEnabled(true)
        }
        if shouldResume && !isPlaying { resume() }
    }

    private func reloadAfterRelayMoved(to url: URL, shouldResume: Bool) {
        let playhead = sliderPosition
        let usesMPV = isExternalPlayback
        let usesDirectMetal = hasDirectMetalPlayback
        preserveTrackSelection()
        prepareEngineReplacement()
        detachNativePlayer()
        stopDirectMetal()
        stopMPV()
        resetVideoOutput()
        localMediaURL = url
        isPlaying = shouldResume && allowsPlaybackInCurrentScene && !isAudioInterrupted
        if usesMPV {
            startMPV(at: playhead)
        } else if usesDirectMetal {
            startDirectMetal(at: playhead)
        } else {
            startAVPlayer(at: playhead, url: url)
        }
    }

    private func audioInterrupted(_ event: AudioLifecycleController.Event) {
        switch event {
        case .interruptionBegan:
            interruptedWhilePlaying = isPlaying || resumeAfterInactive
            isAudioInterrupted = true
            resumeAfterInactive = false
            audioLifecycle.invalidateActivation()
            aiTranslation.setAudioInterrupted(true)
            pause()
        case let .interruptionEnded(shouldResume):
            isAudioInterrupted = false
            if interruptedWhilePlaying, shouldResume {
                if !allowsPlaybackInCurrentScene { resumeAfterInactive = true }
                else { resume() }
            }
            interruptedWhilePlaying = false
        default:
            break
        }
    }

    private var primaryRelayFailure: RelayPlaybackFailure? {
        if let throttling = relayFailures.last(where: { $0.stage != .subtitle && $0.reason == .upstreamHTTP(429) }) {
            return throttling
        }
        return relayFailures.last { $0.stage == .source || $0.stage == .playlist }
            ?? relayFailures.last { $0.stage == .segment || $0.stage == .loopback }
    }

    private func recordRelayFailure(_ failure: RelayPlaybackFailure) {
        relayFailures.removeAll { $0 == failure }
        relayFailures.append(failure)
        if relayFailures.count > 8 { relayFailures.removeFirst() }
        if status == .failed, let primaryRelayFailure {
            errorMessage = primaryRelayFailure.message
            return
        }
        if failure.stage != .subtitle {
            switch failure.reason {
            case .externalRedirectDisabled, .upstreamHTTP(429):
                fail(itemReachedReady ? .reading : .opening, error: nil)
            default:
                break
            }
        }
    }

    private func fail(_ phase: PlaybackFailurePhase, error: (any Error)?) {
        guard status != .failed else { return }
        for code in PlaybackSystemErrorCode.chain(for: error) where !systemErrors.contains(code) {
            systemErrors.append(code)
        }
        if let itemError = player.currentItem?.errorLog()?.events.last {
            let domain: String? = itemError.errorDomain
            let code = PlaybackSystemErrorCode(domain: domain ?? "", code: itemError.errorStatusCode)
            if !systemErrors.contains(code) { systemErrors.append(code) }
        }
        transportGeneration += 1
        seekGeneration += 1
        frameDeadline.reset()
        pendingResume = nil
        seeking = false
        pendingSeekTarget = nil
        failureTracks = currentTrackSelection()
        interruptedWhilePlaying = false
        resumeAfterInactive = false
        audioLifecycle.stopObserving()
        failurePhase = phase
        errorMessage = primaryRelayFailure?.message ?? phase.message
        status = .failed
        dialogue.reset()
        isPlaying = false
        reportPlaybackStopped()
        aiTranslation.detach()
        if currentInput?.route.url.isFileURL == true { synchronizeTranslationSource() }
        self.trace.record(.playbackFailed)
        let report = diagnostics
        failureReport = report
        Task { _ = try? await DiagnosticsRecorder.shared.save(report) }
        detachNativePlayer()
        stopDirectMetal()
        stopMPV()
        localFileAccess = nil
        if let relay {
            relay.stop()
            captureRelayEvidence(from: relay)
        }
        relay = nil
        relayID = nil
        relayResumeTask?.cancel()
        relayResumeTask = nil
        subtitleTask?.cancel()
        subtitleTask = nil
        if let memoryObserver { NotificationCenter.default.removeObserver(memoryObserver) }
        memoryObserver = nil
        deactivateAudio()
    }

    private func captureRelayEvidence(from relay: MediaRelay) {
        let generation = transportGeneration
        Task { [weak self] in
            let evidence = await relay.diagnosticEvidence()
            guard let self, generation == self.transportGeneration else { return }
            self.relayEvidence = evidence
        }
    }

    private func releaseTransport(keepTranslationEnabled: Bool = true) {
        aiTranslation.detach(keepEnabled: keepTranslationEnabled)
        aiTranslation.setAudioInterrupted(false)
        transportGeneration += 1
        detachNativePlayer()
        stopDirectMetal()
        stopMPV()
        localFileAccess = nil
        audioLifecycle.stopObserving()
        if let memoryObserver { NotificationCenter.default.removeObserver(memoryObserver) }
        memoryObserver = nil
        isExternalPlayback = false
        subtitleTask?.cancel()
        subtitleTask = nil
        activeExternalSubtitleIndex = nil
        requestedExternalSubtitleOnEngineChange = nil
        importedSubtitleOnEngineChange = nil
        importedNativeSubtitle = nil
        pendingReplacementTracks = nil
        explicitlyDisabledSubtitles = false
        localMediaURL = nil
        mpvTracks = []
        resetVideoOutput()
        relay?.stop()
        relay = nil
        relayID = nil
        relayResumeTask?.cancel()
        relayResumeTask = nil
        isPlaying = false
        bufferedPosition = 0
        pendingResume = nil
        seeking = false
        audioOptions = []
        subtitleOptions = []
        lastReportedTracks = nil
        trackSelectionNotice = nil
        selectedAudioID = nil
        selectedSubtitleID = nil
        canDisableSubtitle = false
        interruptedWhilePlaying = false
        isAudioInterrupted = false
        resumeAfterInactive = false
        deactivateAudio()
    }

    private func detachNativePlayer() {
        tracksTask?.cancel()
        tracksTask = nil
        colorProbeTask?.cancel()
        colorProbeTask = nil
        statusObservation = nil
        timeControlObservation = nil
        if let timeObserver { player.removeTimeObserver(timeObserver) }
        timeObserver = nil
        for observer in notifications { NotificationCenter.default.removeObserver(observer) }
        notifications.removeAll()
        player.pause()
        if let item = player.currentItem, let videoOutput { item.remove(videoOutput) }
        detachSubtitleOutput()
        player.replaceCurrentItem(with: nil)
        streamDynamicRange = .unknown
        nativeTracks = nil
    }

    private func deactivateAudio() {
        audioLifecycle.deactivate()
    }

    func panoramaEvent(_ event: PanoramaSurfaceEvent, generation: Int) {
        guard needsVideoOutput, videoOutputGeneration == generation else { return }
        switch event {
        case .frameDisplayed:
            panoramaPresentation = .displayed
            self.trace.record(.framePresented)
            if isExternalPlayback, let relay { captureRelayEvidence(from: relay) }
        case let .issue(issue):
            if issue == .metalUnavailable || isExternalPlayback || videoOutput != nil { recoverPanorama(issue) }
        case let .diagnostics(details):
            panoramaDiagnostics = details
        case let .displaySupportsEDR(supportsEDR):
            guard displaySupportsEDR != supportsEDR else { return }
            displaySupportsEDR = supportsEDR
            synchronizeVideoOutput()
        }
    }

    func nativeVideoLayerReady(_ ready: Bool, generation: Int) {
        guard generation == transportGeneration, !isExternalPlayback, !hasDirectMetalPlayback else { return }
        if ready {
            if !nativeVideoReady && !needsVideoOutput { self.trace.record(.nativeLayerReady) }
            nativeVideoReady = true
            nativeVideoTimedOut = false
        }
    }

    func retryPanorama() {
        guard !isExternalPlayback, needsVideoOutput, case .failed = panoramaPresentation else { return }
        if hasDirectMetalPlayback, let localMediaURL {
            reloadAfterRelayMoved(to: localMediaURL, shouldResume: isPlaying)
            return
        }
        panoramaPresentation = .waiting
        frameDeadline.reset()
        synchronizeVideoOutput()
    }

    private func recoverPanorama(_ issue: PanoramaRenderIssue) {
        switch issue {
        case .noFrame, .unsupportedFrame, .texture:
            if alternateOutput == nil, let outputBuffer {
                alternateOutput = outputBuffer == .nv12 ? .bgra : .nv12
                synchronizeVideoOutput()
                return
            }
            if switchFromNativeToMPV() { return }
        case .metalUnavailable, .drawable, .command:
            break
        }
        finishPanoramaWithFailure(issue)
    }

    private func finishPanoramaWithFailure(_ issue: PanoramaRenderIssue) {
        if isExternalPlayback || hasDirectMetalPlayback {
            panoramaPresentation = .failed(issue)
            return
        }
        if let item = player.currentItem, let videoOutput { item.remove(videoOutput) }
        resetVideoOutput()
        panoramaPresentation = .failed(issue)
    }

    private func resetVideoOutput() {
        videoOutput = nil
        videoOutputGeneration += 1
        outputBuffer = nil
        alternateOutput = nil
        wantsEDR = false
        panoramaPresentation = .disabled
        frameDeadline.reset()
    }

    private func synchronizeVideoOutput(on suppliedItem: AVPlayerItem? = nil) {
        guard let item = suppliedItem ?? player.currentItem else { return }
        guard needsVideoOutput else {
            if let videoOutput { item.remove(videoOutput) }
            resetVideoOutput()
            return
        }
        guard showsPanoramaSurface, item.status != .failed else { return }
        let sourceRange = currentInput?.route.source.videoStream?.videoRange?.lowercased() ?? ""
        let sourceRangeType = currentInput?.route.source.videoStream?.videoRangeType?.lowercased() ?? ""
        let sourceIsHDR = sourceRange == "hdr" || sourceRangeType.contains("hdr") || sourceRangeType.contains("hlg") || sourceRangeType.contains("dovi")
        let extended = streamDynamicRange.usesExtendedColor(
            displaySupportsEDR: displaySupportsEDR,
            isOriginalHDR: sourceIsHDR,
            canUseOriginalMetadata: currentInput?.route.mode != .transcode
        )
        let needsTenBits = streamDynamicRange.usesExtendedColor(displaySupportsEDR: true, isOriginalHDR: sourceIsHDR,
                                                                canUseOriginalMetadata: currentInput?.route.mode != .transcode)
        let requestedBuffer = alternateOutput ?? (needsTenBits ? .p010 : .nv12)
        wantsEDR = requestedBuffer == .p010 && extended
        if videoOutput == nil || requestedBuffer != outputBuffer {
            if let videoOutput { item.remove(videoOutput) }
            let format: OSType = switch requestedBuffer {
            case .p010: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
            case .nv12: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            case .bgra: kCVPixelFormatType_32BGRA
            }
            let output = AVPlayerItemVideoOutput(pixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: NSNumber(value: format),
                kCVPixelBufferMetalCompatibilityKey as String: true,
                kCVPixelBufferIOSurfacePropertiesKey as String: [String: String]()
            ])
            output.suppressesPlayerRendering = true
            item.add(output)
            videoOutputGeneration += 1
            videoOutput = output
            outputBuffer = requestedBuffer
            panoramaPresentation = .waiting
            frameDeadline.reset()
            if item === player.currentItem, item.status == .readyToPlay, !isPlaying, !seeking,
               scenePhase == .active, position > 0 || didReportStart {
                seekInternal(to: position) {}
            }
        }
    }

    private func clearNativeCues() {
        if let nativeCueObserver { player.removeTimeObserver(nativeCueObserver) }
        nativeCueObserver = nil
        nativeCues.removeAll(keepingCapacity: true)
        lastNativeSubtitleText = ""
    }

    private func scheduleNativeCue() {
        if let nativeCueObserver { player.removeTimeObserver(nativeCueObserver) }
        nativeCueObserver = nil
        let now = player.currentTime().seconds
        guard now.isFinite else { return }
        let target = now - subtitles.preferences.delaySeconds
        if let keep = nativeCues.lastIndex(where: { $0.time < now - 10 }), keep > 0 { nativeCues.removeFirst(keep) }
        lastNativeSubtitleText = nativeCues.last { $0.time <= target + 0.001 }?.text ?? ""
        subtitleText = subtitles.text(at: now, engineText: lastNativeSubtitleText)
        guard let next = nativeCues.first(where: { $0.time > target + 0.001 }) else { return }
        let time = CMTime(seconds: next.time + subtitles.preferences.delaySeconds, preferredTimescale: 600)
        let generation = subtitleOutputGeneration
        nativeCueObserver = player.addBoundaryTimeObserver(forTimes: [NSValue(time: time)], queue: .main) { [weak self] in
            Task { @MainActor in
                guard let self, self.subtitleOutputGeneration == generation else { return }
                self.scheduleNativeCue()
            }
        }
    }

    private func installNativeSubtitleOutput(on item: AVPlayerItem) {
        if subtitleOutput == nil {
            let generation = subtitleOutputGeneration
            let output = AVPlayerItemLegibleOutput(mediaSubtypesForNativeRepresentation: [])
            output.suppressesPlayerRendering = true
            output.advanceIntervalForDelegateInvocation = 10
            let delegate = SubtitleOutputDelegate { [weak self] change in
                guard let self, generation == self.subtitleOutputGeneration, self.subtitleOutput != nil else { return }
                if let change {
                    if let index = self.nativeCues.lastIndex(where: { $0.time == change.time }) {
                        self.nativeCues[index] = change
                    } else if let index = self.nativeCues.firstIndex(where: { $0.time > change.time }) {
                        self.nativeCues.insert(change, at: index)
                    } else { self.nativeCues.append(change) }
                } else { self.clearNativeCues() }
                self.scheduleNativeCue()
            }
            output.setDelegate(delegate, queue: .main)
            item.add(output)
            subtitleOutput = output
            subtitleDelegate = delegate
        }
    }

    private func detachSubtitleOutput() {
        clearNativeCues()
        if let item = player.currentItem, let subtitleOutput { item.remove(subtitleOutput) }
        subtitleOutputGeneration += 1
        subtitleOutput = nil
        subtitleDelegate = nil
        lastNativeSubtitleText = ""
        subtitleText = ""
    }

    private func loadTrackGroups(from item: AVPlayerItem, generation: Int, loaded: (@MainActor () -> Void)? = nil) {
        tracksTask?.cancel()
        tracksTask = Task { [weak self, weak item] in
            guard let item, let route = self?.currentInput?.route else { return }
            let tracks = await NativePlaybackTracks.load(from: item, route: route)
            guard let self, !Task.isCancelled, generation == self.transportGeneration else { return }
            self.nativeTracks = tracks
            self.canDisableSubtitle = tracks.canDisableSubtitle || !self.sidecarSubtitleOptions.isEmpty
            self.audioOptions = tracks.audioOptions
            self.subtitleOptions = tracks.subtitleOptions + self.sidecarSubtitleOptions
            self.trackSelectionNotice = tracks.applyRequestedSelection(on: item, route: route)
            if let selection = self.pendingReplacementTracks { tracks.restore(selection, on: item, route: route) }
            self.refreshTrackSelection()
            self.loadSelectedExternalSubtitle()
            self.pendingReplacementTracks = nil
            loaded?()
        }
    }

    private func detectStreamRange(for item: AVPlayerItem, generation: Int) {
        colorProbeTask?.cancel()
        colorProbeTask = Task { [weak self, weak item] in
            guard let item else { return }
            let asset = item.asset
            async let knownVideo = try? asset.loadTracks(withMediaType: .video)
            async let knownHDR = try? asset.loadTracks(withMediaCharacteristic: .containsHDRVideo)
            let (video, hdr) = await (knownVideo, knownHDR)
            guard let self, !Task.isCancelled, generation == self.transportGeneration else { return }
            self.videoTrackCount = video?.count
            if let hdr, !hdr.isEmpty {
                self.streamDynamicRange = .high
            } else if let hdr, hdr.isEmpty, let video, !video.isEmpty {
                self.streamDynamicRange = .standard
            }
            self.synchronizeVideoOutput()
            guard let track = video?.first else { return }
            async let decodable = try? track.load(.isDecodable)
            async let trackFormats = try? track.load(.formatDescriptions)
            let (canDecode, descriptions) = await (decodable, trackFormats)
            guard !Task.isCancelled,
                  generation == self.transportGeneration else { return }
            self.actualVideoTrackDecodable = canDecode
            if self.currentInput?.route.mode == .directPlay {
                self.enabledMissingVideoTrack = DirectVideoTrackRecovery.enableSingleMissingVideo(
                    in: item, trackID: track.trackID, isDecodable: canDecode
                )
            }
            self.enabledVideoTrackCount = item.tracks.filter { $0.assetTrack?.mediaType == .video && $0.isEnabled }.count
            guard let descriptions else { return }
            if let description = descriptions.first {
                let codec = CMFormatDescriptionGetMediaSubType(description)
                let dimensions = CMVideoFormatDescriptionGetDimensions(description)
                self.actualVideoTrackFormat = String(format: "FourCC 0x%08X · %d × %d", codec, dimensions.width, dimensions.height)
            }
            let embedded = EmbeddedVRVideoFormat(descriptions: descriptions)
            self.automaticVRFormat = embedded.refining(self.automaticVRFormat,
                nameIndicatesUnsupportedProjection: self.currentInput?.nameIndicatesUnsupportedProjection == true)
            if self.manualVRFormat == nil { self.applyVRFormat(self.automaticVRFormat) }
        }
    }

    private func probeRelayContainerFormat(includeMatroska: Bool = false) {
        guard let input = currentInput, let localMediaURL, let relay, input.route.mode == .directPlay,
              manualVRFormat == nil, let container = input.route.source.container?.lowercased() else { return }
        let formats = container.split(separator: ",")
        let quickTime = formats.contains { $0 == "mp4" || $0 == "mov" || $0 == "m4v" }
        let matroska = includeMatroska && formats.contains { $0 == "mkv" || $0 == "webm" || $0 == "matroska" }
        guard quickTime || matroska else { return }
        let generation = transportGeneration
        colorProbeTask?.cancel()
        colorProbeTask = Task { [weak self] in
            // Avoid a second authenticated lookup for optional container metadata on delegated media.
            if input.route.source.isRemote, !(await relay.hasCachedRedirect()) { return }
            guard !Task.isCancelled else { return }
            let metadata: EmbeddedVRVideoFormat?
            if quickTime {
                metadata = try? await EmbeddedVRVideoFormat.read(from: AVURLAsset(url: localMediaURL))
            } else {
                // libmpv exposes stereo-in but does not publish the Matroska spherical projection.
                metadata = await NativeVRMedia.probeRelayFormat(url: localMediaURL)
            }
            guard let format = metadata, let self,
                  !Task.isCancelled, generation == self.transportGeneration, self.manualVRFormat == nil else { return }
            self.automaticVRFormat = format.refining(self.automaticVRFormat,
                                                      nameIndicatesUnsupportedProjection: input.nameIndicatesUnsupportedProjection)
            self.applyVRFormat(self.automaticVRFormat)
        }
    }

    private func refreshTrackSelection() {
        guard let item = player.currentItem else { return }
        selectedAudioID = nativeTracks?.selectedAudioID(in: item)
        let subtitleID = activeExternalSubtitleIndex.map(Self.externalSubtitleID)
            ?? (subtitles.hasSidecar && importedSidecarTitle != nil ? Self.localSidecarTrackID : nativeTracks?.selectedSubtitleID(in: item))
        if selectedSubtitleID != nil, subtitleID != selectedSubtitleID { clearNativeCues(); subtitleText = "" }
        selectedSubtitleID = subtitleID
        if didReportStart, currentTrackSelection() != lastReportedTracks { sendProgress() }
    }

    func currentTrackSelection() -> PlaybackTrackSelection {
        if let failureTracks { return failureTracks }
        if let pendingReplacementTracks, !itemReachedReady { return pendingReplacementTracks }
        if hasDirectMetalPlayback {
            let audio = directRequest.flatMap { $0.audioIndex >= 0 ? Int($0.audioIndex) : nil }
            let embedded = subtitles.hasSidecar ? nil : directRequest.flatMap { $0.subtitleIndex >= 0 ? Int($0.subtitleIndex) : nil }
            return PlaybackTrackSelection(audioStreamIndex: audio,
                subtitleStreamIndex: explicitlyDisabledSubtitles ? -1 : activeExternalSubtitleIndex ?? embedded)
        }
        if isExternalPlayback {
            let audio = mpvTracks.first { $0.type == "audio" && $0.id == selectedAudioID }
            let subtitle = mpvTracks.first { $0.type == "sub" && $0.id == selectedSubtitleID }
            let subtitleIndex = explicitlyDisabledSubtitles ? -1 : (activeExternalSubtitleIndex ?? subtitle?.streamIndex)
            return PlaybackTrackSelection(audioStreamIndex: audio?.streamIndex, subtitleStreamIndex: subtitleIndex)
        }
        guard let route = currentInput?.route, let item = player.currentItem, let nativeTracks else {
            return PlaybackTrackSelection(audioStreamIndex: nil, subtitleStreamIndex: nil)
        }
        let selection = nativeTracks.actualSelection(in: item, route: route)
        let subtitle = explicitlyDisabledSubtitles ? -1 : (activeExternalSubtitleIndex ?? selection.subtitleStreamIndex)
        return PlaybackTrackSelection(audioStreamIndex: selection.audioStreamIndex, subtitleStreamIndex: subtitle)
    }

    func selectAudio(_ id: String) {
        changedTracks = true
        if let directMetalPlayback, let track = directTracks.first(where: { $0.id == id && $0.kind == VA_NATIVE_VR_AUDIO }) {
            directMetalPlayback.selectAudio(track.index)
            return
        }
        if let mpvPlayback {
            mpvPlayback.selectAudio(id)
            return
        }
        guard let item = player.currentItem else { return }
        nativeTracks?.selectAudio(id, on: item)
        refreshTrackSelection()
    }

    func selectSubtitle(_ id: String?) {
        changedTracks = true
        if id == Self.localSidecarTrackID, subtitles.hasSidecar, importedSidecarTitle != nil {
            return
        }
        if let id, id.hasPrefix(Self.externalSubtitlePrefix),
           let index = Int(id.dropFirst(Self.externalSubtitlePrefix.count)) {
            loadExternalSubtitle(index)
            return
        }
        subtitleTask?.cancel()
        importedNativeSubtitle = nil
        importedSidecarTitle = nil
        refreshLocalSidecarOption()
        subtitles.clearSidecar()
        lastNativeSubtitleText = ""
        activeExternalSubtitleIndex = nil
        explicitlyDisabledSubtitles = id == nil
        if let directMetalPlayback {
            let track = directTracks.first { $0.id == id && $0.kind == VA_NATIVE_VR_SUBTITLE }
            if let track, !track.text || subtitles.preferences.usesNativePresentation(codec: track.codec, headset: vrSettings.display == .headset) {
                let selection = currentTrackSelection()
                if switchFromNativeToMPV(allowCompatibilityRoute: true) {
                    pendingReplacementTracks = PlaybackTrackSelection(audioStreamIndex: selection.audioStreamIndex,
                                                                      subtitleStreamIndex: Int(track.index))
                }
                return
            }
            // 隐藏已解码的文字轨无需重建视频队列。切到另一条轨时再重新定位。
            if let track { directMetalPlayback.selectSubtitle(track.index) }
            selectedSubtitleID = track?.id
            subtitleText = ""
            if didReportStart, track == nil || track?.index == directRequest?.subtitleIndex { sendProgress() }
            return
        }
        if let mpvPlayback {
            if id == mpvPlayback.selectedSubtitleTrackID {
                refreshSubtitleAppearance()
            } else {
                mpvPlayback.selectSubtitle(id)
                subtitleText = ""
            }
            return
        }
        guard let item = player.currentItem else { return }
        nativeTracks?.selectSubtitle(id, on: item)
        subtitleText = ""
        refreshTrackSelection()
    }

    private var externalSubtitleOptions: [PlaybackTrack] {
        guard let input = currentInput, input.externalSubtitleURL != nil else { return [] }
        return input.route.source.subtitleStreams.compactMap { stream in
            guard stream.isExternal, stream.isTextSubtitleStream || SubtitlePreferences.needsMPV(stream.codec) else { return nil }
            let label = SubtitleController.label(for: stream)
            let title = input.route.url.isFileURL ? stream.title ?? label : label
            return PlaybackTrack(id: Self.externalSubtitleID(stream.index), title: title)
        }
    }

    private var sidecarSubtitleOptions: [PlaybackTrack] {
        var options = externalSubtitleOptions
        if let title = importedSidecarTitle {
            options.append(PlaybackTrack(id: Self.localSidecarTrackID, title: title))
        }
        return options
    }

    private func refreshLocalSidecarOption() {
        var filtered = subtitleOptions.filter { $0.id != Self.localSidecarTrackID }
        if let title = importedSidecarTitle {
            filtered.append(PlaybackTrack(id: Self.localSidecarTrackID, title: title))
        }
        if filtered != subtitleOptions { subtitleOptions = filtered }
        canDisableSubtitle = !subtitleOptions.isEmpty
    }

    private func loadSelectedExternalSubtitle() {
        if let index = requestedExternalSubtitleOnEngineChange {
            requestedExternalSubtitleOnEngineChange = nil
            loadExternalSubtitle(index)
            return
        }
        if importedNativeSubtitle != nil || subtitles.hasSidecar { return }
        if let selection = pendingReplacementTracks {
            if selection.subtitleStreamIndex == -1 { explicitlyDisabledSubtitles = true }
            return
        }
        guard let route = currentInput?.route, let index = route.subtitleStreamIndex else { return }
        if index == -1 { explicitlyDisabledSubtitles = true }
        else if route.subtitleDelivery == .external
            || (route.mode == .directPlay && route.source.subtitleStreams.contains(where: { $0.index == index && $0.isExternal })) {
            loadExternalSubtitle(index)
        }
    }

    private func loadExternalSubtitle(_ index: Int) {
        guard let input = currentInput, let resolve = input.externalSubtitleURL,
              let stream = input.route.source.subtitleStreams.first(where: { $0.index == index && $0.isExternal }) else { return }
        if vrSettings.display == .headset, SubtitlePreferences.isBitmap(stream.codec) {
            trackSelectionNotice = "双目分屏暂不支持图形字幕，请切换文本字幕或手持模式。"
            return
        }
        subtitleTask?.cancel()
        trackSelectionNotice = nil
        importedNativeSubtitle = nil
        importedSidecarTitle = nil
        refreshLocalSidecarOption()
        let requiresMPV = !stream.isTextSubtitleStream
            || subtitles.preferences.usesNativePresentation(codec: stream.codec, headset: vrSettings.display == .headset)
        if !isExternalPlayback, requiresMPV, switchFromNativeToMPV(allowCompatibilityRoute: true) {
            requestedExternalSubtitleOnEngineChange = index
            return
        }
        let generation = transportGeneration
        let relay = relay
        let localInput = input.route.url.isFileURL
        subtitleTask = Task { [weak self] in
            do {
                let url = try resolve(stream)
                let local: URL
                if localInput {
                    guard url.isFileURL else { throw URLError(.unsupportedURL) }
                    local = url
                } else {
                    guard let relay else { return }
                    local = try await relay.registerExternalResource(url)
                }
                try Task.checkCancellation()
                guard let self, generation == self.transportGeneration else { return }
                if let playback = self.mpvPlayback {
                    self.subtitles.clearSidecar()
                    self.explicitlyDisabledSubtitles = false
                    self.externalResources[index] = (local, stream.codec)
                    playback.addSubtitle(local, streamIndex: index)
                    return
                } else {
                    try await self.subtitles.attach(local, codec: stream.codec)
                    try Task.checkCancellation()
                    guard generation == self.transportGeneration else { return }
                    if let item = self.player.currentItem { self.nativeTracks?.selectSubtitle(nil, on: item) }
                }
                self.explicitlyDisabledSubtitles = false
                self.activeExternalSubtitleIndex = index
                self.selectedSubtitleID = Self.externalSubtitleID(index)
                self.subtitleText = self.subtitles.text(at: self.position, engineText: "")
                if self.didReportStart { self.sendProgress() }
            } catch is CancellationError {
                return
            } catch {
                guard let self, generation == self.transportGeneration, !Task.isCancelled else { return }
                self.trackSelectionNotice = "外挂字幕未能加载。"
            }
        }
    }

    private var readableSubtitle: (url: URL, codec: String?)? {
        guard isExternalPlayback, !subtitles.hasSidecar, selectedSubtitleID != nil else { return nil }
        if let index = activeExternalSubtitleIndex, let resource = externalResources[index],
           SidecarSubtitleFormat(name: resource.codec ?? resource.url.pathExtension) != nil { return resource }
        if let url = importedNativeSubtitle, SidecarSubtitleFormat(name: url.pathExtension) != nil {
            return (url, url.pathExtension)
        }
        return nil
    }

    var canReadSubtitle: Bool { readableSubtitle != nil }

    func readSubtitleForDialogue() async throws {
        guard let resource = readableSubtitle else { return }
        let generation = transportGeneration
        let id = selectedSubtitleID
        let encoding = subtitles.preferences.encoding
        let document = try await SidecarSubtitleStore.load(resource.url, codec: resource.codec, encoding: encoding)
        try Task.checkCancellation()
        guard generation == transportGeneration, id == selectedSubtitleID, readableSubtitle?.url == resource.url,
              encoding == subtitles.preferences.encoding else { return }
        subtitles.use(document, url: resource.url, codec: resource.codec, encoding: encoding)
        refreshSubtitleAppearance()
    }

    func attachSubtitleFile(_ url: URL) async throws {
        if vrSettings.display == .headset, SubtitlePreferences.isBitmap(url.pathExtension) {
            trackSelectionNotice = "双目分屏暂不支持图形字幕，请切换文本字幕或手持模式。"
            return
        }
        trackSelectionNotice = nil
        let generation = transportGeneration
        subtitleTask?.cancel()
        if subtitles.preferences.usesNativePresentation(codec: url.pathExtension, headset: vrSettings.display == .headset) {
            let staged = try await subtitles.stageNativeFile(url)
            try Task.checkCancellation()
            guard generation == transportGeneration else { return }
            subtitles.clearSidecar()
            activeExternalSubtitleIndex = nil
            requestedExternalSubtitleOnEngineChange = nil
            importedSidecarTitle = nil
            refreshLocalSidecarOption()
            explicitlyDisabledSubtitles = false
            importedNativeSubtitle = staged
            if let mpvPlayback {
                mpvPlayback.addSubtitle(staged)
                return
            }
            if switchFromNativeToMPV(allowCompatibilityRoute: true) {
                importedSubtitleOnEngineChange = staged
                return
            }
        }
        try await subtitles.attach(url, codec: url.pathExtension)
        try Task.checkCancellation()
        guard generation == transportGeneration else { return }
        importedNativeSubtitle = nil
        importedSidecarTitle = "本机 · \(url.lastPathComponent)"
        mpvPlayback?.selectSubtitle(nil)
        if let item = player.currentItem { nativeTracks?.selectSubtitle(nil, on: item) }
        explicitlyDisabledSubtitles = false
        activeExternalSubtitleIndex = nil
        refreshLocalSidecarOption()
        selectedSubtitleID = Self.localSidecarTrackID
        selectSubtitleTiming()
        subtitleText = subtitles.text(at: position, engineText: "")
    }

    private func updateMPVSubtitle(_ engineText: String) {
        guard let playback = mpvPlayback else { return }
        let id = playback.selectedSubtitleTrackID
        let track = mpvTracks.first { $0.type == "sub" && $0.id == id }
        let showNative = translatedCaption == nil && !explicitlyDisabledSubtitles && subtitles.preferences.usesNativePresentation(
            codec: track?.codec, headset: vrSettings.display == .headset
        )
        let unsupportedBitmap = !explicitlyDisabledSubtitles && vrSettings.display == .headset && SubtitlePreferences.isBitmap(track?.codec)
        if bitmapSubtitleInHeadset != unsupportedBitmap { bitmapSubtitleInHeadset = unsupportedBitmap }
        let renderSettings = SubtitleRenderSettings(preferences: subtitles.preferences, bottomFraction: subtitleBottomFraction, native: showNative)
        if renderSettings != subtitleRenderSettings {
            subtitleRenderSettings = renderSettings
            var options = Dictionary(uniqueKeysWithValues: subtitles.preferences.mpvOptions(reservedBottomFraction: subtitleBottomFraction))
            options["sub-visibility"] = showNative ? "yes" : "no"
            let oldEncoding = mountedSubtitleOptions["sub-codepage"]
            for (key, value) in options where mountedSubtitleOptions[key] != value { playback.setProperty(key, value) }
            mountedSubtitleOptions = options
            if let oldEncoding, oldEncoding != options["sub-codepage"], let track, track.externalPath != nil {
                playback.reloadSubtitle(track.id)
            }
        }
        let text = showNative || explicitlyDisabledSubtitles || unsupportedBitmap ? ""
            : subtitles.text(at: position, engineText: engineText)
        if subtitleText != text { subtitleText = text }
    }

    private struct SubtitleRenderSettings: Equatable {
        let preferences: SubtitlePreferences
        let bottomFraction: Double
        let native: Bool
    }

    func setSubtitleLayout(height: Double, bottomInset: Double) {
        let fraction = height > 0 ? min(0.75, max(0, bottomInset / height)) : 0
        guard fraction.isFinite, abs(subtitleBottomFraction - fraction) >= 0.005 else { return }
        subtitleBottomFraction = fraction
        refreshSubtitleAppearance()
    }

    func refreshSubtitleAppearance() {
        directMetalPlayback?.setSubtitleDelay(subtitles.preferences.delaySeconds)
        if let playback = mpvPlayback { updateMPVSubtitle(playback.currentSubtitleText) }
        else if subtitleOutput != nil { scheduleNativeCue() }
        else { subtitleText = subtitles.text(at: position, engineText: lastNativeSubtitleText) }
    }

    func setAITranslationEnabled(_ enabled: Bool) {
        aiTranslation.setOriginalAudioGain = { [weak self] gain in self?.setTranslationGain(gain) }
        aiTranslation.setVolume(volume)
        if enabled, dialogue.selected != nil { dialogue.select(nil) }
        aiTranslation.setEnabled(enabled)
        relay?.setByteCaptureEnabled(aiTranslation.enabled)
        synchronizeTranslationSource()
        synchronizeTranslationClock()
        refreshSubtitleAppearance()
    }

    private func synchronizeTranslationSource() {
        guard aiTranslation.enabled, let input = currentInput else { return }
        if input.route.url.isFileURL {
            aiTranslation.sourceUnavailable("本机视频暂不支持 AI 同传。")
            return
        }
        guard status != .failed, itemReachedReady, let media = input.translationMedia, let relay else { return }
        let streams = input.route.source.audioStreams
        let stream = currentTrackSelection().audioStreamIndex ?? (streams.count == 1 ? streams.first?.index : nil)
        if streams.count > 1, stream == nil {
            aiTranslation.sourceUnavailable("暂时无法确定当前播放的音轨。")
            return
        }
        let glossary = input.choices?.glossary ?? []
        let context = AITranslationMedia(serverID: media.serverID, itemID: media.itemID, sourceID: media.sourceID,
                                         words: glossary + media.words)
        aiTranslation.attach(media: context, cache: relay.audioLookaheadCache,
                             audioStreamIndex: stream, position: sliderPosition)
        synchronizeTranslationClock()
    }

    private func synchronizeTranslationClock() {
        guard aiTranslation.enabled, currentInput?.route.url.isFileURL != true else { return }
        let allowed = advancingRate > 0 && itemReachedReady && scenePhase == .active
        aiTranslation.update(position: sliderPosition, playing: allowed, rate: rate)
    }

    private func setTranslationGain(_ gain: Float) {
        guard translationGain != gain else { return }
        translationGain = gain
        applyOriginalVolume()
    }

    private func applyOriginalVolume() {
        let adjusted = volume * translationGain
        player.volume = adjusted
        directMetalPlayback?.setVolume(adjusted)
        mpvPlayback?.setProperty("volume", String(adjusted * 100))
        aiTranslation.setVolume(volume)
    }

    func reloadSubtitleEncoding() async {
        let generation = transportGeneration
        do {
            if try await subtitles.reloadEncodingIfNeeded(), generation == transportGeneration { refreshSubtitleAppearance() }
        } catch is CancellationError {
        } catch {
            if generation == transportGeneration { trackSelectionNotice = "无法按当前编码读取字幕。" }
        }
    }

    var playbackStats: [String] {
        var result = [isExternalPlayback ? "mpv · Vulkan" : hasDirectMetalPlayback ? "VideoToolbox · Metal" : "AVPlayer"]
        let source = currentInput?.route.source
        if let codec = source?.videoStream?.codec { result.append("视频 \(codec.uppercased())") }
        if mpvUsesHardware {
            let pixelFormat = mpvHardwareFormat.flatMap { ["nv12", "p010", "p010le", "p010be"].contains($0) ? $0.uppercased() : nil }
            result.append(pixelFormat.map { "VideoToolbox · \($0)" } ?? "VideoToolbox")
        }
        if let size = mpvDecodedSize { result.append(size) }
        else if let dimensions = player.currentItem?.presentationSize,
                let width = Int(exactly: dimensions.width.rounded()), let height = Int(exactly: dimensions.height.rounded()),
                width > 0, height > 0 {
            result.append("\(width) × \(height)")
        }
        if let fps = mpvFramesPerSecond { result.append(String(format: "估计 %.1f fps", fps)) }
        if let bitrate = mpvMeasuredBitrate { result.append(String(format: "%.1f Mb/s", bitrate / 1_000_000)) }
        if let drops = mpvDroppedFrames { result.append("掉帧 \(drops)") }
        if hasDirectMetalPlayback {
            if let details = panoramaDiagnostics, let width = details.width, let height = details.height { result.append("\(width) × \(height)") }
            if directVideoFPS.isFinite, directVideoFPS > 0 { result.append(String(format: "片源 %.1f fps", directVideoFPS)) }
            if directDroppedFrames > 0 { result.append("掉帧 \(directDroppedFrames)") }
            if directHDR { result.append(displaySupportsEDR ? "HDR · EDR" : "HDR · SDR 映射") }
        }
        result.append(String(format: "缓冲 %.1f 秒", max(0, bufferedPosition - position)))
        if let transfer = mpvHDRTransfer { result.append(mpvDisplaySupportsEDR ? "HDR \(transfer) · EDR 显示" : "HDR \(transfer) · SDR 映射") }
        else if wantsEDR { result.append("HDR · EDR") }
        let tracks = currentTrackSelection()
        if let index = tracks.audioStreamIndex, let audio = source?.audioStreams.first(where: { $0.index == index }) {
            result.append("音轨 \(audio.displayLanguage ?? audio.language ?? audio.codec?.uppercased() ?? String(index))")
        }
        if tracks.subtitleStreamIndex == -1 { result.append("字幕关闭") }
        else if let index = tracks.subtitleStreamIndex, let subtitle = source?.subtitleStreams.first(where: { $0.index == index }) {
            result.append("字幕 \(subtitle.displayLanguage ?? subtitle.language ?? subtitle.codec?.uppercased() ?? String(index))")
        }
        return result
    }

    var diagnostics: String {
        if let failureReport { return failureReport }
        let current = player.currentItem
        let videoSize = current?.presentationSize ?? .zero
        let width = panoramaDiagnostics?.width ?? Int(exactly: (mpvSurfaceSize?.width ?? videoSize.width).rounded()) ?? 0
        let height = panoramaDiagnostics?.height ?? Int(exactly: (mpvSurfaceSize?.height ?? videoSize.height).rounded()) ?? 0
        let access = current?.accessLog()?.events.last
        let hardware = [("H.264", kCMVideoCodecType_H264), ("HEVC", kCMVideoCodecType_HEVC),
                        ("VP9", kCMVideoCodecType_VP9), ("AV1", kCMVideoCodecType_AV1)]
            .map { "\($0.0) \(VTIsHardwareDecodeSupported($0.1) ? "✓" : "×")" }.joined(separator: " · ")
        var lines = [
            "ViewArc 构建 \(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "未知")",
            "播放方式 \(currentInput.map { String(describing: $0.route.mode) } ?? "未知")",
            "播放引擎 \(isExternalPlayback ? "mpv" : hasDirectMetalPlayback ? "VideoToolbox / Metal" : "AVPlayer")",
            "\(isExternalPlayback ? "首帧视口" : "渲染画面") \(width) × \(height)",
            "\(isExternalPlayback ? "mpv 估计包缓冲" : "缓冲") \(String(format: "%.1f", max(0, bufferedPosition - position))) 秒",
            "硬件解码能力 \(hardware)"
        ]
        if let failurePhase { lines.append("失败阶段 \(failurePhase.rawValue)") }
        if let directErrorCode { lines.append("原生解封装或解码错误 \(directErrorCode)") }
        if hasDirectMetalPlayback, directDroppedFrames > 0 { lines.append("Metal 渲染跳过 \(directDroppedFrames) 帧") }
        if let relayEvidence { lines.append(relayEvidence) }
        if !systemErrors.isEmpty { lines.append("系统错误 \(systemErrors.map(\.label).joined(separator: " · "))") }
        lines.append(contentsOf: relayFailures.map(\.diagnosticLine))
        if let source = currentInput?.route.source {
            lines.append(source.isRemote ? "片源（服务器标记） 远程" : "片源（服务器标记） 本地")
        }
        // Only known codec names and numeric fields from the server enter exported diagnostics.
        if let stream = currentInput?.route.source.videoStream {
            let knownCodecs: Set<String> = ["h264", "hevc", "h265", "av1", "vp9", "mpeg4", "mpeg2video"]
            if let codec = stream.codec?.lowercased(), knownCodecs.contains(codec) { lines.append("源视频编码 \(codec)") }
            if let width = stream.width, let height = stream.height, width > 0, height > 0 {
                lines.append("Jellyfin 标记分辨率 \(width) × \(height)")
            }
            if let depth = stream.bitDepth, (8...16).contains(depth) { lines.append("源视频位深 \(depth) bit") }
        }
        if let bitrate = currentInput?.route.source.bitrate, bitrate > 0 {
            lines.append("源码率 \(String(format: "%.1f", Double(bitrate) / 1_000_000)) Mbps")
        }
        if let access {
            if access.observedBitrate.isFinite, access.observedBitrate > 0 {
                lines.append("观测吞吐 \(String(format: "%.1f", access.observedBitrate / 1_000_000)) Mbps")
            }
            if access.numberOfDroppedVideoFrames >= 0 { lines.append("丢帧 \(access.numberOfDroppedVideoFrames)") }
        }
        if let renderingError { lines.append("全景画面 \(renderingError)") }
        if isExternalPlayback {
            let activity: String
            if status == .failed { activity = "播放失败" }
            else if status == .ended { activity = "播放结束" }
            else if status == .loading { activity = "正在打开" }
            else if isSeekingMPV { activity = "正在跳转" }
            else if mpvBuffering { activity = "正在缓冲" }
            else { activity = mpvPaused ? "已暂停" : "播放中" }
            lines.append("mpv 状态 \(activity) · 位置 \(String(format: "%.1f", position)) 秒")
            if let mpvDecodedSize { lines.append("mpv 解码尺寸 \(mpvDecodedSize)") }
            lines.append("mpv GPU 输出 Vulkan / MoltenVK · \(mpvSurfaceSize == nil ? "未确认呈现" : "已呈现") · \(mpvUsesHardware ? "VideoToolbox" : "未报告硬解")")
            if let format = mpvHardwareFormat, ["nv12", "p010", "p010le", "p010be"].contains(format) {
                lines.append("硬解表面格式 \(format.uppercased())")
            }
            if mpvProjectingVideoPlanes, vrSettings.projection != .flat { lines.append("mpv 投影 已配置视口尺寸分平面路径") }
            if let mpvDroppedFrames, mpvDroppedFrames >= 0 { lines.append("mpv 视频输出累计丢帧 \(mpvDroppedFrames)") }
            if let mpvSeekError { lines.append("mpv 跳转错误 \(mpvSeekError)") }
            if mpvSeekTimedOut { lines.append("mpv 跳转超时") }
            if let mpvErrorCode { lines.append("mpv 错误 \(mpvErrorCode)") }
            if let mpvWarningCounts { lines.append(mpvWarningCounts) }
            if switchedFromNative { lines.append("原片 已切换至 mpv") }
        } else {
            lines.append("原生画面 \(nativeVideoReady ? "已就绪" : nativeVideoTimedOut ? "未取得首帧" : "等待")")
        }
        if let videoTrackCount { lines.append("实际视频轨 \(videoTrackCount)") }
        if let enabledVideoTrackCount { lines.append("已启用视频轨 \(enabledVideoTrackCount)") }
        if enabledMissingVideoTrack { lines.append("视频轨已重新启用") }
        if let actualVideoTrackDecodable { lines.append(actualVideoTrackDecodable ? "实际视频轨 系统报告可解码" : "实际视频轨 系统报告不可解码") }
        if let actualVideoTrackFormat { lines.append("实际视频轨格式 \(actualVideoTrackFormat)") }
        if let outputBuffer { lines.append("全景请求像素格式 \(outputBuffer.rawValue)") }
        if let panoramaDiagnostics { lines.append(panoramaDiagnostics.diagnosticLine) }
        if let trackSelectionNotice { lines.append(trackSelectionNotice) }
        lines.append(trace.summary)
        return lines.joined(separator: "\n")
    }
}

private final class SubtitleOutputDelegate: NSObject, AVPlayerItemLegibleOutputPushDelegate {
    typealias Change = (time: Double, text: String)
    let update: @MainActor (Change?) -> Void

    init(update: @escaping @MainActor (Change?) -> Void) { self.update = update }

    func legibleOutput(_ output: AVPlayerItemLegibleOutput, didOutputAttributedStrings strings: [NSAttributedString],
                       nativeSampleBuffers nativeSamples: [Any], forItemTime itemTime: CMTime) {
        let text = strings.prefix(4).map { String($0.string.prefix(400)) }.joined(separator: "\n")
        let time = itemTime.seconds
        guard time.isFinite else { return }
        Task { @MainActor [update] in update((time, text)) }
    }

    func outputSequenceWasFlushed(_ output: AVPlayerItemOutput) {
        Task { @MainActor [update] in update(nil) }
    }
}
