import Foundation
import XCTest
@testable import ViewArcPlaybackCore

final class PlaybackPropertyTests: XCTestCase {
    func testRangeValidationAcrossStatusesEncodingsAndRequestShapes() throws {
        let statuses = [200, 206, 201, 204, 302, 400, 404, 416, 500, 503]
        let encodings: [String?] = [nil, "identity", "IDENTITY", "gzip", "br", "deflate"]
        var random = PlaybackPropertySeed(state: 0x3362aa)
        for trial in 0..<180 {
            let status = statuses[trial % statuses.count]
            let encoding = encodings[(trial / statuses.count) % encodings.count]
            let length = Int64(2 + random.integer(20_000))
            let start = Int64(1 + random.integer(10_000))
            let total = start + length + Int64(1 + random.integer(10_000))
            let canResume = (status == 200 || status == 206) && (encoding == nil || encoding?.lowercased() == "identity")
            for request in [nil, "bytes=0-", "bytes=\(start)-\(start + length - 1)"] {
                let offset = request?.hasPrefix("bytes=\(start)-") == true ? start : 0
                let last = offset + length - 1
                let contentRange = status == 200 ? nil : "bytes \(offset)-\(last)/\(total)"
                let result = ProgressiveMediaRange.contentLength(
                    status: status, requestedRange: request, contentRange: contentRange,
                    contentLength: String(length), contentEncoding: encoding
                )
                let resume = ProgressiveMediaRange.Resume(status: status, contentRange: contentRange,
                                                          length: length, eTag: "\"fixture\"", contentEncoding: encoding)
                XCTAssertEqual(resume != nil, canResume)
                if canResume, var resumed = resume {
                    let sent = Int64(1 + random.integer(Int(length) - 1))
                    resumed.bytesSent = sent
                    XCTAssertEqual(resumed.remaining, length - sent)
                    XCTAssertEqual(resumed.range, "bytes=\(offset * (status == 206 ? 1 : 0) + sent)-\(status == 206 ? last : length - 1)")
                    XCTAssertTrue(resumed.accepts(
                        status: 206,
                        contentRange: status == 206 ? "bytes \(offset + sent)-\(last)/\(total)" : "bytes \(sent)-\(length - 1)/\(length)",
                        contentLength: String(length - sent), eTag: "\"fixture\"", contentEncoding: encoding
                    ))
                }
                if canResume && status == 200 && offset == 0 {
                    XCTAssertNil(try result.get())
                } else if canResume && status == 206 && request != nil {
                    XCTAssertEqual(try result.get(), length)
                } else {
                    XCTAssertThrowsError(try result.get(), "HTTP \(status), \(encoding ?? "no encoding"), \(request ?? "no range")")
                }
            }
        }
    }

    func testHLSBOMAndCopyFlags() throws {
        let base = try XCTUnwrap(URL(string: "https://media.example.net/video/master.m3u8"))
        var random = PlaybackPropertySeed(state: 0x227a10)
        for trial in 0..<160 {
            let segment = "chunk-\(random.integer(100_000)).ts"
            let newline = random.integer(2) == 0 ? "\n" : "\r\n"
            let manifest = "#EXTM3U\(newline)#EXTINF:1,\(newline)\(segment)\(newline)"
            let plain = try HLSPlaylist.rewrite(Data(manifest.utf8), relativeTo: base) { $0 }
            let withBOM = try HLSPlaylist.rewrite(Data(("\u{FEFF}" + manifest).utf8), relativeTo: base) { $0 }
            XCTAssertEqual(withBOM, plain)
            XCTAssertTrue(String(decoding: withBOM, as: UTF8.self).hasPrefix("#EXTM3U\n"))
            XCTAssertTrue(String(decoding: withBOM, as: UTF8.self).contains("https://media.example.net/video/\(segment)"))

            var url = try XCTUnwrap(URLComponents(url: base, resolvingAgainstBaseURL: false))
            let autoCopy = trial % 4 != 0
            let burnIn = trial % 4 == 1
            let upper = random.integer(2) == 0
            let autoName = upper ? "ENABLEAUTOSTREAMCOPY" : "EnableAutoStreamCopy"
            let burnName = upper ? "ALWAYSBURNINSUBTITLEWHENTRANSCODING" : "AlwaysBurnInSubtitleWhenTranscoding"
            url.queryItems = [
                .init(name: "VideoCodec", value: "CoPy"),
                .init(name: autoName, value: upper ? String(autoCopy).uppercased() : String(autoCopy)),
                .init(name: burnName, value: upper ? String(burnIn).uppercased() : String(burnIn)),
            ]
            XCTAssertEqual(HLSPlaylist.preservesStreamCopy(try XCTUnwrap(url.url)), autoCopy && !burnIn)
        }
    }

    func testExternalBodyProbeAgreesForCompleteAndPartialPrefixes() {
        var random = PlaybackPropertySeed(state: 0x49c222)
        let whitespace: [UInt8] = [9, 10, 11, 12, 13, 32]
        for trial in 0..<160 {
            let leadingCount = trial.isMultiple(of: 2) ? 128 + random.integer(1_024) : random.integer(128)
            let bom: [UInt8] = random.integer(2) == 0 ? [0xef, 0xbb, 0xbf] : []
            let prefix = Data(bom + (0..<leadingCount).map { _ in whitespace[random.integer(whitespace.count)] })
            XCTAssertEqual(ExternalMediaRedirect.probeBody(prefix, isComplete: false), .needsMore)
            XCTAssertEqual(ExternalMediaRedirect.probeBody(prefix, isComplete: true), .media)
            let playlist = prefix + Data("#EXTM3U\n".utf8)
            let media = prefix + Data("#EXTM3x".utf8)
            XCTAssertEqual(ExternalMediaRedirect.probeBody(playlist, isComplete: false), .playlist)
            XCTAssertEqual(ExternalMediaRedirect.probeBody(playlist, isComplete: true), .playlist)
            XCTAssertEqual(ExternalMediaRedirect.probeBody(media, isComplete: false), .media)
            XCTAssertEqual(ExternalMediaRedirect.probeBody(media, isComplete: true), .media)
            let incomplete = playlist.dropLast(2 + random.integer(6))
            XCTAssertEqual(ExternalMediaRedirect.probeBody(incomplete, isComplete: false), .needsMore)
        }
    }

    func testExternalRedirectAddressClasses() throws {
        var random = PlaybackPropertySeed(state: 0x0071ac)
        for _ in 0..<140 {
            let x = random.integer(256), y = random.integer(256), z = random.integer(256)
            let hex = String(1 + random.integer(65_535), radix: 16)
            let blocked = [
                "10.\(x).\(y).\(z)", "127.\(x).\(y).\(z)", "172.\(16 + x % 16).\(y).\(z)",
                "100.\(64 + x % 64).\(y).\(z)", "169.254.\(y).\(z)", "192.168.\(y).\(z)", "203.0.113.\(z)",
                "224.\(x).\(y).\(z)", "[fc00::\(hex)]", "[fe80::\(hex)]", "[2001:db8::\(hex)]",
                "[::ffff:192.168.\(y).\(z)]", "[2002:\(hex)::1]", "[3fff:\(x % 16)::\(hex)]",
            ]
            let allowed = [
                "8.\(x).\(y).\(z)", "172.\(32 + x % 40).\(y).\(z)", "100.\(128 + x % 128).\(y).\(z)",
                "[2606:4700::\(hex)]", "[2404:6800::\(hex)]",
            ]
            for host in blocked {
                let url = try XCTUnwrap(URL(string: "https://\(host):8443/body.bin"))
                XCTAssertEqual(ExternalMediaRedirect.evaluate(url, jellyfinHost: "origin.example.net") { _ in false }, .rejected)
            }
            for host in allowed {
                let url = try XCTUnwrap(URL(string: "https://\(host):8443/body.bin"))
                guard case .allowed = ExternalMediaRedirect.evaluate(url, jellyfinHost: "origin.example.net",
                                                                     containsJellyfinCredential: { _ in false }) else {
                    XCTFail("Expected \(host) to be allowed")
                    continue
                }
            }
        }
    }

    func testSupersededSeeksCannotSettleTheCurrentRequest() {
        var random = PlaybackPropertySeed(state: 0x6fd23b)
        for trial in 0..<180 {
            var seek = MPVSeekState()
            let firstID = UInt64(trial * 32 + 1)
            let currentID = firstID + UInt64(1 + random.integer(15))
            for id in firstID...currentID {
                seek.begin(id)
                if id != currentID && random.integer(2) == 0 {
                    seek.reply(id: id, code: 0)
                    seek.seekStarted()
                }
            }
            for _ in 0..<random.integer(20) {
                let staleID = firstID + UInt64(random.integer(Int(currentID - firstID)))
                seek.reply(id: staleID, code: random.integer(2) == 0 ? -12 : 0)
                XCTAssertFalse(seek.expire(id: staleID))
                seek.seekStarted()
                seek.playbackRestarted()
                XCTAssertNil(seek.takeOutcome(engineSeeking: false))
            }
            switch trial % 3 {
            case 0:
                seek.reply(id: currentID, code: 0)
                seek.seekStarted()
                seek.playbackRestarted()
                XCTAssertNil(seek.takeOutcome(engineSeeking: true))
                XCTAssertEqual(seek.takeOutcome(engineSeeking: false), .completed)
            case 1:
                let code = -Int32(1 + random.integer(50))
                seek.reply(id: currentID, code: code)
                XCTAssertEqual(seek.takeOutcome(engineSeeking: true), .rejected(code))
            default:
                XCTAssertTrue(seek.expire(id: currentID))
                seek.reply(id: currentID, code: 0)
                seek.seekStarted()
                seek.playbackRestarted()
            }
            XCTAssertFalse(seek.pending)
            XCTAssertNil(seek.takeOutcome(engineSeeking: false))
        }
    }

    func testSubtitleCuesAndNormalizationStayInsideTheirSourceSpan() {
        var random = PlaybackPropertySeed(state: 0x102f4a)
        for trial in 0..<180 {
            let start = random.unit() * 3_600
            let end = start + 0.02 + random.unit() * 1.12
            let text = (0..<(5 + random.integer(22))).map { "Phrase \($0) of the conversation." }.joined(separator: " ")
            let cues = SubtitleCuePolisher.cues(source: "Original sentence", translated: text, startTime: start, endTime: end)
            XCTAssertGreaterThan(cues.count, 1)
            assertCueBounds(cues, start: start, end: end)

            let overlapping = (0..<(2 + random.integer(9))).map { index in
                let from = start + (end - start) * random.unit() * 0.8
                let sentence = "Line \(index) with many separate syllables and words. " + text
                return AITranslationCue(startTime: from, endTime: end, source: "\(trial)", translated: sentence)
            }
            let normalized = SubtitleCuePolisher.normalize(Array(overlapping.reversed()))
            XCTAssertFalse(normalized.isEmpty)
            assertCueBounds(normalized, start: start, end: end)
        }
    }

    func testFinalLiveTranscriptGetsASpanAfterTheAudioBoundaryWasAlreadyUsed() throws {
        var random = PlaybackPropertySeed(state: 0x316aba)
        for trial in 0..<160 {
            let start = random.unit() * 3_600
            let end = start + 0.25 + random.unit() * 8
            let priorEnd = trial.isMultiple(of: 2) ? end : end + random.unit()
            let textCount = 1 + random.integer(800)
            XCTAssertNil(GeminiLiveTranslationSession.cueRange(
                bounds: (start, end), lastFinalEnd: priorEnd, confirmedInputEnd: end,
                outputPosition: end, textCount: textCount, turnComplete: false
            ))
            let final = try XCTUnwrap(GeminiLiveTranslationSession.cueRange(
                bounds: (start, end), lastFinalEnd: priorEnd, confirmedInputEnd: end,
                outputPosition: end, textCount: textCount, turnComplete: true
            ))
            XCTAssertEqual(final.start, priorEnd)
            XCTAssertEqual(final.end - final.start, max(1.2, Double(textCount) / 14.0), accuracy: 0.000_001)
        }
    }

    @MainActor
    func testQueuedTranslationEventsRetainTheirGenerationAcrossSeek() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let store = AITranslationTimelineStore(directory: directory)
        let key = AITranslationTimelineKey(serverID: "server", itemID: "item", mediaSourceID: "movie",
                                           audioStreamIndex: 1, targetLanguage: "zh")
        let session = AITranslationSessionCoordinator(store: store, key: key, engine: .rest(UnusedTranslationProvider()),
                                                      options: .init(targetLanguage: "zh"))
        let initial = await session.start()
        let afterSeek = await session.seek(to: 90)
        await session.stop()

        var events: [AITranslationSessionEvent] = []
        for await event in session.events { events.append(event) }
        XCTAssertEqual(afterSeek, initial + 1)
        XCTAssertEqual(events.map(\.generation), [initial, initial, afterSeek, afterSeek, afterSeek])
        guard let last = events.last, case .status(.buffering) = last.payload else {
            return XCTFail("The seek must emit its own buffering status")
        }
    }

    @MainActor
    func testPauseReportsWriteFailureAndRetainsUnsavedTranslation() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = AITranslationTimelineStore(directory: directory)
        let key = AITranslationTimelineKey(serverID: "server", itemID: "item", mediaSourceID: "source",
                                           audioStreamIndex: 1, targetLanguage: "zh")
        let session = AITranslationSessionCoordinator(store: store, key: key, engine: .rest(UnusedTranslationProvider()),
                                                       options: .init(targetLanguage: "zh"))
        let generation = await session.start()
        let cue = AITranslationCue(startTime: 1, endTime: 2, source: "Hello", translated: "你好")
        _ = try await store.append([cue], coverage: [], for: key)
        let blocked = directory.appendingPathComponent("timeline-\(key.diskIdentifier).json")
        try FileManager.default.createDirectory(at: blocked, withIntermediateDirectories: true)
        await session.setPaused(true, revision: 1)
        let pending = try await store.load(for: key)
        XCTAssertEqual(pending.cues, [cue])
        try FileManager.default.removeItem(at: blocked)
        await session.stop()
        var failed: [UInt64] = []
        for await event in session.events {
            if case .cacheWriteFailed = event.payload { failed.append(event.generation) }
        }
        XCTAssertEqual(failed, [generation])
        let saved = try await AITranslationTimelineStore(directory: directory).load(for: key)
        XCTAssertEqual(saved.cues, [cue])
    }

    func testSidecarMarkupAndItalicsPreserveUnicodeCaptions() throws {
        var random = PlaybackPropertySeed(state: 0xfd24a0)
        for trial in 0..<140 {
            let phrase = "字幕 café 🎞️ \(random.integer(10_000))"
            let italic = trial.isMultiple(of: 2)
            let text = italic ? "<I><font color=\"red\">\(phrase)</font></I>" : "<font color=\"red\">\(phrase)</font>"
            let subtitle = "1\n00:00:00,000 --> 00:00:01,500\n\(text) &amp; &lt;ok&gt;\n"
            let document = try SidecarSubtitleDocument(data: Data(subtitle.utf8), format: .srt)
            let cue = try XCTUnwrap(document.cues.first)
            XCTAssertEqual(cue.text, phrase + " & <ok>")
            XCTAssertEqual(cue.italic, italic)
        }
    }

    func testSpeechSegmentationDoesNotOverlapOrEscapeThePCMSpan() {
        let frameSamples = TranslationPCMFrame.samples
        let speech = (0..<frameSamples).flatMap { index -> [UInt8] in
            let sample = Int16(sin(Double(index) * 2 * .pi / 40) * 12_000)
            let bits = UInt16(bitPattern: sample)
            return [UInt8(truncatingIfNeeded: bits), UInt8(bits >> 8)]
        }
        let silence = Data(repeating: 0, count: frameSamples * 2)
        var random = PlaybackPropertySeed(state: 0x7d2a13)
        for trial in 0..<120 {
            let frames = 155 + random.integer(230)
            let skipped = 8 + random.integer(30)
            var pcm = Data()
            for index in 0..<frames {
                if index < skipped || (90..<118).contains(index) && trial.isMultiple(of: 3) { pcm.append(silence) }
                else { pcm.append(contentsOf: speech) }
            }
            let tail = random.integer(frameSamples)
            if tail > 0 { pcm.append(contentsOf: speech.prefix(tail * 2)) }
            let duration = Double(pcm.count / 2) / 16_000
            var vad = LocalSpeechVAD(skipSilence: trial.isMultiple(of: 2), shortFirst: true)
            var segments: [LocalSpeechSegment] = []
            var cursor = 0
            while cursor < pcm.count {
                let end = min(pcm.count, cursor + 2 * (1 + random.integer(2_400)))
                segments += vad.append(pcm: pcm.subdata(in: cursor..<end), startTime: Double(cursor / 2) / 16_000)
                cursor = end
            }
            segments += vad.finish()
            XCTAssertFalse(segments.isEmpty)
            var priorEnd = 0.0
            for segment in segments {
                XCTAssertGreaterThanOrEqual(segment.startTime, priorEnd)
                XCTAssertGreaterThan(segment.endTime, segment.startTime)
                XCTAssertLessThanOrEqual(segment.endTime, duration + 0.000_001)
                XCTAssertEqual(segment.endTime - segment.startTime, Double(segment.pcm.count / 2) / 16_000, accuracy: 0.000_001)
                priorEnd = segment.endTime
            }
        }
    }

    private func assertCueBounds(_ cues: [AITranslationCue], start: Double, end: Double,
                                 file: StaticString = #filePath, line: UInt = #line) {
        var previousEnd = start
        for cue in cues {
            XCTAssertGreaterThanOrEqual(cue.startTime, previousEnd, file: file, line: line)
            XCTAssertGreaterThan(cue.endTime, cue.startTime, file: file, line: line)
            XCTAssertLessThanOrEqual(cue.endTime, end, file: file, line: line)
            previousEnd = cue.endTime
        }
    }

    private struct UnusedTranslationProvider: LiveTranslationProvider {
        func translate(_ request: LiveTranslationRequest) async throws -> LiveTranslationResult? { nil }
        func testConnection() async throws {}
    }
}

struct PlaybackPropertySeed {
    var state: UInt64

    mutating func next() -> UInt64 {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return state
    }

    mutating func integer(_ upperBound: Int) -> Int { Int((next() >> 32) % UInt64(upperBound)) }
    mutating func unit() -> Double { Double(next() >> 11) / 9_007_199_254_740_992 }
}
