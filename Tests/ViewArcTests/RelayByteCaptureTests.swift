import Foundation
import ViewArcCore
import ViewArcPlaybackCore
import XCTest
@testable import ViewArc

final class RelayByteCaptureTests: XCTestCase {
    func testDirectPlayRetainsMetadataAndTogglesCaptureForAnActiveWriter() throws {
        let server = try ServerAddress("https://media.example")
        let profile = AccountProfile(server: server, serverName: "Test", userID: "1", username: "testing")
        let account = try JellyfinAccount(profile: profile, keychainCredential: Data("fixture-token".utf8))
        let authorization = JellyfinClient().playbackAuthorization(for: account)
        let relay = MediaRelay(authorization: authorization, mode: .directPlay) { _ in }
        let cache = try XCTUnwrap(relay.audioLookaheadCache)
        let reader = cache.makeReader()
        let url = try XCTUnwrap(URL(string: "https://media.example/movie.mp4"))
        let total: Int64 = 24 * 1024 * 1024
        let firstWindowOffset = 8 * 1024 * 1024
        let full = try XCTUnwrap(ProgressiveMediaRange.cacheCoverage(status: 200, requestedRange: nil,
            contentRange: nil, contentLength: nil, expectedLength: total, contentEncoding: nil))
        let writer = try XCTUnwrap(cache.beginResponse(full, endpoint: url, responseURL: url,
            eTag: "\"movie\"", lastModified: nil, responseDate: nil, authenticated: true))
        let tail = try coverage("\(total - 4)-\(total - 1)", total: total)
        let tailWriter = try XCTUnwrap(cache.beginResponse(tail, endpoint: url, responseURL: url,
            eTag: "\"movie\"", lastModified: nil, responseDate: nil, authenticated: true))
        cache.append(Data(repeating: 1, count: firstWindowOffset + 4), to: writer)
        cache.append(Data([5, 6, 7, 8]), to: tailWriter)
        cache.endResponse(tailWriter)
        XCTAssertEqual(reader.fileLength, total)
        XCTAssertEqual(try reader.readCachedBytes(offset: 0, length: 4, waitUntilAvailable: false), Data(repeating: 1, count: 4))
        XCTAssertEqual(try reader.readCachedBytes(offset: total - 4, length: 4, waitUntilAvailable: false), Data([5, 6, 7, 8]))
        XCTAssertThrowsError(try reader.readCachedBytes(offset: Int64(firstWindowOffset), length: 4, waitUntilAvailable: false))

        relay.setByteCaptureEnabled(true)
        XCTAssertTrue(relay.audioLookaheadCache === cache)
        let activeOffset = Int64(firstWindowOffset + 4)
        cache.append(Data([2, 3, 4, 5]), to: writer)
        XCTAssertEqual(try reader.readCachedBytes(offset: activeOffset, length: 4, waitUntilAvailable: false), Data([2, 3, 4, 5]))
        XCTAssertEqual(try reader.readCachedBytes(offset: 0, length: 4, waitUntilAvailable: false), Data(repeating: 1, count: 4))

        relay.setByteCaptureEnabled(false)
        XCTAssertThrowsError(try reader.readCachedBytes(offset: activeOffset, length: 4, waitUntilAvailable: false))
        XCTAssertEqual(try reader.readCachedBytes(offset: 0, length: 4, waitUntilAvailable: false), Data(repeating: 1, count: 4))
        XCTAssertEqual(try reader.readCachedBytes(offset: total - 4, length: 4, waitUntilAvailable: false), Data([5, 6, 7, 8]))
        relay.setByteCaptureEnabled(true)
        XCTAssertTrue(relay.audioLookaheadCache === cache)
        XCTAssertThrowsError(try reader.readCachedBytes(offset: activeOffset, length: 4, waitUntilAvailable: false))
        cache.endResponse(writer)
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
