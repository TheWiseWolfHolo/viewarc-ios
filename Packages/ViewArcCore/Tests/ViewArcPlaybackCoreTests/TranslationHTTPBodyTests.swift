import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import ViewArcPlaybackCore

final class TranslationHTTPBodyTests: XCTestCase {
    @MainActor
    func testBoundedReadAcceptsTheExactLimitAndRejectsAdvertisedOrReceivedOverflow() async throws {
        let delegate = TranslationRedirectBlocker()
        let configuration = TranslationRedirectBlocker.configuration()
        configuration.protocolClasses = [ChunkedTranslationFixture.self]
        let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let limit = 512 * 1_024
        var random = PlaybackPropertySeed(state: 0xa6b0cd)
        for trial in 0..<120 {
            let bodySize: Int
            let advertised: Int
            switch trial % 4 {
            case 0: bodySize = limit; advertised = limit
            case 1: bodySize = limit + 1 + random.integer(8_192); advertised = -1
            case 2: bodySize = random.integer(2_048); advertised = limit + 1 + random.integer(100_000)
            default: bodySize = random.integer(limit); advertised = -1
            }
            let chunkSize = 8_192 + random.integer(22_000)
            let url = try XCTUnwrap(URL(string: "https://translation.test/\(bodySize)/\(advertised)/\(chunkSize)"))
            let accepted = bodySize <= limit && advertised <= limit
            do {
                let (data, response) = try await delegate.read(URLRequest(url: url), in: session)
                XCTAssertTrue(accepted, "Trial \(trial)")
                XCTAssertEqual(response.statusCode, 200)
                XCTAssertEqual(data, Data(repeating: 0x61, count: bodySize))
            } catch {
                XCTAssertFalse(accepted, "Trial \(trial): \(error)")
                XCTAssertEqual(error as? LiveTranslationError, .invalidResponse)
            }
        }
    }
}

private final class ChunkedTranslationFixture: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { request.url?.host() == "translation.test" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let fields = url.pathComponents.dropFirst().compactMap(Int.init)
        guard fields.count == 3 else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let headers = fields[1] >= 0 ? ["Content-Length": String(fields[1])] : [:]
        guard let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        for start in stride(from: 0, to: fields[0], by: fields[2]) {
            let chunk = Data(repeating: 0x61, count: min(fields[2], fields[0] - start))
            client?.urlProtocol(self, didLoad: chunk)
        }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
