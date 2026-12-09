import Foundation
import XCTest
@testable import ViewArc

final class NativeVRAudioTests: XCTestCase {
    func testEmptyPCMDoesNotCreateSampleBuffer() throws {
        let clock = try XCTUnwrap(NativeVRAudioClock { _, _ in })
        defer { clock.close() }
        XCTAssertNil(clock.sampleBuffer(NativeVRPCM(data: Data(), pts: 0, samples: 0)))
    }

    func testCompressorProcessesCompleteStereoPairsAndKeepsOddSample() throws {
        let clock = try XCTUnwrap(NativeVRAudioClock { _, _ in })
        defer { clock.close() }
        let samples: [Float] = [0.1, -0.1, 0.25]
        let output = clock.compress(samples.withUnsafeBytes { Data($0) })
        XCTAssertEqual(output.count, samples.count * MemoryLayout<Float>.stride)
        let tail = output.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 2 * MemoryLayout<Float>.stride, as: Float.self) }
        XCTAssertEqual(tail, 0.25)
    }

    func testVideoReadinessOnlyGatesInitialPreroll() {
        var gate = NativeVRBufferGate()
        XCTAssertFalse(gate.ready(clockPrepared: true, videoReady: false, audioReady: true))
        XCTAssertTrue(gate.ready(clockPrepared: true, videoReady: true, audioReady: true))
        XCTAssertTrue(gate.ready(clockPrepared: true, videoReady: false, audioReady: true))
        XCTAssertFalse(gate.ready(clockPrepared: true, videoReady: false, audioReady: false))
    }

    func testAudioRebufferingEntryAndExitUseDifferentThresholds() {
        var gate = NativeVRBufferGate()
        func update(_ buffer: Double, videoLeading: Bool = false, drained: Bool = false) {
            gate.update(hasAudio: true, videoLeading: videoLeading, audioDrained: drained, audioEnd: buffer, head: 0, rate: 1)
        }
        update(0.03)
        XCTAssertFalse(gate.audioRebuffering)
        update(0.029)
        XCTAssertTrue(gate.audioRebuffering)
        for buffer in [0.09, 0.02, 0.34] {
            update(buffer)
            XCTAssertTrue(gate.audioRebuffering)
        }
        update(0.35)
        XCTAssertFalse(gate.audioRebuffering)
        update(0.03)
        XCTAssertFalse(gate.audioRebuffering)
        update(0.01)
        update(0.01, videoLeading: true)
        XCTAssertFalse(gate.audioRebuffering)
        update(0.01)
        update(0.01, drained: true)
        XCTAssertFalse(gate.audioRebuffering)
    }

    func testAudioRebufferingWatermarksScaleAboveNormalRate() {
        var gate = NativeVRBufferGate()
        func update(_ buffer: Double, at rate: Float) {
            gate.update(hasAudio: true, videoLeading: false, audioDrained: false, audioEnd: buffer, head: 0, rate: rate)
        }
        update(0.04, at: 0.5)
        XCTAssertFalse(gate.audioRebuffering)
        update(0.04, at: 2)
        XCTAssertTrue(gate.audioRebuffering)
        update(0.69, at: 2)
        XCTAssertTrue(gate.audioRebuffering)
        update(0.70, at: 2)
        XCTAssertFalse(gate.audioRebuffering)
    }

    func testVideoSyncPolicyUsesHysteresisWithoutDroppingMildLag() {
        var policy = NativeVRVideoSyncPolicy()
        XCTAssertEqual(policy.evaluate(lag: 0.01, canJumpToKeyframe: true), .present)
        XCTAssertFalse(policy.skipNonReference)

        XCTAssertEqual(policy.evaluate(lag: 0.10, canJumpToKeyframe: true), .present)
        XCTAssertFalse(policy.skipNonReference)

        XCTAssertEqual(policy.evaluate(lag: 0.30, canJumpToKeyframe: true), .present)
        XCTAssertTrue(policy.skipNonReference)

        XCTAssertEqual(policy.evaluate(lag: 0.10, canJumpToKeyframe: true), .present)
        XCTAssertTrue(policy.skipNonReference)

        XCTAssertEqual(policy.evaluate(lag: 0.05, canJumpToKeyframe: true), .present)
        XCTAssertFalse(policy.skipNonReference)

        XCTAssertEqual(policy.evaluate(lag: 1.6, canJumpToKeyframe: true), .seekKeyframe)
        XCTAssertTrue(policy.skipNonReference)
    }

    func testQueueSkipsToLatestMatchingElementWithoutLosingOrder() {
        struct Entry: Sendable {
            let id: Int
            let isKeyframe: Bool
        }
        let queue = NativeVRQueue<Entry>(limit: 16)
        for item in [Entry(id: 1, isKeyframe: true), Entry(id: 2, isKeyframe: false),
                     Entry(id: 3, isKeyframe: true), Entry(id: 4, isKeyframe: false),
                     Entry(id: 5, isKeyframe: true), Entry(id: 6, isKeyframe: false)] {
            XCTAssertTrue(queue.push(item))
        }
        let jumped = queue.popSkippingToLatest { $0.isKeyframe && $0.id <= 4 }
        XCTAssertEqual(jumped.element?.id, 3)
        XCTAssertEqual(jumped.skipped, 2)
        XCTAssertEqual(queue.pop(wait: false)?.id, 4)
        XCTAssertEqual(queue.pop(wait: false)?.id, 5)
    }

    func testGenerationResolveStartPositionIsIdempotent() {
        let request = NativeVRRequest(serial: 1, position: 120, audioIndex: 1, subtitleIndex: -1)
        let generation = NativeVRGeneration(request: request, width: 7680, lowMemory: false, memoryConstrained: false)
        XCTAssertFalse(generation.isStartPositionResolved)
        let first = generation.resolveStartPosition(117.5)
        XCTAssertEqual(first.position, 117.5)
        XCTAssertTrue(first.didResolve)
        let second = generation.resolveStartPosition(120.0)
        XCTAssertEqual(second.position, 117.5)
        XCTAssertFalse(second.didResolve)
        XCTAssertEqual(generation.waitForStartPosition(), 117.5)
        XCTAssertEqual(generation.metrics().startPosition, 117.5)
        XCTAssertEqual(generation.metrics().videoEnd, 117.5)
        XCTAssertEqual(generation.metrics().audioEnd, 117.5)
    }

    func testGenerationRetainsCuesForPositiveSubtitleDelay() {
        let request = NativeVRRequest(position: 0, audioIndex: 1, subtitleIndex: 2)
        let generation = NativeVRGeneration(request: request, width: 1_920, lowMemory: false, memoryConstrained: false)
        generation.addCue(start: 4, end: 6, text: "Delayed cue", playhead: 5, subtitleDelay: 4)
        generation.addCue(start: 10, end: 11, text: "New cue", playhead: 9.5, subtitleDelay: 4)
        XCTAssertEqual(generation.subtitle(at: 5.5), "Delayed cue")
        generation.addCue(start: 12, end: 13, text: "Later cue", playhead: 10, subtitleDelay: 0)
        XCTAssertEqual(generation.subtitle(at: 5.5), "")
    }
}
