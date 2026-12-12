import AVFAudio
import AVFoundation
import Foundation
import SwiftUI
import ViewArcCore
import ViewArcPlaybackCore
import XCTest
@testable import ViewArc

final class PlaybackEngineLifecycleTests: XCTestCase {
    func testSimpleFillDoesNotNeedProjectionAndBitmapRemainsVisibleInWorldMode() {
        var settings = VRSettings()
        settings.flatFill = .fill
        XCTAssertFalse(settings.requiresProjection)
        XCTAssertTrue(settings.usesMetal)
        settings.flatFill = .stretch
        XCTAssertFalse(settings.requiresProjection)
        settings.horizontalFlip = true
        XCTAssertTrue(settings.requiresProjection)
        var subtitles = SubtitlePreferences()
        subtitles.presentation = .world
        XCTAssertTrue(subtitles.usesNativePresentation(codec: "pgs", headset: false))
        XCTAssertFalse(subtitles.usesNativePresentation(codec: "pgs", headset: true))
    }

    @MainActor
    func testSidecarCalibrationRejectsNearbyPointAndRestoresPerTrack() throws {
        let controller = SubtitleController()
        let media = UUID().uuidString
        let track = "first"
        let storage = "viewarc.subtitle.timing." + ThumbnailCacheKey.digest([media, track])
        defer { UserDefaults.standard.removeObject(forKey: storage) }
        let document = try SidecarSubtitleDocument(data: Data("1\n00:00:10,000 --> 00:00:12,000\nHello\n".utf8), format: .srt)
        controller.selectTiming(media: media, track: track)
        controller.use(document, url: URL(fileURLWithPath: "/fixture.srt"), codec: "srt", encoding: .automatic)
        XCTAssertTrue(controller.align(cue: 10, to: 11, second: false))
        XCTAssertFalse(controller.align(cue: 20, to: 21, second: true))
        XCTAssertTrue(controller.align(cue: 110, to: 113, second: true))
        XCTAssertEqual(controller.timeScale, 1.02, accuracy: 0.00001)
        XCTAssertEqual(controller.preferences.delaySeconds, 0.8, accuracy: 0.00001)
        controller.selectTiming(media: media, track: "second")
        XCTAssertEqual(controller.timeScale, 1)
        controller.selectTiming(media: media, track: track)
        XCTAssertEqual(controller.timeScale, 1.02, accuracy: 0.00001)
        XCTAssertEqual(controller.text(at: 11.5, engineText: ""), "Hello")
    }

    @MainActor
    func testSharedReportLaneDiscardsQueuedProgressAfterStop() async {
        let log = ReportLog()
        let lane = PlaybackReportLane()
        let old = PlaybackReportQueue(lane: lane) { await log.record($0) }
        let next = PlaybackReportQueue(lane: lane) { await log.record($0) }
        let tracks = PlaybackTrackSelection(audioStreamIndex: 1, subtitleStreamIndex: -1)
        old.send(.started(seconds: 0, isPaused: false, tracks: tracks))
        old.send(.progress(seconds: 6, isPaused: false, tracks: tracks))
        old.send(.stopped(seconds: 9, tracks: tracks))
        next.send(.started(seconds: 1, isPaused: false, tracks: tracks))
        await next.flush()
        let events = await log.events
        XCTAssertEqual(events, [.started(0, -1), .stopped(9, -1), .started(1, -1)])
        let progress = await log.progress
        XCTAssertTrue(progress.isEmpty)
    }

    func testFlatNativeEngineEligibilityUsesActualFormatAndSubtitleNeeds() {
        func eligible(codec: String = "h264", tag: String? = nil, audio: String = "aac",
                      styledSubtitle: Bool = false, projection: Bool = false) -> Bool {
            PlaybackEngineSelection.supportsNativeDirect(container: "mov,mp4", videoCodec: codec, videoTag: tag, audioCodec: audio,
                                                         requiresSubtitleRendering: styledSubtitle, projectionEnabled: projection)
        }
        XCTAssertTrue(eligible())
        XCTAssertTrue(eligible(codec: "hevc", tag: "hvc1"))
        XCTAssertFalse(eligible(codec: "hevc", tag: "hev1"))
        XCTAssertFalse(eligible(audio: "dts"))
        XCTAssertFalse(eligible(styledSubtitle: true))
        XCTAssertFalse(eligible(projection: true))
    }

    func testNativeSwitchCanRunOnceAndIsBlockedByAnUpstreamFailure() {
        func canSwitch(switched: Bool = false, upstreamFailed: Bool = false) -> Bool {
            PlaybackEngineSelection.canSwitchToMPV(permitted: true, usingMPV: false, switchedBefore: switched,
                                                    hasVideo: true, relayHadIssue: upstreamFailed, localURLAvailable: true)
        }
        XCTAssertTrue(canSwitch())
        XCTAssertFalse(canSwitch(switched: true))
        XCTAssertFalse(canSwitch(upstreamFailed: true))
    }

    func testLocalFilesUseNativeForSupportedFlatVideoAndDirectMetalForPanoramas() {
        func engine(container: String = "mp4", codec: String = "h264", tag: String? = nil,
                    panoramic: Bool = false, sidecarCodec: String? = nil) -> PlaybackEngineSelection.Engine {
            let file = URL(fileURLWithPath: "/local/video.\(container)")
            var streams = [MediaStreamInfo(localIndex: 0, kind: "Video", codec: codec, codecTag: tag)]
            if let sidecarCodec {
                streams.append(MediaStreamInfo(localIndex: 1, kind: "Subtitle", codec: sidecarCodec,
                    isTextSubtitleStream: sidecarCodec != "sup", externalPath: "/local/video.\(sidecarCodec)"))
            }
            let source = MediaSourceInfo(localID: "local-video", name: "Video", container: container, bitrate: nil,
                size: 1, path: file.path, runtimeTicks: nil, streams: streams,
                defaultAudioStreamIndex: nil, defaultSubtitleStreamIndex: nil)
            let route = PlaybackRoute(localFileURL: file, source: source, audioStreamIndex: nil,
                                      subtitleStreamIndex: sidecarCodec == nil ? -1 : 1)
            var settings = VRSettings()
            if panoramic { settings.projection = .vr360 }
            return PlaybackEngineSelection.engine(for: route, settings: settings, subtitles: .init())
        }
        XCTAssertEqual(engine(), .avPlayer)
        XCTAssertEqual(engine(container: "mov", codec: "hevc", tag: "hvc1"), .avPlayer)
        XCTAssertEqual(engine(codec: "hevc", tag: "hev1"), .mpv)
        XCTAssertEqual(engine(codec: "hevc"), .mpv)
        XCTAssertEqual(engine(container: "matroska"), .mpv)
        XCTAssertEqual(engine(container: "matroska", panoramic: true), .directMetal)
        XCTAssertEqual(engine(sidecarCodec: "srt"), .avPlayer)
        XCTAssertEqual(engine(panoramic: true, sidecarCodec: "sup"), .mpv)
    }

    @MainActor
    func testBackgroundAudioDisablesOnlyVideoAndForegroundRetainsSelectedRate() {
        let engine = MockPlaybackEngine()
        PlaybackEngineSuspension(backgroundAudio: true, pictureInPicture: false).apply(to: engine)
        engine.setVideoEnabled(true)
        engine.resume(at: 2.5)
        XCTAssertEqual(engine.commands, [.video(false), .video(true), .rate(2.5), .paused(false)])
    }

    @MainActor
    func testBackgroundPausesDefaultEngineAndKeepsActivePictureInPicture() {
        let engine = MockPlaybackEngine()
        PlaybackEngineSuspension(backgroundAudio: true, pictureInPicture: true).apply(to: engine)
        XCTAssertTrue(engine.commands.isEmpty)
        PlaybackEngineSuspension(backgroundAudio: false, pictureInPicture: false).apply(to: engine)
        XCTAssertEqual(engine.commands, [.paused(true)])
    }

    @MainActor
    func testPreviousPartStopsBeforeTheNextPartStarts() async {
        let log = ReportLog()
        let old = PlaybackReportQueue { await log.record($0) }
        let tracks = PlaybackTrackSelection(audioStreamIndex: 1, subtitleStreamIndex: -1)
        old.send(.started(seconds: 2, isPaused: false, tracks: tracks))
        old.send(.stopped(seconds: 8, tracks: tracks))
        let next = PlaybackReportQueue(after: old.previous) { await log.record($0) }
        next.send(.started(seconds: 0, isPaused: false, tracks: tracks))
        await next.flush()
        let events = await log.events
        XCTAssertEqual(events, [.started(2, -1), .stopped(8, -1), .started(0, -1)])
    }

    @MainActor
    func testAudioInterruptionGatesOrderedDubbingChunksUntilPlaybackReactivates() {
        let lifecycle = AudioLifecycleController()
        var timeline = TranslationDubbingQueue()
        var wantsResume = false
        lifecycle.observe { event in
            switch event {
            case .interruptionBegan: timeline.interrupted = true
            case .interruptionEnded(let shouldResume): wantsResume = shouldResume
            default: break
            }
        }
        defer { lifecycle.stopObserving() }

        let session = AVAudioSession.sharedInstance()
        let center = NotificationCenter.default
        center.post(name: AVAudioSession.interruptionNotification, object: session, userInfo: [
            AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue
        ])
        let pcm = Data(repeating: 0, count: 4_800)
        timeline.enqueue(pcm, at: 1.05, playhead: 1)
        timeline.enqueue(pcm, at: 1.01, playhead: 1)
        XCTAssertNil(timeline.takeReady(at: 1, scheduledThrough: 0))
        center.post(name: AVAudioSession.interruptionNotification, object: session, userInfo: [
            AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.ended.rawValue,
            AVAudioSessionInterruptionOptionKey: AVAudioSession.InterruptionOptions.shouldResume.rawValue
        ])
        XCTAssertTrue(wantsResume)
        XCTAssertNil(timeline.takeReady(at: 1, scheduledThrough: 0))
        timeline.interrupted = false
        XCTAssertEqual(timeline.takeReady(at: 1, scheduledThrough: 0)?.time, 1.01)
        XCTAssertEqual(timeline.takeReady(at: 1, scheduledThrough: 0)?.time, 1.05)
        XCTAssertNil(timeline.takeReady(at: 1, scheduledThrough: 0))
    }

    @MainActor
    func testLocalResumeSurvivesReopenAndRejectsLateStopAndReplacement() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mp4")
        defer { try? FileManager.default.removeItem(at: url) }
        try await writeClip(to: url)
        let video = try XCTUnwrap(LocalVideo(url: url, id: "file/" + url.lastPathComponent))
        let first = try await LocalPlaybackLoader.load(video, url: url)
        defer {
            LocalPlaybackLoader.forget(video)
            UserDefaults.standard.removeObject(forKey: "viewarc.local.identity." + video.fingerprint)
            UserDefaults.standard.removeObject(forKey: "viewarc.local.original." + first.formatKey)
        }
        let tracks = PlaybackTrackSelection(audioStreamIndex: nil, subtitleStreamIndex: -1)
        first.input.checkpoint?(.progress(seconds: 0.75, isPaused: true, tracks: tracks), true)
        let next = try await LocalPlaybackLoader.load(video, url: url)
        XCTAssertEqual(next.input.resumeSeconds, 0.75, accuracy: 0.001)
        next.input.checkpoint?(.stopped(seconds: 1.2, tracks: tracks), true)
        first.input.checkpoint?(.stopped(seconds: 0, tracks: tracks), true)
        XCTAssertEqual(try XCTUnwrap(LocalPlaybackLoader.resumeSeconds(for: video)), 1.2, accuracy: 0.001)
        try Data("replacement".utf8).write(to: url, options: .atomic)
        let replacement = try XCTUnwrap(LocalVideo(url: URL(fileURLWithPath: url.path), id: video.id))
        XCTAssertThrowsError(try video.verified(at: url))
        XCTAssertNil(LocalPlaybackLoader.resumeSeconds(for: replacement))
    }

    @MainActor
    func testFinishedLocalPlaybackReplaysInPlace() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mp4")
        defer { try? FileManager.default.removeItem(at: url) }
        try await writeClip(to: url)

        let source = MediaSourceInfo(localID: "clip", name: "Clip", container: "mp4", bitrate: nil, size: 1,
                                     path: url.path, runtimeTicks: 20_000_000,
                                     streams: [MediaStreamInfo(localIndex: 0, kind: "Video", codec: "h264")],
                                     defaultAudioStreamIndex: nil, defaultSubtitleStreamIndex: nil)
        let route = PlaybackRoute(localFileURL: url, source: source, audioStreamIndex: nil, subtitleStreamIndex: -1)
        let log = ReportLog()
        let playback = PlaybackController()
        defer { playback.close() }
        await playback.open(.init(route: route, authorization: nil, report: { await log.record($0) }))
        try await wait { playback.status == .ended }

        playback.replay(from: 0)
        XCTAssertTrue(playback.isPlaying)
        try await wait { playback.status == .ended }
        try await wait { await log.events.count == 4 }
        let starts = await log.events.map { event -> Bool in
            if case .started = event { true } else { false }
        }
        XCTAssertEqual(starts, [true, false, true, false])
    }

    @MainActor
    private func wait(_ condition: () async -> Bool) async throws {
        for _ in 0..<400 {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTFail("Condition not met within 20 seconds")
        throw CancellationError()
    }

    private func writeClip(to url: URL) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 64, AVVideoHeightKey: 64,
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: 64, kCVPixelBufferHeightKey as String: 64,
        ])
        writer.add(input)
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        for frame in 0..<24 {
            while !input.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(20)) }
            var buffer: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, try XCTUnwrap(adaptor.pixelBufferPool), &buffer)
            let image = try XCTUnwrap(buffer)
            XCTAssertTrue(adaptor.append(image, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: 12)))
        }
        input.markAsFinished()
        await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed)
    }

    @MainActor
    func testRejectedRelayLeavesPlaybackFailedAfterLaterLifecycleEvents() async throws {
        let client = JellyfinClient()
        let server = try ServerAddress("https://media.example")
        let otherServer = try ServerAddress("https://other.example")
        let profile = AccountProfile(server: server, serverName: "Test", userID: "1", username: "testing")
        let otherProfile = AccountProfile(server: otherServer, serverName: "Other", userID: "1", username: "testing")
        let account = try JellyfinAccount(profile: profile, keychainCredential: Data("fixture-token".utf8))
        let otherAccount = try JellyfinAccount(profile: otherProfile, keychainCredential: Data("other-fixture-token".utf8))
        let info = try JSONDecoder().decode(PlaybackInfo.self, from: Data(
            #"{"MediaSources":[{"Id":"source","Container":"mp4","SupportsDirectPlay":true}]}"#.utf8))
        let route = try client.playbackRoute(for: account, itemID: "fixture", info: info)
        let playback = PlaybackController()
        await playback.open(.init(route: route, authorization: client.playbackAuthorization(for: otherAccount)))
        let generation = playback.transportGeneration
        XCTAssertEqual(playback.status, .failed)
        XCTAssertNil(playback.player.currentItem)
        playback.setScenePhase(.background)
        playback.setScenePhase(.active)
        playback.seek(to: 1)
        playback.togglePlayback()
        XCTAssertEqual(playback.status, .failed)
        XCTAssertEqual(playback.transportGeneration, generation)
        XCTAssertFalse(playback.isPlaying)
        playback.close()
    }

    func testSubtitleOptionsReserveSpaceAndRetainOriginalASSStyling() {
        var preferences = SubtitlePreferences()
        let defaultOptions = Dictionary(uniqueKeysWithValues: preferences.mpvOptions(reservedBottomFraction: 0.22))
        XCTAssertEqual(defaultOptions["sub-pos"], "78")
        XCTAssertEqual(defaultOptions["sub-ass-override"], "scale")
        XCTAssertEqual(defaultOptions["sub-border-style"], "background-box")
        preferences.backgroundOpacity = 0
        preferences.forceStyle = true
        let options = Dictionary(uniqueKeysWithValues: preferences.mpvOptions(reservedBottomFraction: 0))
        XCTAssertEqual(options["sub-ass-override"], "force")
        XCTAssertEqual(options["sub-border-style"], "outline-and-shadow")
        XCTAssertEqual(options["sub-back-color"], "#B8000000")
        XCTAssertFalse(preferences.usesNativePresentation(codec: "hdmv_pgs_subtitle", headset: true))
    }

    @MainActor
    private final class MockPlaybackEngine: PlaybackEngine {
        enum Command: Equatable { case rate(Float), paused(Bool), video(Bool) }
        private(set) var commands: [Command] = []
        func setPaused(_ paused: Bool) { commands.append(.paused(paused)) }
        func setRate(_ rate: Float) { commands.append(.rate(rate)) }
        func setVideoEnabled(_ enabled: Bool) { commands.append(.video(enabled)) }
    }

    private actor ReportLog {
        enum Event: Equatable { case started(Double, Int?), stopped(Double, Int?) }
        private(set) var events: [Event] = []
        private(set) var progress: [Double] = []
        func record(_ event: ViewArc.PlaybackEvent) {
            switch event {
            case let .started(seconds, _, tracks): events.append(.started(seconds, tracks.subtitleStreamIndex))
            case let .stopped(seconds, tracks, _, _): events.append(.stopped(seconds, tracks.subtitleStreamIndex))
            case let .progress(seconds, _, _, _): progress.append(seconds)
            }
        }
    }
}
