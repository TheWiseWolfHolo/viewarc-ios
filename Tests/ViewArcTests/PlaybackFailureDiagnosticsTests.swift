import Foundation
import XCTest
@testable import ViewArc

final class PlaybackFailureDiagnosticsTests: XCTestCase {
    func testErrorChainSharesOnlyAllowlistedCategoriesAndNumericCodes() {
        let url = URL(string: "https://example.test/path?token=fixture")!
        let network = NSError(domain: NSURLErrorDomain, code: -1200, userInfo: [NSURLErrorFailingURLErrorKey: url])
        let unrecognized = NSError(domain: url.absoluteString, code: 7, userInfo: [NSUnderlyingErrorKey: network])
        let system = NSError(domain: "AVFoundationErrorDomain", code: -11800, userInfo: [
            NSUnderlyingErrorKey: unrecognized,
            NSLocalizedDescriptionKey: "fixture credential and path"
        ])

        XCTAssertEqual(PlaybackSystemErrorCode.chain(for: system).map(\.label), [
            "AVFoundation -11800", "其他 7", "URLSession -1200"
        ])
    }
}
