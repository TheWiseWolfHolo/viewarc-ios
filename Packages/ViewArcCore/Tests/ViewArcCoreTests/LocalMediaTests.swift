import Foundation
import ViewArcCore
import XCTest

final class LocalMediaTests: XCTestCase {
    private let videoURL = URL(fileURLWithPath: "/videos/片名.2026.mp4")

    func testSidecarMatchesFormatAndOptionalLanguageInSameDirectory() {
        for format in ["srt", "ass", "ssa", "vtt", "sup"] {
            let url = URL(fileURLWithPath: "/videos/片名.2026.\(format.uppercased())")
            let result = LocalSubtitleFile(url: url, videoURL: videoURL)
            XCTAssertEqual(result?.codec, format)
            XCTAssertEqual(result?.isText, format != "sup")
            XCTAssertNil(result?.language)
        }
        let chinese = URL(fileURLWithPath: "/videos/片名.2026.zh_Hans.srt")
        XCTAssertEqual(LocalSubtitleFile(url: chinese, videoURL: videoURL)?.language, "zh-Hans")
    }

    func testSidecarRejectsOtherStemsFormatsAndLocations() {
        for path in ["/videos/片名.2026-extra.srt", "/videos/片名.2026.1080p.srt", "/videos/片名.2026.mp4",
                     "/videos/片名.2026.zh.txt", "/other/片名.2026.zh.srt"] {
            XCTAssertNil(LocalSubtitleFile(url: URL(fileURLWithPath: path), videoURL: videoURL), path)
        }
    }

    func testResumeBoundaryAndMissingDuration() {
        XCTAssertEqual(LocalMediaProgress.resumePosition(95, duration: 100), 95)
        XCTAssertNil(LocalMediaProgress.resumePosition(95.01, duration: 100))
        XCTAssertNil(LocalMediaProgress.resumePosition(100, duration: 100))
        XCTAssertEqual(LocalMediaProgress.resumePosition(30, duration: nil), 30)
        XCTAssertNil(LocalMediaProgress.resumePosition(0, duration: 100))
        XCTAssertNil(LocalMediaProgress.resumePosition(.nan, duration: 100))
        XCTAssertEqual(LocalMediaProgress.ticks(for: 12.5), 125_000_000)
        XCTAssertNil(LocalMediaProgress.ticks(for: .greatestFiniteMagnitude))
    }
}
