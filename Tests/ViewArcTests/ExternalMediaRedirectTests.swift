import Foundation
import XCTest
@testable import ViewArc

final class ExternalMediaRedirectTests: XCTestCase {
    private let jellyfin = "jellyfin.media.example.net"

    func testExternalRedirectRequiresExactHostAndPreservesTheSignedURL() throws {
        let signed = try XCTUnwrap(URL(string: "https://Assets.Example.net:443/a%2Fb.mp4?ApiKey=cdn-key&token=a%2Bb%2Fc&sign=%252F"))
        XCTAssertEqual(decision(for: signed, approved: []), .approvalRequired("assets.example.net"))
        XCTAssertEqual(decision(for: signed, approved: ["example.net", "*.example.net"]), .approvalRequired("assets.example.net"))
        guard case let .allowed(allowed) = decision(for: signed, approved: ["assets.example.net"]) else {
            return XCTFail("Expected the exact-host grant to permit this redirect")
        }
        XCTAssertEqual(allowed.absoluteString, signed.absoluteString)
    }

    func testApprovedHostCannotOverridePublicHTTPSAndCredentialRequirements() throws {
        let cases = [
            "http://assets.example.net/a.mp4",
            "https://assets.example.net:444/a.mp4",
            "https://user:pass@assets.example.net/a.mp4",
            "https://assets.example.net/a.mp4#fragment",
            "https://127.0.0.1/a.mp4",
            "https://[::1]/a.mp4",
            "https://localhost/a.mp4",
            "https://files.lan/a.mp4",
            "https://files.internal/a.mp4",
            "https://files.test/a.mp4",
            "https://files.home.arpa/a.mp4",
            "https://assets.example.net/a.m3u8?signature=fixture",
            "https://assets.example.net/a.mp4?X-Emby-Token=fixture",
        ]
        for value in cases {
            let url = try XCTUnwrap(URL(string: value))
            XCTAssertEqual(decision(for: url, approved: ["assets.example.net", "files.internal", "files.test", "127.0.0.1"]), .rejected)
        }
        let signed = try XCTUnwrap(URL(string: "https://assets.example.net/a.mp4?token=fixture"))
        XCTAssertEqual(ExternalMediaRedirect.evaluate(signed, jellyfinHost: jellyfin, approvedHosts: ["assets.example.net"]) { _ in true },
                       .rejected)
    }

    func testForeignChainCannotReturnToTheConfiguredJellyfinHost() throws {
        let link = try XCTUnwrap(URL(string: "https://Jellyfin.Media.Example.Net/outside-proxy-prefix/a.mp4"))
        XCTAssertEqual(decision(for: link, approved: [jellyfin]), .rejected)
        XCTAssertEqual(ExternalMediaRedirect.evaluate(link, jellyfinHost: jellyfin + ".", approvedHosts: [jellyfin]) { _ in false },
                       .rejected)
    }

    func testAnonymousRequestsCarryOnlySafeHeadersAndTheOriginalURL() throws {
        let url = try XCTUnwrap(URL(string: "https://assets.example.net/a%2Fb.mp4?token=cdn-fixture"))
        let range = ExternalMediaRedirect.request(to: url, method: "GET", byteRange: "bytes=123-456")
        XCTAssertEqual(range.url?.absoluteString, url.absoluteString)
        XCTAssertEqual(range.httpMethod, "GET")
        XCTAssertFalse(range.httpShouldHandleCookies)
        XCTAssertEqual(range.value(forHTTPHeaderField: "Range"), "bytes=123-456")
        XCTAssertEqual(range.value(forHTTPHeaderField: "Accept-Encoding"), "identity")
        XCTAssertEqual(Set((range.allHTTPHeaderFields ?? [:]).keys.map { $0.lowercased() }), ["range", "accept-encoding"])
        let head = ExternalMediaRedirect.request(to: url, method: "HEAD", byteRange: nil)
        XCTAssertEqual(head.httpMethod, "HEAD")
        XCTAssertNil(head.value(forHTTPHeaderField: "Range"))
        XCTAssertNil(head.httpBody)
    }

    func testBodyProbeRejectsPlaylistsWithMisleadingContentTypes() {
        XCTAssertEqual(ExternalMediaRedirect.probeBody(Data("#EX".utf8), isComplete: false), .needsMore)
        XCTAssertEqual(ExternalMediaRedirect.probeBody(Data(" \r\n#EXTM3U\n".utf8), isComplete: false), .playlist)
        let withBOM = Data([0xef, 0xbb, 0xbf]) + Data("#EXTM3U\n".utf8)
        XCTAssertEqual(ExternalMediaRedirect.probeBody(withBOM, isComplete: false), .playlist)
        XCTAssertEqual(ExternalMediaRedirect.probeBody(Data([0x00]), isComplete: true), .media)
        XCTAssertEqual(ExternalMediaRedirect.probeBody(Data([0x00, 0x00, 0x00, 0x20]), isComplete: false), .media)
    }

    func testApprovalDiagnosticDoesNotDiscloseTheRequestedHost() {
        let host = "private-cdn.example.net"
        let failure = RelayPlaybackFailure(stage: .source, reason: .redirectApprovalRequired(host: host))
        XCTAssertFalse(failure.diagnosticLine.contains(host))
        XCTAssertFalse(failure.message.contains(host))
        XCTAssertFalse(String(reflecting: failure.reason).contains(host))
        XCTAssertEqual(Mirror(reflecting: failure.reason).children.count, 0)
    }

    private func decision(for url: URL, approved: Set<String>) -> ExternalMediaRedirect.Decision {
        ExternalMediaRedirect.evaluate(url, jellyfinHost: jellyfin, approvedHosts: approved) { _ in false }
    }
}
