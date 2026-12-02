import Foundation
import simd
import XCTest
@testable import ViewArc

final class MPVGPUPlaybackTests: XCTestCase {
    func testRemoteUHDUsesKeyframesAndLocalVideoKeepsPreciseSeeking() {
        XCTAssertEqual(MPVSeekState.flags(remote: true, width: 8_192, height: 4_096), "absolute+keyframes")
        XCTAssertEqual(MPVSeekState.flags(remote: true, width: 1_920, height: 1_080), "absolute+exact")
        XCTAssertEqual(MPVSeekState.flags(remote: false, width: 8_192, height: 4_096), "absolute+exact")
    }

    func testSeekAndRestartCanArriveBeforeCommandReply() {
        var seek = MPVSeekState()
        seek.begin(2)
        seek.seekStarted()
        seek.playbackRestarted()
        XCTAssertNil(seek.takeOutcome(engineSeeking: false))
        seek.reply(id: 2, code: 0)
        XCTAssertEqual(seek.takeOutcome(engineSeeking: false), .completed)
        XCTAssertFalse(seek.pending)
    }

    func testLatestRequestIgnoresOlderReplyAndWaitsForPlaybackToResume() {
        var seek = MPVSeekState()
        seek.begin(2)
        seek.seekStarted()
        seek.begin(3)
        seek.reply(id: 2, code: -12)
        seek.playbackRestarted()
        seek.reply(id: 3, code: 0)
        XCTAssertNil(seek.takeOutcome(engineSeeking: false))
        seek.seekActivityObserved()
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

    func testProjectionPassesAllDynamicShaderParameters() throws {
        var settings = VRSettings()
        settings.projection = .vr180
        settings.stereo = .sideBySide
        settings.packing = .full
        settings.eye = .right
        settings.fieldOfView = 90
        let options = MPVProjection.options(settings: settings, rotation: simd_quatf(angle: 0, axis: SIMD3(0, 1, 0)), aspect: 2)
        let pairs = options.split(separator: ",").map { $0.split(separator: "=", maxSplits: 1) }
        let values = try Dictionary(uniqueKeysWithValues: pairs.map { pair in
            let value = try XCTUnwrap(pair.dropFirst().first.flatMap { Float(String($0)) })
            return (String(pair[0]), value)
        })
        XCTAssertEqual(values.count, 10)
        XCTAssertEqual(values["viewarc_projection"], 1)
        XCTAssertEqual(values["viewarc_stereo"], 1)
        XCTAssertEqual(values["viewarc_packing"], 1)
        XCTAssertEqual(values["viewarc_eye"], 1)
        XCTAssertEqual(values["viewarc_viewport_aspect"], 2)
        XCTAssertEqual(try XCTUnwrap(values["viewarc_fov"]), .pi / 2, accuracy: 0.0001)
        XCTAssertEqual(values["viewarc_qw"], 1)

        let url = try XCTUnwrap(Bundle.main.url(forResource: "PanoramaGPU", withExtension: "glsl"))
        let shader = try String(contentsOf: url, encoding: .utf8)
        for key in values.keys { XCTAssertTrue(shader.contains("//!PARAM \(key)\n")) }
        XCTAssertTrue(shader.contains("//!HOOK MAIN"))
        XCTAssertTrue(shader.contains("//!WIDTH OUTPUT.w"))
        XCTAssertTrue(shader.contains("//!HEIGHT OUTPUT.h"))
    }
}
