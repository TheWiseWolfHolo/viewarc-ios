import XCTest
@testable import ViewArc

final class PlaybackStateTests: XCTestCase {
    func testFirstPanoramaFrameDeadlineFollowsAdvancingMediaTime() {
        var deadline = FirstPanoramaFrameDeadline()
        XCTAssertFalse(deadline.reached(playhead: 80, isPlaying: true))
        XCTAssertFalse(deadline.reached(playhead: 82.75, isPlaying: true))
        XCTAssertTrue(deadline.reached(playhead: 83, isPlaying: true))
    }

    func testPausingOrSeekingRestartsTheDeadline() {
        var deadline = FirstPanoramaFrameDeadline()
        XCTAssertFalse(deadline.reached(playhead: 10, isPlaying: true))
        XCTAssertFalse(deadline.reached(playhead: 12, isPlaying: true))
        XCTAssertFalse(deadline.reached(playhead: 12, isPlaying: false))
        XCTAssertFalse(deadline.reached(playhead: 12, isPlaying: true))
        XCTAssertFalse(deadline.reached(playhead: 14, isPlaying: true))
        deadline.reset()
        XCTAssertFalse(deadline.reached(playhead: 840, isPlaying: true))
        XCTAssertFalse(deadline.reached(playhead: 120, isPlaying: true))
        XCTAssertTrue(deadline.reached(playhead: 123, isPlaying: true))
    }

    func testActualRangeWinsOverSourceAndEDRRequiresAttachedDisplay() {
        XCTAssertFalse(VideoDynamicRange.standard.usesExtendedColor(displaySupportsEDR: true, isOriginalHDR: true,
                                                                     canUseOriginalMetadata: true))
        XCTAssertFalse(VideoDynamicRange.unknown.usesExtendedColor(displaySupportsEDR: true, isOriginalHDR: true,
                                                                    canUseOriginalMetadata: false))
        XCTAssertTrue(VideoDynamicRange.high.usesExtendedColor(displaySupportsEDR: true, isOriginalHDR: false,
                                                                canUseOriginalMetadata: false))
        XCTAssertFalse(VideoDynamicRange.high.usesExtendedColor(displaySupportsEDR: false, isOriginalHDR: true,
                                                                 canUseOriginalMetadata: true))
    }

    func testTrackIdentityUsesTitlesAndRejectsAmbiguousLanguageMatches() {
        let main = NativeTrackIdentity(title: "Main", language: "en", isForced: nil)
        let commentary = NativeTrackIdentity(title: "Commentary", language: "en", isForced: nil)
        let unnamed = NativeTrackIdentity(title: nil, language: "en", isForced: nil)
        let exact = NativeTrackIdentity(title: " commentary ", language: "en", isForced: nil)
        XCTAssertEqual(NativeTrackIdentity.uniqueMatch(in: [main, commentary], matching: exact), 1)
        XCTAssertNil(NativeTrackIdentity.uniqueMatch(in: [main, commentary], matching: unnamed))
        XCTAssertNil(NativeTrackIdentity.uniqueMatch(in: [main, commentary, commentary], matching: exact))
    }

    func testTrackIdentityDoesNotGuessWhereLanguageOrForcedStatusDiffers() {
        let caption = NativeTrackIdentity(title: nil, language: "en", isForced: false)
        let forced = NativeTrackIdentity(title: nil, language: "en", isForced: true)
        let unknown = NativeTrackIdentity(title: nil, language: "und", isForced: true)
        XCTAssertEqual(NativeTrackIdentity.uniqueMatch(in: [caption, forced], matching: forced), 1)
        XCTAssertNil(NativeTrackIdentity.uniqueMatch(in: [forced], matching: unknown))
    }
}
