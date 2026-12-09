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
            gate.update(hasAudio: true, videoLeading: videoLeading, audioDrained: drained, audioEnd: buffer, head: 0)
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
}
