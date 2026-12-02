import ViewArcCore
import XCTest
@testable import ViewArc

final class PlaybackEngineLifecycleTests: XCTestCase {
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
        func record(_ event: PlaybackEvent) {
            switch event {
            case let .started(seconds, _, tracks): events.append(.started(seconds, tracks.subtitleStreamIndex))
            case let .stopped(seconds, tracks): events.append(.stopped(seconds, tracks.subtitleStreamIndex))
            case .progress: break
            }
        }
    }
}
