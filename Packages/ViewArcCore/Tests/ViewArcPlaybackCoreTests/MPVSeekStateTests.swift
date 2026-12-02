import XCTest
import ViewArcPlaybackCore

final class MPVSeekStateTests: XCTestCase {
    func testTimeoutClearsOnlyTheMatchingRequestAndDoesNotCompleteIt() {
        var state = MPVSeekState()
        state.begin(2)
        state.begin(3)
        XCTAssertFalse(state.expire(id: 2))
        XCTAssertTrue(state.pending)
        XCTAssertTrue(state.expire(id: 3))
        state.reply(id: 3, code: 0)
        state.seekStarted()
        state.playbackRestarted()
        XCTAssertFalse(state.pending)
        XCTAssertNil(state.takeOutcome(engineSeeking: false))
    }

    func testUHDUsesKeyframesAndHDKeepsPreciseSeeking() {
        XCTAssertEqual(MPVSeekState.flags(width: 8_192, height: 4_096), "absolute+keyframes")
        XCTAssertEqual(MPVSeekState.flags(width: 4_096, height: 2_048), "absolute+keyframes")
        XCTAssertEqual(MPVSeekState.flags(width: 1_920, height: 1_080), "absolute+exact")
    }

    func testSeekAndRestartBeforeLatestCommandReplyBelongToOlderSeek() {
        var seek = MPVSeekState()
        seek.begin(2)
        seek.seekStarted()
        seek.playbackRestarted()
        XCTAssertNil(seek.takeOutcome(engineSeeking: false))
        seek.reply(id: 2, code: 0)
        XCTAssertNil(seek.takeOutcome(engineSeeking: false))
        seek.seekStarted()
        seek.playbackRestarted()
        XCTAssertEqual(seek.takeOutcome(engineSeeking: false), .completed)
        XCTAssertFalse(seek.pending)
    }

    func testLatestRequestIgnoresOlderReplyAndWaitsForPlaybackToResume() {
        var seek = MPVSeekState()
        seek.begin(2)
        seek.reply(id: 2, code: 0)
        seek.seekStarted()
        seek.begin(3)
        seek.reply(id: 2, code: -12)
        seek.reply(id: 3, code: 0)
        seek.playbackRestarted()
        XCTAssertNil(seek.takeOutcome(engineSeeking: false))
        seek.seekStarted()
        seek.playbackRestarted()
        XCTAssertNil(seek.takeOutcome(engineSeeking: true))
        XCTAssertEqual(seek.takeOutcome(engineSeeking: false), .completed)
    }

    func testRejectedSeekClearsPendingWithoutWaitingForRestart() {
        var seek = MPVSeekState()
        seek.begin(2)
        seek.reply(id: 2, code: -12)
        XCTAssertEqual(seek.takeOutcome(engineSeeking: false), .rejected(-12))
        XCTAssertFalse(seek.pending)
    }
}
