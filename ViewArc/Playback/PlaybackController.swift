import AVFoundation
import CoreMedia
import CoreVideo
import Foundation
import Observation
import UIKit
import VideoToolbox
import ViewArcCore

@MainActor
@Observable
final class PlaybackController {
    let player = AVPlayer()
    private(set) var status: PlaybackStatus = .idle
    private(set) var errorMessage: String?
    private(set) var renderingError: String?
    private(set) var position: Double = 0
    private(set) var duration: Double = 0
    private(set) var bufferedPosition: Double = 0
    private(set) var rate: Float = 1
    private(set) var isPlaying = false
    private(set) var audioOptions: [PlaybackTrack] = []
    private(set) var subtitleOptions: [PlaybackTrack] = []
    private(set) var selectedAudioID: String?
    private(set) var selectedSubtitleID: String?
    private(set) var resetGeneration = 0
    private(set) var transportGeneration = 0
    private(set) var videoOutput: AVPlayerItemVideoOutput?
    private(set) var wantsEDR = false
    private(set) var subtitleText = ""
    var vrSettings = VRSettings() {
        didSet {
            if vrSettings.usesMetal != oldValue.usesMetal { synchronizeVideoOutput() }
        }
    }

    @ObservationIgnored private var currentInput: PlaybackInput?
    @ObservationIgnored private var relay: MediaRelay?
    @ObservationIgnored private var reporter: PlaybackReportQueue?
    @ObservationIgnored private var didReportStart = false
    @ObservationIgnored private var lastReport: TimeInterval = 0
    @ObservationIgnored private var statusObservation: NSKeyValueObservation?
    @ObservationIgnored private var timeControlObservation: NSKeyValueObservation?
    @ObservationIgnored private var timeObserver: Any?
    @ObservationIgnored private var notifications: [NSObjectProtocol] = []
    @ObservationIgnored private var tracksTask: Task<Void, Never>?
    @ObservationIgnored private var audioGroup: AVMediaSelectionGroup?
    @ObservationIgnored private var subtitleGroup: AVMediaSelectionGroup?
    @ObservationIgnored private var subtitleOutput: AVPlayerItemLegibleOutput?
    @ObservationIgnored private var subtitleDelegate: SubtitleOutputDelegate?
    @ObservationIgnored private var assetHasHDR = false
    @ObservationIgnored private var pendingResume: Double?
    @ObservationIgnored private var seeking = false
    @ObservationIgnored private var seekGeneration = 0
    @ObservationIgnored private var audioSessionActive = false
    @ObservationIgnored private var interruptedWhilePlaying = false

    init() {
        player.allowsExternalPlayback = false
        player.automaticallyWaitsToMinimizeStalling = true
    }

    func open(_ input: PlaybackInput) async {
        close()
        currentInput = input
        vrSettings = input.settings
        if let report = input.report { reporter = PlaybackReportQueue(report: report) }
        await startTransport(input, from: input.resumeSeconds)
    }

    func retry() async {
        guard let input = currentInput, status == .failed else { return }
        let savedPosition = position
        releaseTransport()
        await startTransport(input, from: savedPosition)
    }

    func close() {
        if didReportStart { reporter?.send(.stopped(seconds: position)) }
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
        position = resume.isFinite ? max(0, resume) : 0
        duration = 0
        lastReport = ProcessInfo.processInfo.systemUptime
        isPlaying = true
        pendingResume = position
        let relay = MediaRelay(authorization: input.authorization, mode: input.route.mode)
        self.relay = relay
        do {
            let localURL = try await relay.start(with: input.route.url)
            try Task.checkCancellation()
            guard generation == transportGeneration else { return }
            try configureAudio()
            let item = AVPlayerItem(url: localURL)
            player.replaceCurrentItem(with: item)
            observe(item, generation: generation)
        } catch is CancellationError {
            if generation == transportGeneration { close() }
        } catch {
            guard generation == transportGeneration else { return }
            fail("无法打开媒体流，请检查服务器和网络连接。")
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
                guard let self, generation == self.transportGeneration else { return }
                self.updateTimeControl()
            }
        }
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.25, preferredTimescale: 600), queue: .main) { [weak self] time in
            Task { @MainActor in
                guard let self, generation == self.transportGeneration else { return }
                self.updateTiming(time.seconds)
            }
        }
        let center = NotificationCenter.default
        notifications = [
            center.addObserver(forName: AVPlayerItem.didPlayToEndTimeNotification, object: item, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    guard let self, generation == self.transportGeneration else { return }
                    self.status = .ended
                    self.isPlaying = false
                    self.updateTiming(self.player.currentTime().seconds)
                    if self.didReportStart { self.reporter?.send(.stopped(seconds: self.position)) }
                    self.didReportStart = false
                }
            },
            center.addObserver(forName: AVPlayerItem.failedToPlayToEndTimeNotification, object: item, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    guard let self, generation == self.transportGeneration else { return }
                    self.fail("播放中断。你可以重试当前媒体流。")
                }
            },
            center.addObserver(forName: AVPlayerItem.playbackStalledNotification, object: item, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    guard let self, generation == self.transportGeneration, self.isPlaying else { return }
                    self.status = .buffering
                }
            },
            center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    guard let self, generation == self.transportGeneration else { return }
                    self.interruptedWhilePlaying = false
                    self.pause()
                }
            },
            center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] notice in
                let type = notice.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
                let options = notice.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
                Task { @MainActor in
                    guard let self, generation == self.transportGeneration else { return }
                    self.audioInterrupted(type: type, options: options)
                }
            }
        ]
    }

    private func itemStatusChanged(generation: Int) {
        guard generation == transportGeneration, let item = player.currentItem else { return }
        switch item.status {
        case .readyToPlay:
            guard let resume = pendingResume else { return }
            pendingResume = nil
            let mediaDuration = item.duration.seconds
            if mediaDuration.isFinite, mediaDuration > 0 { duration = mediaDuration }
            status = .ready
            synchronizeVideoOutput()
            if resume > 0.1 {
                seekInternal(to: resume) { [weak self] in self?.activatePlayback() }
            } else {
                activatePlayback()
            }
            loadTrackGroups(from: item, generation: generation)
        case .failed:
            fail("设备未能播放该媒体流。请重试，或从详情页选择兼容播放。")
        case .unknown:
            break
        @unknown default:
            fail("系统无法识别当前播放状态。")
        }
    }

    private func activatePlayback() {
        if isPlaying {
            player.defaultRate = rate
            player.play()
        }
        if !didReportStart {
            reporter?.send(.started(seconds: position, isPaused: !isPlaying))
            didReportStart = true
        }
    }

    private func updateTimeControl() {
        guard status == .ready || status == .buffering else { return }
        status = isPlaying && player.timeControlStatus == .waitingToPlayAtSpecifiedRate ? .buffering : .ready
    }

    private func updateTiming(_ seconds: Double) {
        guard let item = player.currentItem, pendingResume == nil else { return }
        let itemDuration = item.duration.seconds
        if itemDuration.isFinite, itemDuration > 0 { duration = itemDuration }
        if !seeking, seconds.isFinite { position = max(0, seconds) }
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

    private func sendProgress() {
        guard didReportStart else { return }
        lastReport = ProcessInfo.processInfo.systemUptime
        reporter?.send(.progress(seconds: position, isPaused: !isPlaying))
    }

    func togglePlayback() {
        guard status == .ready || status == .buffering || status == .ended else { return }
        if isPlaying {
            pause()
        } else if status == .ended {
            status = .ready
            isPlaying = true
            seekInternal(to: 0) { [weak self] in self?.activatePlayback() }
        } else {
            resume()
        }
    }

    private func pause() {
        guard isPlaying else { return }
        isPlaying = false
        player.pause()
        if status == .buffering { status = .ready }
        sendProgress()
    }

    private func resume() {
        guard status == .ready || status == .buffering else { return }
        do {
            if !audioSessionActive { try configureAudio() }
            isPlaying = true
            activatePlayback()
            sendProgress()
        } catch {
            fail("系统音频当前不可用，可以稍后重试。")
        }
    }

    func setRate(_ newRate: Float) {
        guard newRate.isFinite, (0.5...2).contains(newRate), rate != newRate else { return }
        rate = newRate
        player.defaultRate = rate
        if player.timeControlStatus == .playing { player.rate = rate }
    }

    func skip(_ seconds: Double) { seek(to: position + seconds) }

    func seek(to seconds: Double) {
        guard status == .ready || status == .buffering || status == .ended else { return }
        if status == .ended { status = .ready }
        seekInternal(to: seconds) { [weak self] in
            guard let self else { return }
            if self.didReportStart { self.sendProgress() }
            else { self.activatePlayback() }
        }
    }

    private func seekInternal(to seconds: Double, then: @escaping @MainActor () -> Void) {
        guard seconds.isFinite else { return }
        let target = duration > 0 ? min(duration, max(0, seconds)) : max(0, seconds)
        seekGeneration += 1
        let revision = seekGeneration
        let transport = transportGeneration
        seeking = true
        subtitleText = ""
        position = target
        player.seek(to: CMTime(seconds: target, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            Task { @MainActor in
                guard let self, revision == self.seekGeneration, transport == self.transportGeneration else { return }
                self.seeking = false
                self.updateTiming(self.player.currentTime().seconds)
                then()
            }
        }
    }

    func resetView() {
        vrSettings.yaw = 0
        vrSettings.pitch = 0
        resetGeneration += 1
    }

    private func audioInterrupted(type: UInt?, options: UInt) {
        switch type.flatMap(AVAudioSession.InterruptionType.init(rawValue:)) {
        case .began:
            interruptedWhilePlaying = isPlaying
            audioSessionActive = false
            pause()
        case .ended:
            if interruptedWhilePlaying, AVAudioSession.InterruptionOptions(rawValue: options).contains(.shouldResume) {
                resume()
            }
            interruptedWhilePlaying = false
        default:
            break
        }
    }

    private func fail(_ message: String) {
        pause()
        status = .failed
        errorMessage = message
        relay?.stop()
        relay = nil
    }

    private func releaseTransport() {
        transportGeneration += 1
        tracksTask?.cancel()
        tracksTask = nil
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
        videoOutput = nil
        wantsEDR = false
        assetHasHDR = false
        renderingError = nil
        relay?.stop()
        relay = nil
        isPlaying = false
        bufferedPosition = 0
        pendingResume = nil
        seeking = false
        audioOptions = []
        subtitleOptions = []
        audioGroup = nil
        subtitleGroup = nil
        selectedAudioID = nil
        selectedSubtitleID = nil
        interruptedWhilePlaying = false
        if audioSessionActive { try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation) }
        audioSessionActive = false
    }

    func setRenderingError(_ message: String?) { renderingError = message }

    private func synchronizeVideoOutput() {
        guard let item = player.currentItem else { return }
        guard vrSettings.usesMetal else {
            if let videoOutput { item.remove(videoOutput) }
            videoOutput = nil
            wantsEDR = false
            renderingError = nil
            detachSubtitleOutput()
            return
        }
        guard item.status == .readyToPlay else { return }
        let sourceRange = currentInput?.route.source.videoStream?.videoRange?.lowercased() ?? ""
        let sourceRangeType = currentInput?.route.source.videoStream?.videoRangeType?.lowercased() ?? ""
        let isHDR = assetHasHDR || sourceRange == "hdr" || sourceRangeType.contains("hdr") || sourceRangeType.contains("hlg") || sourceRangeType.contains("dovi")
        let extended = isHDR && AVPlayer.eligibleForHDRPlayback
        if videoOutput == nil || extended != wantsEDR {
            if let videoOutput { item.remove(videoOutput) }
            let output: AVPlayerItemVideoOutput
            if extended {
                let colorProperties = [
                    AVVideoColorPrimariesKey: AVVideoColorPrimaries_P3_D65,
                    AVVideoTransferFunctionKey: AVVideoTransferFunction_Linear,
                    AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_2020
                ]
                output = AVPlayerItemVideoOutput(outputSettings: [
                    AVVideoAllowWideColorKey: true,
                    AVVideoColorPropertiesKey: colorProperties,
                    kCVPixelBufferPixelFormatTypeKey as String: NSNumber(value: kCVPixelFormatType_64RGBAHalf),
                    kCVPixelBufferMetalCompatibilityKey as String: true
                ])
            } else {
                let colorProperties = [
                    AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                    AVVideoTransferFunctionKey: AVVideoTransferFunction_IEC_sRGB,
                    AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2
                ]
                output = AVPlayerItemVideoOutput(outputSettings: [
                    AVVideoAllowWideColorKey: false,
                    AVVideoColorPropertiesKey: colorProperties,
                    kCVPixelBufferPixelFormatTypeKey as String: NSNumber(value: kCVPixelFormatType_32BGRA),
                    kCVPixelBufferMetalCompatibilityKey as String: true
                ])
            }
            item.add(output)
            videoOutput = output
            wantsEDR = extended
        }
        if subtitleOutput == nil {
            let generation = transportGeneration
            let output = AVPlayerItemLegibleOutput(mediaSubtypesForNativeRepresentation: [])
            let delegate = SubtitleOutputDelegate { [weak self] text in
                guard let self, generation == self.transportGeneration, self.subtitleOutput != nil else { return }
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
        subtitleOutput = nil
        subtitleDelegate = nil
        subtitleText = ""
    }

    private func loadTrackGroups(from item: AVPlayerItem, generation: Int) {
        tracksTask?.cancel()
        tracksTask = Task { [weak self, weak item] in
            guard let item else { return }
            async let audible = try? item.asset.loadMediaSelectionGroup(for: .audible)
            async let legible = try? item.asset.loadMediaSelectionGroup(for: .legible)
            async let hdr = try? item.asset.loadTracks(withMediaCharacteristic: .containsHDRVideo)
            let (audio, subtitles, hdrTracks) = await (audible, legible, hdr)
            guard let self, !Task.isCancelled, generation == self.transportGeneration else { return }
            self.audioGroup = audio
            self.subtitleGroup = subtitles
            if let audio {
                self.audioOptions = self.trackOptions(for: audio)
                self.selectedAudioID = self.selectionID(for: audio, in: item)
            }
            if let subtitles {
                self.subtitleOptions = self.trackOptions(for: subtitles)
                self.selectedSubtitleID = self.selectionID(for: subtitles, in: item)
            }
            self.assetHasHDR = !(hdrTracks?.isEmpty ?? true)
            self.synchronizeVideoOutput()
        }
    }

    private func trackOptions(for group: AVMediaSelectionGroup) -> [PlaybackTrack] {
        group.options.enumerated().map { offset, option in
            PlaybackTrack(id: String(offset), title: option.displayName)
        }
    }

    private func selectionID(for group: AVMediaSelectionGroup, in item: AVPlayerItem) -> String? {
        guard let selected = item.currentMediaSelection.selectedMediaOption(in: group),
              let index = group.options.firstIndex(of: selected) else { return nil }
        return String(index)
    }

    func selectAudio(_ id: String) {
        guard let group = audioGroup, let index = Int(id), group.options.indices.contains(index),
              let item = player.currentItem else { return }
        item.select(group.options[index], in: group)
        selectedAudioID = id
    }

    func selectSubtitle(_ id: String?) {
        guard let group = subtitleGroup, let item = player.currentItem else { return }
        if let id {
            guard let index = Int(id), group.options.indices.contains(index) else { return }
            item.select(group.options[index], in: group)
        } else {
            item.select(nil, in: group)
        }
        subtitleText = ""
        selectedSubtitleID = id
    }

    var diagnostics: String {
        let current = player.currentItem
        let videoSize = current?.presentationSize ?? .zero
        let access = current?.accessLog()?.events.last
        let hardware = [("H.264", kCMVideoCodecType_H264), ("HEVC", kCMVideoCodecType_HEVC),
                        ("VP9", kCMVideoCodecType_VP9), ("AV1", kCMVideoCodecType_AV1)]
            .map { "\($0.0) \(VTIsHardwareDecodeSupported($0.1) ? "✓" : "×")" }.joined(separator: " · ")
        var lines = [
            "播放方式 \(currentInput.map { String(describing: $0.route.mode) } ?? "未知")",
            "画面 \(Int(videoSize.width.rounded())) × \(Int(videoSize.height.rounded()))",
            "缓冲 \(String(format: "%.1f", max(0, bufferedPosition - position))) 秒",
            "硬件解码能力 \(hardware)"
        ]
        // Only known codec names and numeric fields from the server enter exported diagnostics.
        if let stream = currentInput?.route.source.videoStream {
            let knownCodecs: Set<String> = ["h264", "hevc", "h265", "av1", "vp9", "mpeg4", "mpeg2video"]
            if let codec = stream.codec?.lowercased(), knownCodecs.contains(codec) { lines.append("源视频编码 \(codec)") }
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
        if let code = current?.error.map({ ($0 as NSError).code }) { lines.append("系统播放错误 \(code)") }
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
