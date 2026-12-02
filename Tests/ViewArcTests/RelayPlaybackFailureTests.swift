import Foundation
import XCTest
@testable import ViewArc

final class RelayPlaybackFailureTests: XCTestCase {
    func testResourceClassificationExportsOnlyTheFixedStageLabel() throws {
        let resources: [(String, RelayPlaybackFailure.Stage)] = [
            ("stream.mp4", .source),
            ("master.m3u8", .playlist),
            ("hls1/main/1.mp4", .segment),
            ("PrivateSource/Subtitles/2/subtitles.m3u8", .subtitle),
        ]
        for (path, expected) in resources {
            let url = try XCTUnwrap(URL(string: "https://private.example/jellyfin/Videos/PrivateTitle/\(path)?token=SyntheticSecret"))
            let failure = RelayPlaybackFailure(stage: .init(resourceURL: url), reason: .upstreamHTTP(500))
            XCTAssertEqual(failure.stage, expected)
            XCTAssertTrue(failure.diagnosticLine.contains("HTTP 500"))
            for privateText in ["private.example", "PrivateTitle", "PrivateSource", "jellyfin", "SyntheticSecret"] {
                XCTAssertFalse(failure.diagnosticLine.contains(privateText))
            }
        }
    }

    func testMIMEDiagnosticsClassifyHTMLAndVendorJSONWithoutExposingHeaders() {
        typealias Content = RelayPlaybackFailure.UnexpectedContent
        XCTAssertEqual(Content(mime: "text/html"), .html)
        XCTAssertEqual(Content(mime: "application/problem+json"), .json)
        XCTAssertNil(Content(mime: "application/vnd.apple.mpegurl"))
        XCTAssertNil(Content(mime: "video/mp4"))
        XCTAssertNil(Content(mime: "text/vtt"))
    }

    func testOriginalServerStatusAndBlockedRedirectRemainDistinct() {
        let response = RelayPlaybackFailure(stage: .playlist, reason: .upstreamHTTP(400))
        let redirect = RelayPlaybackFailure(stage: .playlist, reason: .redirectRejected(status: 302))
        XCTAssertTrue(response.diagnosticLine.contains("HTTP 400"))
        XCTAssertTrue(redirect.diagnosticLine.contains("HTTP 302"))
        XCTAssertNotEqual(response, redirect)
    }
}
