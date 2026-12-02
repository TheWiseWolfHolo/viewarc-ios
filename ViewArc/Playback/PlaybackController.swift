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

@MainActor
@Observable
final class PlaybackController {
    private enum PanoramaBuffer: String { case nv12 = "NV12", bgra = "BGRA", extended = "RGBA16F" }

    let player = AVPlayer()
    private(set) var status: PlaybackStatus = .idle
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
    private var switchedFromNative = false
    private var mpvErrorCode: Int32?
    private var mpvUsesHardware = false
    private var mpvDroppedFrames: Int64?
    private var mpvHardwareFormat: String?
    private var mpvProjectingVideoPlanes = false
    private var mpvSurfaceSize: CGSize?
    private var mpvDecodedSize: String?
    private var mpvPaused = true
    private var mpvBuffering = false
    private var mpvCanSeek = false
    private var mpvSeekError: Int32?
    private(set) var isSeekingMPV = false
    var seekIssue: String? { mpvSeekError == nil ? nil : "未能跳到所选进度。" }
    private var mpvSeekTarget: Double?
    private var panoramaDiagnostics: PanoramaSurfaceDiagnostics?
    private(set) var position: Double = 0
    var sliderPosition: Double { mpvSeekTarget ?? position }
    var canSeek: Bool {
        if status == .ended { return true }
        return (status == .ready || status == .buffering) && (!isExternalPlayback || mpvCanSeek)
    }
    private(set) var duration: Double = 0
    private(set) var bufferedPosition: Double = 0
    private(set) var rate: Float = 1
    private(set) var isPlaying = false
    private(set) var audioOptions: [PlaybackTrack] = []
    private(set) var subtitleOptions: [PlaybackTrack] = []
    private(set) var selectedAudioID: String?
    private(set) var selectedSubtitleID: String?
    private(set) var canDisableSubtitle = false
    private(set) var trackSelectionNotice: String?
    private(set) var resetGeneration = 0
    private(set) var transportGeneration = 0
    private(set) var videoOutput: AVPlayerItemVideoOutput?
    private(set) var videoOutputGeneration = 0
    private(set) var wantsEDR = false
    private(set) var subtitleText = ""
    var vrSettings = VRSettings() {
        didSet {
            if vrSettings.usesMetal != oldValue.usesMetal { synchronizeVideoOutput() }
        }
    }

    var showsPanoramaSurface: Bool {
        if case .failed = panoramaPresentation { return false }
        return needsVideoOutput
    }

    private var needsVideoOutput: Bool { vrSettings.usesMetal || isExternalPlayback }

    var videoFormatLabel: String {
        let format = VRVideoFormat(settings: vrSettings)
        if manualVRFormat == nil, vrSettings.usesMetal { return "已识别 \(format.title)" }
        return format.title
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
    @ObservationIgnored private var localMediaURL: URL?
    @ObservationIgnored private var mpvPlayback: MPVPlayback?
    @ObservationIgnored private var lastMPVTimelineUpdate: TimeInterval = 0
    @ObservationIgnored private var mpvTracks: [MPVPlayback.Track] = []
    @ObservationIgnored private var reporter: PlaybackReportQueue?
    @ObservationIgnored private var didReportStart = false
    @ObservationIgnored private var itemReachedReady = false
    @ObservationIgnored private var lastReport: TimeInterval = 0
    @ObservationIgnored private var statusObservation: NSKeyValueObservation?
    @ObservationIgnored private var timeControlObservation: NSKeyValueObservation?
    @ObservationIgnored private var timeObserver: Any?
    @ObservationIgnored private var notifications: [NSObjectProtocol] = []
    @ObservationIgnored private var audioInterruptionObserver: NSObjectProtocol?
    @ObservationIgnored private var tracksTask: Task<Void, Never>?
    @ObservationIgnored private var colorProbeTask: Task<Void, Never>?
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
    @ObservationIgnored private var seeking = false
    @ObservationIgnored private var seekGeneration = 0
    @ObservationIgnored private var audioSessionActive = false
    @ObservationIgnored private var interruptedWhilePlaying = false
    @ObservationIgnored private var isAudioInterrupted = false
    @ObservationIgnored private var scenePhase: ScenePhase = .active
    @ObservationIgnored private var resumeAfterInactive = false

    init() {
        player.allowsExternalPlayback = false
        player.automaticallyWaitsToMinimizeStalling = true
    }

    func open(_ input: PlaybackInput) async {
        close()
        currentInput = input
        automaticVRFormat = VRVideoFormat(settings: input.settings)
        manualVRFormat = input.manualVRFormat
        var settings = input.settings
        (manualVRFormat ?? automaticVRFormat).apply(to: &settings)
        vrSettings = settings
        if let report = input.report { reporter = PlaybackReportQueue(report: report) }
        await startTransport(input, from: input.resumeSeconds)
    }

    func close() {
        if didReportStart { reporter?.send(.stopped(seconds: position, tracks: currentTrackSelection())) }
        reporter = nil
        didReportStart = false
        currentInput = nil
        releaseTransport()
        position = 0
        duration = 0
        status = .idle
    }

    private func startTransport(_ input: PlaybackInput, from resume: Double) async {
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
        mpvDecodedSize = nil
        mpvPaused = true
        mpvBuffering = false
        mpvCanSeek = false
        mpvSeekError = nil
        panoramaDiagnostics = nil
        itemReachedReady = false
        position = resume.isFinite ? max(0, resume) : 0
        duration = 0
        lastReport = ProcessInfo.processInfo.systemUptime
        isPlaying = scenePhase == .active
        resumeAfterInactive = scenePhase == .inactive
        pendingResume = position
        let relay = MediaRelay(authorization: input.authorization, mode: input.route.mode,
                               allowsExternalMediaRedirects: input.allowsExternalMediaRedirects) { [weak self] failure in
            Task { @MainActor in
                guard let self, generation == self.transportGeneration else { return }
                self.recordRelayFailure(failure)
            }
        }
        self.relay = relay
        do {
            let localURL = try await relay.start(with: input.route.url)
            try Task.checkCancellation()
            guard generation == transportGeneration else { return }
            localMediaURL = localURL
            observeAudioInterruptions(generation: generation)
            if input.route.mode == .directPlay, input.route.source.isRemote || vrSettings.usesMetal {
                startMPV(at: position)
                return
            }
            let item = AVPlayerItem(url: localURL)
            if vrSettings.usesMetal { synchronizeVideoOutput(on: item) }
            player.replaceCurrentItem(with: item)
            observe(item, generation: generation)
        } catch is CancellationError {
            if generation == transportGeneration { close() }
        } catch {
            guard generation == transportGeneration else { return }
            fail(.relayStartup, error: error)
        }
    }

    private func configureAudio() throws {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playback, mode: .moviePlayback)
        try session.setActive(true)
        audioSessionActive = true
    }

    private func observe(_ item: AVPlayerItem, generation: Int) {
        statusObservation = item.observe(\.status, options: [.initial, .new]) { [weak self] _, _ in
            Task { @MainActor in self?.itemStatusChanged(generation: generation) }
        }
        timeControlObservation = player.observe(\.timeControlStatus, options: [.new]) { [weak self] _, _ in
            Task { @MainActor in
                guard let self, generation == self.transportGeneration, !self.isExternalPlayback else { return }
                self.updateTimeControl()
            }
        }
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.25, preferredTimescale: 600), queue: .main) { [weak self] time in
            Task { @MainActor in
                guard let self, generation == self.transportGeneration, !self.isExternalPlayback else { return }
                self.updateTiming(time.seconds)
            }
        }
        let center = NotificationCenter.default
        notifications = [
            center.addObserver(forName: AVPlayerItem.didPlayToEndTimeNotification, object: item, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    guard let self, generation == self.transportGeneration, !self.isExternalPlayback else { return }
                    self.status = .ended
                    self.isPlaying = false
                    self.updateTiming(self.player.currentTime().seconds)
                    if self.panoramaPresentation == .waiting { self.finishPanoramaWithFailure(.noFrame) }
                    if !self.nativeVideoReady { self.nativeVideoTimedOut = true }
                    if self.didReportStart {
                        self.reporter?.send(.stopped(seconds: self.position, tracks: self.currentTrackSelection()))
                    }
                    self.didReportStart = false
                    self.deactivateAudio()
                }
            },
            center.addObserver(forName: AVPlayerItem.failedToPlayToEndTimeNotification, object: item, queue: .main) { [weak self] notice in
                let error = notice.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? any Error
                Task { @MainActor in
                    guard let self, generation == self.transportGeneration, !self.isExternalPlayback else { return }
                    self.handleNativeFailure(error)
                }
            },
            center.addObserver(forName: AVPlayerItem.playbackStalledNotification, object: item, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    guard let self, generation == self.transportGeneration, !self.isExternalPlayback, self.isPlaying else { return }
                    self.status = .buffering
                }
            },
            center.addObserver(forName: AVPlayerItem.mediaSelectionDidChangeNotification, object: item, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    guard let self, generation == self.transportGeneration, !self.isExternalPlayback else { return }
                    self.refreshTrackSelection()
                }
            }
        ]
    }

    private func observeAudioInterruptions(generation: Int) {
        audioInterruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification, object: nil, queue: .main
        ) { [weak self] notice in
            let type = notice.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            let options = notice.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            Task { @MainActor in
                guard let self, generation == self.transportGeneration else { return }
                self.audioInterrupted(type: type, options: options)
            }
        }
    }

    private func itemStatusChanged(generation: Int) {
        guard generation == transportGeneration, let item = player.currentItem else { return }
        switch item.status {
        case .readyToPlay:
            itemReachedReady = true
            guard let resume = pendingResume else { return }
            pendingResume = nil
            let mediaDuration = item.duration.seconds
            if mediaDuration.isFinite, mediaDuration > 0 { duration = mediaDuration }
            synchronizeVideoOutput()
            detectStreamRange(for: item, generation: generation)
            if currentInput?.waitForRequestedNativeTracks == true, currentInput?.route.mode == .directPlay {
                loadTrackGroups(from: item, generation: generation) { [weak self] in self?.initialPlayback(from: resume) }
            } else {
                initialPlayback(from: resume)
                loadTrackGroups(from: item, generation: generation)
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
        status = .ready
        if resume > 0.1 {
            seekInternal(to: resume) { [weak self] in self?.activatePlayback() }
        } else {
            activatePlayback()
        }
    }

    private func activatePlayback() {
        if isPlaying {
            do {
                if !audioSessionActive { try configureAudio() }
                if let mpvPlayback {
                    mpvPlayback.setPaused(false)
                } else {
                    player.defaultRate = rate
                    player.play()
                }
            } catch {
                fail(itemReachedReady ? .reading : .opening, error: error)
                return
            }
        }
        if !didReportStart {
            let tracks = currentTrackSelection()
            reporter?.send(.started(seconds: position, isPaused: !isPlaying, tracks: tracks))
            didReportStart = true
            lastReportedTracks = tracks
        }
    }

    private func updateTimeControl() {
        guard status == .ready || status == .buffering else { return }
        status = isPlaying && player.timeControlStatus == .waitingToPlayAtSpecifiedRate ? .buffering : .ready
    }

    private func updateTiming(_ seconds: Double) {
        guard let item = player.currentItem, pendingResume == nil, status != .loading else { return }
        let itemDuration = item.duration.seconds
        if itemDuration.isFinite, itemDuration > 0 { duration = itemDuration }
        if !seeking, seconds.isFinite { position = max(0, seconds) }
        let clockAdvancing = !seeking && scenePhase == .active && player.timeControlStatus == .playing
        if panoramaPresentation == .waiting, frameDeadline.reached(playhead: seconds, isPlaying: clockAdvancing) {
            recoverPanorama(.noFrame)
            if isExternalPlayback { return }
        }
        if !nativeVideoReady, !nativeVideoTimedOut,
           nativeVideoDeadline.reached(playhead: seconds, isPlaying: clockAdvancing) {
            nativeVideoTimedOut = true
            if let relay { captureRelayEvidence(from: relay) }
            if !vrSettings.usesMetal, switchFromNativeToMPV() { return }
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
    private func switchFromNativeToMPV() -> Bool {
        guard currentInput?.route.mode == .directPlay, !isExternalPlayback, !switchedFromNative,
              videoTrackCount != 0, primaryRelayFailure == nil, localMediaURL != nil else { return false }
        switchedFromNative = true
        let playhead = position
        detachNativePlayer()
        seekGeneration += 1
        seeking = false
        startMPV(at: playhead)
        return true
    }

    private func startMPV(at playhead: Double) {
        status = .loading
        pendingResume = playhead
        itemReachedReady = false
        resetVideoOutput()
        panoramaPresentation = .waiting
        isExternalPlayback = true
        if let relay { captureRelayEvidence(from: relay) }
    }

    func attachMPVSurface(_ layer: MPVMetalLayer, generation: Int, projection: String) {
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
                if let relay = self.relay { self.captureRelayEvidence(from: relay) }
            }
        }
        do {
            let playback = try MPVPlayback(localURL: localMediaURL, resume: resume, rate: rate,
                                           stream: currentInput?.route.source.videoStream, layer: layer,
                                           shader: shader, projection: projection)
            mpvPlayback = playback
            playback.startEvents { [weak self] playback in
                guard let self, self.transportGeneration == generation, self.mpvPlayback === playback else { return }
                self.sampleMPV(playback)
            }
        } catch {
            mpvErrorCode = (error as? MPVPlayback.Failure)?.code
            fail(.externalOpening, error: nil)
        }
    }

    func updateMPVProjection(_ projection: String, generation: Int) {
        guard generation == transportGeneration else { return }
        mpvPlayback?.updateProjection(projection)
    }

    private func sampleMPV(_ playback: MPVPlayback) {
        let snapshot = playback.sample()
        if let code = snapshot.errorCode {
            mpvErrorCode = code
            fail(itemReachedReady ? .reading : .externalOpening, error: nil)
            return
        }
        if let seconds = snapshot.duration, seconds > 0 { duration = seconds }
        let now = ProcessInfo.processInfo.systemUptime
        if let seconds = snapshot.position, !snapshot.seeking || snapshot.seekCompleted,
           snapshot.seekCompleted || snapshot.seekError != nil || now - lastMPVTimelineUpdate >= 0.1 {
            position = max(0, seconds)
            lastMPVTimelineUpdate = now
        }
        mpvPaused = snapshot.paused
        mpvBuffering = snapshot.buffering
        mpvCanSeek = snapshot.canSeek
        isSeekingMPV = snapshot.loaded && snapshot.seeking
        bufferedPosition = position + (isSeekingMPV ? 0 : max(0, snapshot.cacheDuration))
        if snapshot.seekCompleted || snapshot.seekError != nil {
            mpvSeekTarget = nil
            if let relay { captureRelayEvidence(from: relay) }
        }
        if let code = snapshot.seekError { mpvSeekError = code }
        if snapshot.ended {
            if duration > 0 { position = duration }
            status = .ended
            isPlaying = false
            if panoramaPresentation == .waiting { finishPanoramaWithFailure(.noFrame) }
            if didReportStart {
                reporter?.send(.stopped(seconds: position, tracks: currentTrackSelection()))
                didReportStart = false
            }
            stopMPV()
            deactivateAudio()
            return
        }
        guard snapshot.loaded else { return }
        let becameReady = !itemReachedReady
        if becameReady {
            itemReachedReady = true
            status = .ready
            if let route = currentInput?.route { trackSelectionNotice = playback.applyRequestedTracks(route) }
        }
        if becameReady {
            mpvTracks = snapshot.tracks
            audioOptions = mpvTracks.filter { $0.type == "audio" }.map(\.option)
            subtitleOptions = mpvTracks.filter { $0.type == "sub" }.map(\.option)
            canDisableSubtitle = !subtitleOptions.isEmpty
        }
        selectedAudioID = snapshot.selectedAudio
        selectedSubtitleID = snapshot.selectedSubtitle
        subtitleText = snapshot.subtitleText
        videoTrackCount = snapshot.videoTrackCount
        mpvUsesHardware = snapshot.hardwareDecode
        mpvDroppedFrames = snapshot.droppedFrames
        mpvHardwareFormat = snapshot.hardwareFormat
        mpvProjectingVideoPlanes = snapshot.projectingVideoPlanes
        if let width = snapshot.decodedWidth, let height = snapshot.decodedHeight, width > 0, height > 0 {
            mpvDecodedSize = "\(width) × \(height)"
        }
        if let stereo = snapshot.stereo, automaticVRFormat.packing == .automatic, automaticVRFormat.stereo != stereo {
            automaticVRFormat.stereo = stereo
            automaticVRFormat.packing = .automatic
            if manualVRFormat == nil { applyVRFormat(automaticVRFormat) }
        }
        if becameReady { activatePlayback() }
        guard status != .failed else { return }
        status = isPlaying && snapshot.buffering ? .buffering : .ready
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
        if didReportStart, mpvSeekTarget == nil, snapshot.seekCompleted || currentTrackSelection() != lastReportedTracks
            || (isPlaying && now - lastReport >= 10) { sendProgress() }
    }

    private func stopMPV() {
        mpvPlayback?.close()
        mpvPlayback = nil
        mpvSeekTarget = nil
        isSeekingMPV = false
    }

    private func sendProgress() {
        guard didReportStart else { return }
        lastReport = ProcessInfo.processInfo.systemUptime
        let tracks = currentTrackSelection()
        reporter?.send(.progress(seconds: position, isPaused: !isPlaying, tracks: tracks))
        lastReportedTracks = tracks
    }

    func togglePlayback() {
        guard scenePhase == .active, !isAudioInterrupted else { return }
        guard status == .ready || status == .buffering else { return }
        if isPlaying {
            pause()
        } else {
            resume()
        }
    }

    private func pause() {
        frameDeadline.reset()
        guard isPlaying else { return }
        isPlaying = false
        if let mpvPlayback { mpvPlayback.setPaused(true) }
        else { player.pause() }
        if status == .buffering { status = .ready }
        sendProgress()
    }

    private func resume() {
        guard scenePhase == .active, !isAudioInterrupted else { return }
        guard status == .ready || status == .buffering || status == .loading else { return }
        isPlaying = true
        guard status != .loading, !seeking || didReportStart else { return }
        activatePlayback()
        if status != .failed { sendProgress() }
    }

    func setRate(_ newRate: Float) {
        guard newRate.isFinite, (0.5...2).contains(newRate), rate != newRate else { return }
        rate = newRate
        if let mpvPlayback {
            mpvPlayback.setRate(newRate)
            return
        }
        player.defaultRate = rate
        if player.timeControlStatus == .playing { player.rate = rate }
    }

    func skip(_ seconds: Double) { seek(to: position + seconds) }

    func seek(to seconds: Double) {
        guard canSeek, status != .ended else { return }
        seekInternal(to: seconds) { [weak self] in
            guard let self else { return }
            if self.didReportStart { self.sendProgress() }
            else { self.activatePlayback() }
        }
    }

    private func seekInternal(to seconds: Double, then: @escaping @MainActor () -> Void) {
        guard seconds.isFinite else { return }
        let target = duration > 0 ? min(duration, max(0, seconds)) : max(0, seconds)
        if let mpvPlayback {
            let result = mpvPlayback.seek(to: target)
            mpvSeekError = result < 0 ? result : nil
            guard result >= 0 else { return }
            frameDeadline.reset()
            subtitleText = ""
            bufferedPosition = position
            mpvSeekTarget = target
            isSeekingMPV = true
            if let relay { captureRelayEvidence(from: relay) }
            return
        }
        seekGeneration += 1
        let revision = seekGeneration
        let transport = transportGeneration
        seeking = true
        frameDeadline.reset()
        subtitleText = ""
        position = target
        player.seek(to: CMTime(seconds: target, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] finished in
            Task { @MainActor in
                guard let self, revision == self.seekGeneration, transport == self.transportGeneration else { return }
                self.seeking = false
                self.updateTiming(self.player.currentTime().seconds)
                if finished || !self.didReportStart { then() }
            }
        }
    }

    func resetView() {
        vrSettings.yaw = 0
        vrSettings.pitch = 0
        resetGeneration += 1
    }

    func selectProjection(_ projection: VRProjection) {
        var format = VRVideoFormat(settings: vrSettings)
        format.projection = projection
        if projection == .flat { format.stereo = .mono; format.packing = .automatic }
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
        if manuallyChangedView {
            settings.yaw = 0
            settings.pitch = 0
        }
        vrSettings = settings
        if manuallyChangedView { resetGeneration += 1 }
        if settings.usesMetal, prior != format, case .failed = panoramaPresentation { retryPanorama() }
    }

    func setScenePhase(_ phase: ScenePhase) {
        guard phase != scenePhase else { return }
        let prior = scenePhase
        scenePhase = phase
        switch phase {
        case .active:
            let shouldResume = resumeAfterInactive
            resumeAfterInactive = false
            if shouldResume { resume() }
        case .inactive:
            if prior == .active { resumeAfterInactive = isPlaying }
            pause()
        case .background:
            resumeAfterInactive = false
            interruptedWhilePlaying = false
            pause()
            deactivateAudio()
        @unknown default:
            resumeAfterInactive = false
            pause()
        }
    }

    private func audioInterrupted(type: UInt?, options: UInt) {
        switch type.flatMap(AVAudioSession.InterruptionType.init(rawValue:)) {
        case .began:
            interruptedWhilePlaying = isPlaying || resumeAfterInactive
            isAudioInterrupted = true
            resumeAfterInactive = false
            audioSessionActive = false
            pause()
        case .ended:
            isAudioInterrupted = false
            if interruptedWhilePlaying, AVAudioSession.InterruptionOptions(rawValue: options).contains(.shouldResume) {
                if scenePhase == .inactive { resumeAfterInactive = true }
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
        for code in PlaybackSystemErrorCode.chain(for: error) where !systemErrors.contains(code) {
            systemErrors.append(code)
        }
        if let itemError = player.currentItem?.errorLog()?.events.last {
            let domain: String? = itemError.errorDomain
            let code = PlaybackSystemErrorCode(domain: domain ?? "", code: itemError.errorStatusCode)
            if !systemErrors.contains(code) { systemErrors.append(code) }
        }
        guard status != .failed else { return }
        pendingResume = nil
        seekGeneration += 1
        seeking = false
        pause()
        failurePhase = phase
        errorMessage = primaryRelayFailure?.message ?? phase.message
        status = .failed
        stopMPV()
        if let relay {
            relay.stop()
            captureRelayEvidence(from: relay)
        }
        relay = nil
    }

    private func captureRelayEvidence(from relay: MediaRelay) {
        let generation = transportGeneration
        Task { [weak self] in
            let evidence = await relay.diagnosticEvidence()
            guard let self, generation == self.transportGeneration else { return }
            self.relayEvidence = evidence
        }
    }

    private func releaseTransport() {
        transportGeneration += 1
        detachNativePlayer()
        stopMPV()
        if let audioInterruptionObserver { NotificationCenter.default.removeObserver(audioInterruptionObserver) }
        audioInterruptionObserver = nil
        isExternalPlayback = false
        localMediaURL = nil
        mpvTracks = []
        resetVideoOutput()
        relay?.stop()
        relay = nil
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
        if audioSessionActive { try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation) }
        audioSessionActive = false
    }

    func panoramaEvent(_ event: PanoramaSurfaceEvent, generation: Int) {
        guard needsVideoOutput, videoOutputGeneration == generation else { return }
        switch event {
        case .frameDisplayed:
            panoramaPresentation = .displayed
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
        guard generation == transportGeneration, !isExternalPlayback else { return }
        if ready {
            nativeVideoReady = true
            nativeVideoTimedOut = false
        }
    }

    func retryPanorama() {
        guard !isExternalPlayback, needsVideoOutput, case .failed = panoramaPresentation else { return }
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
        if isExternalPlayback {
            panoramaPresentation = .failed(issue)
            return
        }
        if let item = player.currentItem, let videoOutput { item.remove(videoOutput) }
        resetVideoOutput()
        detachSubtitleOutput()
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
            detachSubtitleOutput()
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
        let requestedBuffer = alternateOutput ?? (extended ? .extended : .nv12)
        if videoOutput == nil || requestedBuffer != outputBuffer {
            if let videoOutput { item.remove(videoOutput) }
            let output: AVPlayerItemVideoOutput
            if requestedBuffer == .extended {
                let colorProperties = [
                    AVVideoColorPrimariesKey: AVVideoColorPrimaries_P3_D65,
                    AVVideoTransferFunctionKey: AVVideoTransferFunction_Linear,
                    AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_2020
                ]
                output = AVPlayerItemVideoOutput(outputSettings: [
                    AVVideoAllowWideColorKey: true,
                    AVVideoColorPropertiesKey: colorProperties,
                    kCVPixelBufferPixelFormatTypeKey as String: NSNumber(value: kCVPixelFormatType_64RGBAHalf),
                    kCVPixelBufferMetalCompatibilityKey as String: true,
                    kCVPixelBufferIOSurfacePropertiesKey as String: [String: String]()
                ])
            } else {
                let format = requestedBuffer == .nv12 ? kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange : kCVPixelFormatType_32BGRA
                output = AVPlayerItemVideoOutput(pixelBufferAttributes: [
                    kCVPixelBufferPixelFormatTypeKey as String: NSNumber(value: format),
                    kCVPixelBufferMetalCompatibilityKey as String: true,
                    kCVPixelBufferIOSurfacePropertiesKey as String: [String: String]()
                ])
            }
            item.add(output)
            videoOutputGeneration += 1
            videoOutput = output
            outputBuffer = requestedBuffer
            wantsEDR = requestedBuffer == .extended
            panoramaPresentation = .waiting
            frameDeadline.reset()
            if item === player.currentItem, item.status == .readyToPlay, !isPlaying, !seeking,
               scenePhase == .active, position > 0 || didReportStart {
                seekInternal(to: position) {}
            }
        }
        if subtitleOutput == nil {
            let generation = subtitleOutputGeneration
            let output = AVPlayerItemLegibleOutput(mediaSubtypesForNativeRepresentation: [])
            let delegate = SubtitleOutputDelegate { [weak self] text in
                guard let self, generation == self.subtitleOutputGeneration, self.subtitleOutput != nil else { return }
                self.subtitleText = text
            }
            output.setDelegate(delegate, queue: .main)
            item.add(output)
            subtitleOutput = output
            subtitleDelegate = delegate
        }
    }

    private func detachSubtitleOutput() {
        if let item = player.currentItem, let subtitleOutput { item.remove(subtitleOutput) }
        subtitleOutputGeneration += 1
        subtitleOutput = nil
        subtitleDelegate = nil
        subtitleText = ""
    }

    private func loadTrackGroups(from item: AVPlayerItem, generation: Int, loaded: (@MainActor () -> Void)? = nil) {
        tracksTask?.cancel()
        tracksTask = Task { [weak self, weak item] in
            guard let item, let route = self?.currentInput?.route else { return }
            let tracks = await NativePlaybackTracks.load(from: item, route: route)
            guard let self, !Task.isCancelled, generation == self.transportGeneration else { return }
            self.nativeTracks = tracks
            self.canDisableSubtitle = tracks.canDisableSubtitle
            self.audioOptions = tracks.audioOptions
            self.subtitleOptions = tracks.subtitleOptions
            self.trackSelectionNotice = tracks.applyRequestedSelection(on: item, route: route)
            self.refreshTrackSelection()
            loaded?()
        }
    }

    private func detectStreamRange(for item: AVPlayerItem, generation: Int) {
        colorProbeTask?.cancel()
        colorProbeTask = Task { [weak self, weak item] in
            guard let item else { return }
            async let knownVideo = try? item.asset.loadTracks(withMediaType: .video)
            async let knownHDR = try? item.asset.loadTracks(withMediaCharacteristic: .containsHDRVideo)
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

    private func refreshTrackSelection() {
        guard let item = player.currentItem else { return }
        selectedAudioID = nativeTracks?.selectedAudioID(in: item)
        let subtitleID = nativeTracks?.selectedSubtitleID(in: item)
        if subtitleID != selectedSubtitleID { subtitleText = "" }
        selectedSubtitleID = subtitleID
        if didReportStart, currentTrackSelection() != lastReportedTracks { sendProgress() }
    }

    func currentTrackSelection() -> PlaybackTrackSelection {
        if isExternalPlayback {
            let audio = mpvTracks.first { $0.type == "audio" && $0.id == selectedAudioID }
            let subtitle = mpvTracks.first { $0.type == "sub" && $0.id == selectedSubtitleID }
            return PlaybackTrackSelection(audioStreamIndex: audio?.streamIndex, subtitleStreamIndex: subtitle?.streamIndex)
        }
        guard let route = currentInput?.route, let item = player.currentItem, let nativeTracks else {
            return PlaybackTrackSelection(audioStreamIndex: nil, subtitleStreamIndex: nil)
        }
        return nativeTracks.actualSelection(in: item, route: route)
    }

    func selectAudio(_ id: String) {
        if let mpvPlayback {
            mpvPlayback.selectAudio(id)
            return
        }
        guard let item = player.currentItem else { return }
        nativeTracks?.selectAudio(id, on: item)
        refreshTrackSelection()
    }

    func selectSubtitle(_ id: String?) {
        if let mpvPlayback {
            mpvPlayback.selectSubtitle(id)
            subtitleText = ""
            return
        }
        guard let item = player.currentItem else { return }
        nativeTracks?.selectSubtitle(id, on: item)
        subtitleText = ""
        refreshTrackSelection()
    }

    var diagnostics: String {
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
            "播放引擎 \(isExternalPlayback ? "mpv" : "AVPlayer")",
            "\(isExternalPlayback ? "首帧视口" : "渲染画面") \(width) × \(height)",
            "\(isExternalPlayback ? "mpv 估计包缓冲" : "缓冲") \(String(format: "%.1f", max(0, bufferedPosition - position))) 秒",
            "硬件解码能力 \(hardware)"
        ]
        if let failurePhase { lines.append("失败阶段 \(failurePhase.rawValue)") }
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
            if let mpvErrorCode { lines.append("mpv 错误 \(mpvErrorCode)") }
            if switchedFromNative { lines.append("原片 已从 AVPlayer 切换至 mpv") }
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
        return lines.joined(separator: "\n")
    }
}

private final class SubtitleOutputDelegate: NSObject, AVPlayerItemLegibleOutputPushDelegate {
    let update: @MainActor (String) -> Void

    init(update: @escaping @MainActor (String) -> Void) { self.update = update }

    func legibleOutput(_ output: AVPlayerItemLegibleOutput, didOutputAttributedStrings strings: [NSAttributedString],
                       nativeSampleBuffers nativeSamples: [Any], forItemTime itemTime: CMTime) {
        let text = strings.prefix(4).map { String($0.string.prefix(400)) }.joined(separator: "\n")
        Task { @MainActor [update] in update(text) }
    }

    func outputSequenceWasFlushed(_ output: AVPlayerItemOutput) {
        Task { @MainActor [update] in update("") }
    }
}
