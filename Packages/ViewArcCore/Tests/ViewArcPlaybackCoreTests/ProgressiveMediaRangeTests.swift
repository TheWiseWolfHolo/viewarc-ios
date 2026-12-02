import XCTest
import ViewArcPlaybackCore

final class ProgressiveMediaRangeTests: XCTestCase {
    func testReturnsLengthForMatchingPartialResponse() throws {
        XCTAssertEqual(try length("bytes=100-199", "bytes 100-199/200", contentLength: "100"), 100)
        XCTAssertEqual(try length("bytes=100-199", "bytes 100-149/150"), 50)
        XCTAssertEqual(try length("bytes=100-", "BYTES 100-149/*", contentEncoding: "Identity"), 50)
        XCTAssertEqual(try length("bytes=-100", "bytes 100-199/200"), 100)
        XCTAssertEqual(try length("bytes=-500", "bytes 0-199/200"), 200)
    }

    func testFullResponseOnlyPassesForUnrangedOrZeroBasedRequests() throws {
        XCTAssertNil(try length(nil, status: 200))
        XCTAssertNil(try length("bytes=0-", status: 200))
        XCTAssertThrowsError(try length("bytes=0-1", status: 200)) { error in
            XCTAssertEqual(error as? ProgressiveMediaRange.Failure, .ignored)
        }
        XCTAssertThrowsError(try length("bytes=1-", status: 200)) { error in
            XCTAssertEqual(error as? ProgressiveMediaRange.Failure, .ignored)
        }
        XCTAssertThrowsError(try length("bytes=-100", status: 200)) { error in
            XCTAssertEqual(error as? ProgressiveMediaRange.Failure, .ignored)
        }
    }

    func testRejectsPartialResponseWithUnrequestedOffsets() {
        let examples: [(String?, String)] = [
            (nil, "bytes 0-49/200"),
            ("bytes=100-149", "bytes 99-149/200"),
            ("bytes=100-149", "bytes 101-149/200"),
            ("bytes=100-149", "bytes 100-150/200"),
            ("bytes=-50", "bytes 149-199/200"),
            ("bytes=-50", "bytes 150-199/*"),
        ]
        for (request, returned) in examples {
            XCTAssertThrowsError(try length(request, returned)) { error in
                XCTAssertEqual(error as? ProgressiveMediaRange.Failure, .mismatchedOffset)
            }
        }
    }

    func testRejectsMalformedRangesAndOverflow() {
        let examples: [String?] = [
            nil, "bytes 0-10/10", "bytes 10-0/*", "bytes 0-9223372036854775807/*",
            "bytes 0-9223372036854775808/*", "bytes 0-4/10, bytes 5-9/10", "items 0-9/10",
        ]
        for contentRange in examples {
            XCTAssertThrowsError(try length("bytes=0-", contentRange)) { error in
                XCTAssertEqual(error as? ProgressiveMediaRange.Failure, .invalidContentRange)
            }
        }
    }

    func testRejectsConflictingLengthAndEncodedPartialBody() {
        XCTAssertThrowsError(try length("bytes=0-", "bytes 0-9/100", contentLength: "11")) { error in
            XCTAssertEqual(error as? ProgressiveMediaRange.Failure, .mismatchedLength)
        }
        XCTAssertThrowsError(try length("bytes=0-", "bytes 0-9/100", contentEncoding: "gzip")) { error in
            XCTAssertEqual(error as? ProgressiveMediaRange.Failure, .encodedContent)
        }
    }

    func testResumeAcceptsOnlyTheRemainingRangeOfTheSameRepresentation() throws {
        var resume = try XCTUnwrap(ProgressiveMediaRange.Resume(status: 206, contentRange: "bytes 100-199/300",
                                                               length: 100, eTag: "\"video-v1\"", contentEncoding: nil))
        resume.bytesSent = 30
        XCTAssertEqual(resume.range, "bytes=130-199")
        XCTAssertTrue(resume.accepts(status: 206, contentRange: "bytes 130-199/300", contentLength: " 70 ", eTag: "\"video-v1\"", contentEncoding: nil))
        XCTAssertFalse(resume.accepts(status: 206, contentRange: "bytes 130-199/300", contentLength: "70", eTag: "\"video-v2\"", contentEncoding: nil))
        XCTAssertFalse(resume.accepts(status: 206, contentRange: "bytes 129-199/300", contentLength: "71", eTag: "\"video-v1\"", contentEncoding: nil))
        XCTAssertFalse(resume.accepts(status: 206, contentRange: "bytes 130-199/301", contentLength: "70", eTag: "\"video-v1\"", contentEncoding: nil))
        XCTAssertNil(ProgressiveMediaRange.Resume(status: 200, contentRange: nil, length: 100,
                                                 eTag: "W/\"video-v1\"", contentEncoding: nil))
    }

    private func length(_ requestedRange: String?, _ contentRange: String? = nil, status: Int = 206,
                        contentLength: String? = nil, contentEncoding: String? = nil) throws -> Int64? {
        try ProgressiveMediaRange.contentLength(status: status, requestedRange: requestedRange, contentRange: contentRange,
                                                contentLength: contentLength, contentEncoding: contentEncoding).get()
    }
}
