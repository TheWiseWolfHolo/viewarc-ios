import Foundation
import XCTest
@testable import ViewArcPlaybackCore

final class TranslationTimelineStoreTests: XCTestCase {
    @MainActor
    func testAppendStaysInMemoryUntilAKeyedOrGlobalFlush() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let store = AITranslationTimelineStore(directory: directory)
        defer { try? FileManager.default.removeItem(at: directory) }
        var random = PlaybackPropertySeed(state: 0x61ec21)
        for trial in 0..<120 {
            let first = key(trial * 2)
            let second = key(trial * 2 + 1)
            let count = 1 + random.integer(20)
            var expected: [AITranslationCue] = []
            for index in 0..<count {
                let cue = cue(index)
                expected.append(cue)
                _ = try await store.append([cue], coverage: [.init(start: cue.startTime, end: cue.endTime)], for: first)
            }
            let other = cue(trial + 30)
            _ = try await store.append([other], coverage: [], for: second)
            let cached = try await store.load(for: first)
            XCTAssertEqual(cached.cues, expected)
            XCTAssertFalse(FileManager.default.fileExists(atPath: file(for: first, in: directory).path))
            XCTAssertFalse(FileManager.default.fileExists(atPath: file(for: second, in: directory).path))

            try await store.flush(for: first)
            XCTAssertFalse(FileManager.default.fileExists(atPath: file(for: second, in: directory).path))
            let reloaded = try await AITranslationTimelineStore(directory: directory).load(for: first)
            XCTAssertEqual(reloaded.cues, expected)
            XCTAssertEqual(reloaded.coverage.count, count)

            try await store.flush()
            let secondReloaded = try await AITranslationTimelineStore(directory: directory).load(for: second)
            XCTAssertEqual(secondReloaded.cues, [other])
        }
    }

    @MainActor
    func testCorruptFilesSurviveAppendAttemptsUnchanged() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = AITranslationTimelineStore(directory: directory)
        var random = PlaybackPropertySeed(state: 0x4eb0a3)
        for trial in 0..<120 {
            let key = key(trial)
            let url = file(for: key, in: directory)
            let bytes = Data([0xff] + (0..<random.integer(256)).map { _ in UInt8(random.integer(256)) })
            try bytes.write(to: url)
            do {
                _ = try await store.append([cue(trial)], coverage: [], for: key)
                XCTFail("The corrupt timeline must not be overwritten")
            } catch {
                XCTAssertTrue(error is DecodingError)
            }
            try await store.flush(for: key)
            XCTAssertEqual(try Data(contentsOf: url), bytes)
        }
    }

    @MainActor
    func testBatchThresholdReplaceAndDeletePersistImmediately() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let store = AITranslationTimelineStore(directory: directory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let original = key(1), replacement = key(2)
        for index in 0..<25 {
            _ = try await store.append([cue(index)], coverage: [], for: original)
        }
        let afterBatch = try await AITranslationTimelineStore(directory: directory).load(for: original)
        XCTAssertEqual(afterBatch.cues, (0..<25).map(cue))
        _ = try await store.append([cue(50)], coverage: [], for: replacement)
        try await store.replace(afterBatch, for: replacement)
        let afterReplace = try await AITranslationTimelineStore(directory: directory).load(for: replacement)
        XCTAssertEqual(afterReplace.cues, afterBatch.cues)
        _ = try await store.append([cue(51)], coverage: [], for: replacement)
        try await store.delete(for: replacement)
        try await store.flush()
        XCTAssertFalse(FileManager.default.fileExists(atPath: file(for: replacement, in: directory).path))
        let afterDelete = try await store.load(for: replacement)
        XCTAssertTrue(afterDelete.cues.isEmpty)
    }

    @MainActor
    func testFailedBatchKeepsTheThresholdCuePendingForFlush() async throws {
        let fileManager = FileManager.default
        let directory = fileManager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? fileManager.removeItem(at: directory) }
        let store = AITranslationTimelineStore(directory: directory)
        let key = key(1)
        for index in 0..<24 {
            _ = try await store.append([cue(index)], coverage: [], for: key)
        }
        let blocked = file(for: key, in: directory)
        try fileManager.createDirectory(at: blocked, withIntermediateDirectories: true)
        let thresholdCue = cue(24)
        let coverage = AITranslationTimeRange(start: thresholdCue.startTime, end: thresholdCue.endTime)
        do {
            _ = try await store.append([thresholdCue], coverage: [coverage], for: key)
            XCTFail("The batch write must fail while a directory occupies the output path")
        } catch {
            let pending = try await store.load(for: key)
            XCTAssertEqual(pending.cues, (0..<25).map(cue))
            XCTAssertEqual(pending.coverage, [coverage])
        }

        try fileManager.removeItem(at: blocked)
        try await store.flush(for: key)
        let reloaded = try await AITranslationTimelineStore(directory: directory).load(for: key)
        XCTAssertEqual(reloaded.cues, (0..<25).map(cue))
        XCTAssertEqual(reloaded.coverage, [coverage])
    }

    func testLookupPreservesGapsAndExclusiveEndsAfterOutOfOrderWrites() {
        let snapshot = AITranslationTimelineSnapshot.empty
            .adding([], coverage: [.init(start: 5, end: 7)])
            .adding([], coverage: [.init(start: 7, end: 9)])
            .adding([], coverage: [.init(start: 1, end: 3)])
        XCTAssertTrue(snapshot.contains(at: 1))
        XCTAssertFalse(snapshot.contains(at: 3))
        XCTAssertTrue(snapshot.contains(at: 7))
        XCTAssertFalse(snapshot.contains(at: 9))
        XCTAssertEqual(snapshot.uncovered(.init(start: 2, end: 10)), [.init(start: 3, end: 5), .init(start: 9, end: 10)])
    }

    @MainActor
    func testSubtitleCorrectionPreservesOverlapsAndExportsCalibratedTimes() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = AITranslationTimelineStore(directory: directory)
        let key = AITranslationTimelineKey(serverID: "server", itemID: "movie", mediaSourceID: "version",
                                           audioStreamIndex: AITranslationTimelineKey.sidecarTrack, targetLanguage: "zh")
        let a = AITranslationCue(startTime: 10, endTime: 13, source: "Hello", translated: "你好")
        let b = AITranslationCue(startTime: 12, endTime: 14, source: "Goodbye", translated: "再见")
        _ = try await store.appendSubtitle(b, for: key)
        _ = try await store.appendSubtitle(a, for: key)
        _ = try await store.correct(a, translation: "您好", for: key)
        _ = try await store.appendSubtitle(a, for: key)
        try await store.flush(for: key)
        let reloaded = AITranslationTimelineStore(directory: directory)
        let saved = try await reloaded.load(for: key)
        XCTAssertEqual(saved.cues.map(\.startTime), [10, 12])
        XCTAssertEqual(saved.cues.map(\.endTime), [13, 14])
        XCTAssertEqual(saved.cues.map(\.translated), ["您好", "再见"])
        let file = try await reloaded.exportSRT(for: key, bilingual: true, timeScale: 1.02, delay: 0.4)
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let text = try String(contentsOf: file, encoding: .utf8)
        XCTAssertTrue(text.contains("00:00:10,600 --> 00:00:13,660"))
        XCTAssertTrue(text.contains("您好\nHello"))
    }

    private func key(_ index: Int) -> AITranslationTimelineKey {
        AITranslationTimelineKey(serverID: "server", itemID: "item-\(index)", mediaSourceID: "movie",
                                 audioStreamIndex: 1, targetLanguage: "zh")
    }

    private func cue(_ index: Int) -> AITranslationCue {
        let start = Double(index * 2)
        return AITranslationCue(startTime: start, endTime: start + 1, source: "Line \(index)", translated: "Translation \(index)")
    }

    private func file(for key: AITranslationTimelineKey, in directory: URL) -> URL {
        directory.appendingPathComponent("timeline-\(key.diskIdentifier).json")
    }
}
