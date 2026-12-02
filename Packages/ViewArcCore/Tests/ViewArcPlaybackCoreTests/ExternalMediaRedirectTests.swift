import Foundation
import XCTest
import ViewArcPlaybackCore

final class ExternalMediaRedirectTests: XCTestCase {
    private let jellyfin = "jellyfin.media.example.net"

    func testExternalRedirectIsAllowedByDefaultAndPreservesTheSignedURL() throws {
        let signed = try XCTUnwrap(URL(string: "https://Assets.Example.net:443/a%2Fb.mp4?ApiKey=cdn-key&token=a%2Bb%2Fc&sign=%252F"))
        guard case let .allowed(allowed, host) = ExternalMediaRedirect.evaluate(signed, jellyfinHost: jellyfin, containsJellyfinCredential: { _ in false }) else {
            return XCTFail("Expected the configured server to delegate this redirect by default")
        }
        XCTAssertEqual(allowed.absoluteString, signed.absoluteString)
        XCTAssertEqual(host, "assets.example.net")
    }

    func testServerSettingCanDisableAnOtherwiseEligibleRedirect() throws {
        let link = try XCTUnwrap(URL(string: "https://assets.example.net/video.mp4?signature=fixture"))
        XCTAssertEqual(decision(for: link, enabled: false), .disabled)
    }

    func testRedirectMaintainsHTTPSAndCredentialRequirements() throws {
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
            XCTAssertEqual(decision(for: url), .rejected)
            XCTAssertEqual(decision(for: url, enabled: false), .rejected)
        }
        let signed = try XCTUnwrap(URL(string: "https://assets.example.net/a.mp4?token=fixture"))
        XCTAssertEqual(ExternalMediaRedirect.evaluate(signed, jellyfinHost: jellyfin) { _ in true },
                       .rejected)
    }

    func testOnlyTheConfiguredServerCanDelegateADifferentHost() throws {
        let same = try XCTUnwrap(URL(string: "https://ASSETS.example.net/next.mp4"))
        let different = try XCTUnwrap(URL(string: "https://other.example.net/next.mp4"))
        XCTAssertEqual(decision(for: same, delegatedHost: "assets.example.net"), .allowed(url: same, host: "assets.example.net"))
        XCTAssertEqual(decision(for: different, delegatedHost: "assets.example.net"), .rejected)
        XCTAssertEqual(decision(for: different), .allowed(url: different, host: "other.example.net"))
    }

    func testForeignChainCannotReturnToTheConfiguredJellyfinHost() throws {
        let link = try XCTUnwrap(URL(string: "https://Jellyfin.Media.Example.Net/outside-proxy-prefix/a.mp4"))
        XCTAssertEqual(decision(for: link, delegatedHost: "assets.example.net"), .rejected)
        XCTAssertEqual(ExternalMediaRedirect.evaluate(link, jellyfinHost: jellyfin + ".") { _ in false },
                       .rejected)
    }

    func testOnlyPublicIPLiteralsCanUseAlternateHTTPSPorts() throws {
        for address in ["8.8.8.8", "[2606:4700:4700::1111]"] {
            let link = try XCTUnwrap(URL(string: "https://\(address):8443/video.mp4"))
            guard case .allowed = decision(for: link) else { return XCTFail("Expected a public IP literal") }
        }
        for address in ["100.64.0.1", "192.168.1.1", "169.254.169.254", "[fd00::1]", "[fe80::1]", "[::ffff:127.0.0.1]", "assets.example.net"] {
            let link = try XCTUnwrap(URL(string: "https://\(address):8443/video.mp4"))
            XCTAssertEqual(decision(for: link), .rejected)
        }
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

    func testDisabledDiagnosticDoesNotCarryATargetAddress() {
        let failure = RelayPlaybackFailure(stage: .source, reason: .externalRedirectDisabled)
        XCTAssertEqual(failure.diagnosticLine, "媒体流 · 外部媒体跳转已关闭")
        XCTAssertTrue(failure.message.contains("已关闭"))
        XCTAssertEqual(Mirror(reflecting: failure.reason).children.count, 0)
    }

    private func decision(for url: URL, enabled: Bool = true, delegatedHost: String? = nil) -> ExternalMediaRedirect.Decision {
        ExternalMediaRedirect.evaluate(url, jellyfinHost: jellyfin, allowsExternalMediaRedirects: enabled,
                                       delegatedHost: delegatedHost) { _ in false }
    }
}
