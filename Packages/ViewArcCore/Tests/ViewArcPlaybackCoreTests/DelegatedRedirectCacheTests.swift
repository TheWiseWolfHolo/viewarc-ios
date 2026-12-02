import Foundation
import XCTest
import ViewArcPlaybackCore

final class DelegatedRedirectCacheTests: XCTestCase {
    func testExpiryAndInvalidationDoNotRemoveANewerSignature() throws {
        let first = try XCTUnwrap(URL(string: "https://cdn.example.net/video?exp=1000&sig=first"))
        let second = try XCTUnwrap(URL(string: "https://cdn.example.net/video?Expires=1050&sig=second"))
        let now = Date(timeIntervalSince1970: 900)
        var cache = DelegatedRedirectCache()
        cache.store(url: first, host: "cdn.example.net", now: now)
        XCTAssertEqual(cache.validEntry(at: now)?.url, first)
        cache.store(url: second, host: "cdn.example.net", now: now)
        cache.invalidate(first)
        XCTAssertEqual(cache.validEntry(at: Date(timeIntervalSince1970: 1_034))?.url, second)
        XCTAssertNil(cache.validEntry(at: Date(timeIntervalSince1970: 1_035)))
    }
}
