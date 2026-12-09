import Foundation
import ViewArcCore
import ViewArcPlaybackCore
import XCTest
@testable import ViewArc

final class RelayByteCaptureTests: XCTestCase {
    func testDirectPlayAllocatesOnlyWhileCaptureIsEnabled() throws {
        let server = try ServerAddress("https://media.example")
        let profile = AccountProfile(server: server, serverName: "Test", userID: "1", username: "testing")
        let account = try JellyfinAccount(profile: profile, keychainCredential: Data("fixture-token".utf8))
        let authorization = JellyfinClient().playbackAuthorization(for: account)
        let relay = MediaRelay(authorization: authorization, mode: .directPlay) { _ in }
        XCTAssertNil(relay.audioLookaheadCache)
        relay.setByteCaptureEnabled(true)
        let initial = try XCTUnwrap(relay.audioLookaheadCache)
        let reader = initial.makeReader()
        relay.setByteCaptureEnabled(true)
        XCTAssertTrue(relay.audioLookaheadCache === initial)
        relay.setByteCaptureEnabled(false)
        XCTAssertNil(relay.audioLookaheadCache)
        XCTAssertThrowsError(try reader.readCachedBytes(offset: 0, length: 1, waitUntilAvailable: false)) {
            XCTAssertTrue($0 is CancellationError)
        }
        relay.setByteCaptureEnabled(true)
        XCTAssertFalse(relay.audioLookaheadCache === initial)
    }

    func testCDNHostRotationRequiresMatchingStrongValidatorAndTotal() throws {
        let before = try XCTUnwrap(URL(string: "https://one.cdn.example/media.mp4"))
        let after = try XCTUnwrap(URL(string: "https://two.cdn.example/media.mp4"))
        let first = try coverage("0-3", total: 8)
        let next = try coverage("4-7", total: 8)
        for (tag, expected) in [("\"value\"", true), ("\"different\"", false), ("W/\"value\"", false)] {
            let cache = RelayByteCache()
            let writer = try XCTUnwrap(cache.beginResponse(first, endpoint: before, responseURL: before,
                eTag: "\"value\"", lastModified: nil, responseDate: nil, authenticated: false))
            cache.append(Data([0, 1, 2, 3]), to: writer)
            cache.endResponse(writer)
            let rotated = cache.beginResponse(next, endpoint: after, responseURL: after,
                eTag: tag, lastModified: nil, responseDate: nil, authenticated: false)
            XCTAssertEqual(rotated != nil, expected)
            if let rotated {
                cache.append(Data([4, 5, 6, 7]), to: rotated)
                let reader = cache.makeReader()
                XCTAssertEqual(try reader.readCachedBytes(offset: 0, length: 8, waitUntilAvailable: false), Data(0..<8))
                XCTAssertEqual(reader.fileLength, 8)
            }
        }

        let cache = RelayByteCache()
        XCTAssertNotNil(cache.beginResponse(first, endpoint: before, responseURL: before,
            eTag: "\"value\"", lastModified: nil, responseDate: nil, authenticated: false))
        XCTAssertNil(cache.beginResponse(try coverage("4-7", total: 10), endpoint: after, responseURL: after,
            eTag: "\"value\"", lastModified: nil, responseDate: nil, authenticated: false))
    }

    func testTailPagesStayAlignedAtInt64Maximum() throws {
        let page: Int64 = 64 * 1024
        let total = Int64.max
        let tail = RelayByteCache.tailPinnedOffset(total: total)
        XCTAssertEqual(tail % page, 0)
        XCTAssertEqual(total - tail, 8 * 1024 * 1024 - 1)
        let finalRange = "\(total - 4)-\(total - 1)"
        let coverage = try coverage(finalRange, total: total)
        let url = try XCTUnwrap(URL(string: "https://cdn.example/large.mp4"))
        let cache = RelayByteCache()
        let writer = try XCTUnwrap(cache.beginResponse(coverage, endpoint: url, responseURL: url,
            eTag: "\"large\"", lastModified: nil, responseDate: nil, authenticated: false))
        let bytes = Data([1, 2, 3, 4])
        cache.append(bytes, to: writer)
        XCTAssertEqual(try cache.makeReader().readCachedBytes(offset: total - 4, length: 4, waitUntilAvailable: false), bytes)
    }

    private func coverage(_ range: String, total: Int64) throws -> ProgressiveMediaRange.ByteCoverage {
        try XCTUnwrap(ProgressiveMediaRange.cacheCoverage(status: 206, requestedRange: "bytes=\(range)",
            contentRange: "bytes \(range)/\(total)", contentLength: "4", expectedLength: 4, contentEncoding: nil))
    }
}
