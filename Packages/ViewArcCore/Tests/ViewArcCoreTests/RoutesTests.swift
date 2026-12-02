import Foundation
import XCTest
@testable import ViewArcCore

final class RoutesTests: XCTestCase {
    func testNormalizesAddressAndChecksRedirectScope() throws {
        let root = try ServerAddress("Media.Example:443/jellyfin/")
        XCTAssertEqual(root.url.absoluteString, "https://media.example/jellyfin")
        let permitted = [
            "https://media.example:443/jellyfin/Items",
            "https://MEDIA.EXAMPLE/jellyfin/Items",
            "https://media.example/jellyfin",
        ]
        let blocked = [
            "https://media.example:444/jellyfin/Items",
            "http://media.example/jellyfin/Items",
            "https://outside.example/jellyfin/Items",
            "https://media.example/jellyfin2/Items",
            "https://media.example/jellyfin/%2e%2e/Items",
            "https://media.example/jellyfin/%252e%252e/Items",
            "https://media.example/jellyfin/%2fItems",
            "https://user@media.example/jellyfin/Items",
        ]
        for candidate in permitted { XCTAssertTrue(root.permits(try XCTUnwrap(URL(string: candidate))), candidate) }
        for candidate in blocked { XCTAssertFalse(root.permits(try XCTUnwrap(URL(string: candidate))), candidate) }
    }

    func testRejectsEmbeddedCredentialsQueriesAndUnsafeSchemes() {
        for address in ["https://user:p@media.example/jellyfin", "https://media.example/?token=demo",
                        "https://media.example/jellyfin#info", "file:///tmp/hi",
                        "https://media.example/jellyfin/%2F", "https://media.example/jellyfin/%5Cshare"] {
            XCTAssertThrowsError(try ServerAddress(address), address) {
                XCTAssertEqual($0 as? JellyfinError, .invalidServerAddress)
            }
        }
    }

    func testHLSUrlsPreserveReverseProxyPathAndDropCredentialParameters() throws {
        let server = try ServerAddress("https://media.example:9443/services/media")
        let result = try server.playbackURL("/Videos/item/master.m3u8?ApiKey=secret&api_key=secret&Session=kept")
        XCTAssertEqual(result.absoluteString, "https://media.example:9443/services/media/Videos/item/master.m3u8?Session=kept")
        let alreadyPrefixed = try server.playbackURL("/services/media/Videos/item/master.m3u8?token=secret")
        XCTAssertEqual(alreadyPrefixed.path, "/services/media/Videos/item/master.m3u8")
        XCTAssertNil(alreadyPrefixed.query())
        XCTAssertThrowsError(try server.playbackURL("https://media.example:9444/services/media/file"))
        XCTAssertThrowsError(try server.playbackURL("https://outside.example/file"))
        XCTAssertThrowsError(try server.playbackURL("//outside.example/file"))
    }

    func testRoutePreferenceAndExplicitTranscodeConsent() throws {
        let client = JellyfinClient(transport: JellyfinTransport())
        let account = try fixtureAccount()
        let directAndCopy = try info("""
            {"Id":"fallback","SupportsTranscoding":true,"TranscodingUrl":"/Videos/show/master.m3u8?ApiKey=fixture-secret",
             "MediaStreams":[{"Index":0,"Type":"Video","Codec":"h264"},{"Index":1,"Type":"Audio","Codec":"aac"}]},
            {"Id":"original","Container":"mp4","SupportsDirectPlay":true,"MediaStreams":[{"Index":0,"Type":"Video","Codec":"hevc"}]}
            """)
        let direct = try client.playbackRoute(for: account, itemID: "show", info: directAndCopy)
        XCTAssertEqual(direct.mode, .directPlay)
        XCTAssertEqual(direct.source.id, "original")
        XCTAssertEqual(direct.url.pathExtension, "mp4")
        XCTAssertTrue(direct.url.absoluteString.contains("Static=true"))

        let copy = try client.playbackRoute(for: account, itemID: "show", info: directAndCopy, excludingModes: [.directPlay])
        XCTAssertEqual(copy.mode, .remux)
        let copyQuery = URLComponents(url: copy.url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        XCTAssertTrue(copyQuery.contains(URLQueryItem(name: "VideoCodec", value: "copy")))
        XCTAssertTrue(copyQuery.contains(URLQueryItem(name: "AudioCodec", value: "copy")))
        XCTAssertFalse(copy.url.absoluteString.contains("fixture-secret"))

        let vp9 = try info("""
            {"Id":"vp9","SupportsTranscoding":true,"TranscodingUrl":"/Videos/show/master.m3u8?VideoCodec=h264",
             "MediaStreams":[{"Index":0,"Type":"Video","Codec":"vp9"}]}
            """)
        XCTAssertThrowsError(try client.playbackRoute(for: account, itemID: "show", info: vp9)) {
            XCTAssertEqual($0 as? JellyfinError, .transcodingRequired)
        }
        let transcode = try client.playbackRoute(for: account, itemID: "show", info: vp9, allowTranscode: true)
        XCTAssertEqual(transcode.mode, .transcode)
        XCTAssertEqual(transcode.source.id, "vp9")
        let compatible = Dictionary(uniqueKeysWithValues: try XCTUnwrap(
            URLComponents(url: transcode.url, resolvingAgainstBaseURL: false)?.queryItems
        ).compactMap { item in item.value.map { (item.name, $0) } })
        XCTAssertEqual(compatible["VideoCodec"], "h264")
        XCTAssertEqual(compatible["AudioCodec"], "aac")
        XCTAssertEqual(compatible["AllowVideoStreamCopy"], "false")
        XCTAssertEqual(compatible["AllowAudioStreamCopy"], "false")
        XCTAssertEqual(compatible["EnableAutoStreamCopy"], "false")
    }

    func testCompatibilityRequestDisablesCopyAndUsesConservativeCodecs() throws {
        let request = PlaybackInfoRequest(userId: "jellyfin-user", mediaSourceId: "hls-source",
                                          audioStreamIndex: 4, subtitleStreamIndex: 7,
                                          enableDirectPlay: true, enableDirectStream: true,
                                          startTimeTicks: 42, forceCompatibility: true)
        let data = try JSONEncoder().encode(request)
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        for flag in ["EnableDirectPlay", "EnableDirectStream", "AllowVideoStreamCopy", "AllowAudioStreamCopy"] {
            XCTAssertEqual(fields[flag] as? Bool, false, flag)
        }
        XCTAssertEqual(fields["MediaSourceId"] as? String, "hls-source")
        XCTAssertEqual(fields["AudioStreamIndex"] as? Int, 4)
        XCTAssertEqual(fields["SubtitleStreamIndex"] as? Int, 7)
        let profile = try XCTUnwrap(fields["DeviceProfile"] as? [String: Any])
        let hls = try XCTUnwrap((profile["TranscodingProfiles"] as? [[String: Any]])?.first)
        XCTAssertEqual(hls["Protocol"] as? String, "hls")
        XCTAssertEqual(hls["VideoCodec"] as? String, "h264")
        XCTAssertEqual(hls["AudioCodec"] as? String, "aac")
        XCTAssertEqual(hls["EnableSubtitlesInManifest"] as? Bool, true)
    }

    func testRemuxAcceptsSelectedTextRenditionAndRejectsBurnIn() throws {
        let client = JellyfinClient(transport: JellyfinTransport())
        let account = try fixtureAccount()
        func rendition(codec: String, method: String, extra: String = "") throws -> PlaybackInfo {
            try info("""
                {"Id":"hls","SupportsTranscoding":true,
                 "TranscodingUrl":"/Videos/show/master.m3u8?VideoCodec=h264&AudioStreamIndex=2&SubtitleStreamIndex=7&SubtitleMethod=\(method)\(extra)",
                 "MediaStreams":[{"Index":0,"Type":"Video","Codec":"h264"},{"Index":2,"Type":"Audio","Codec":"aac"},
                   {"Index":7,"Type":"Subtitle","Codec":"\(codec)"}]}
                """)
        }
        let text = try client.playbackRoute(for: account, itemID: "show",
                                           info: rendition(codec: "subrip", method: "Hls"),
                                           audioStreamIndex: 2, subtitleStreamIndex: 7)
        XCTAssertEqual(text.mode, .remux)
        XCTAssertEqual(text.boundAudioStreamIndex, 2)
        XCTAssertEqual(text.boundSubtitleStreamIndex, 7)
        XCTAssertEqual(text.subtitleDelivery, .hls)
        XCTAssertTrue(text.url.absoluteString.contains("VideoCodec=copy"))

        for variant in [
            try rendition(codec: "subrip", method: "Encode"),
            try rendition(codec: "hdmv_pgs_subtitle", method: "Hls"),
            try rendition(codec: "subrip", method: "Hls", extra: "&AlwaysBurnInSubtitleWhenTranscoding=true"),
        ] {
            XCTAssertThrowsError(try client.playbackRoute(for: account, itemID: "show", info: variant,
                                                          audioStreamIndex: 2, subtitleStreamIndex: 7)) {
                XCTAssertEqual($0 as? JellyfinError, .transcodingRequired)
            }
        }
    }

    func testRemuxKeepsExplicitSubtitlesOffAndClearsContradictoryManifest() throws {
        let client = JellyfinClient(transport: JellyfinTransport())
        let account = try fixtureAccount()
        let source = try info("""
            {"Id":"hls","SupportsTranscoding":true,
             "TranscodingUrl":"/Videos/show/master.m3u8?EnableSubtitlesInManifest=true&SubtitleMethod=Encode",
             "MediaStreams":[{"Index":0,"Type":"Video","Codec":"h264"}]}
            """)
        let route = try client.playbackRoute(for: account, itemID: "show", info: source, subtitleStreamIndex: -1)
        XCTAssertEqual(route.mode, .remux)
        XCTAssertEqual(route.subtitleDelivery, .dropped)
        XCTAssertEqual(route.boundSubtitleStreamIndex, -1)
        XCTAssertTrue(route.url.absoluteString.contains("EnableSubtitlesInManifest=false"))
    }

    func testPlaybackReportPreservesAnUnmatchedIndexAndExplicitSubtitleOff() throws {
        let client = JellyfinClient(transport: JellyfinTransport())
        let account = try fixtureAccount()
        let source = try info("""
            {"Id":"mp4","SupportsDirectPlay":true,"DefaultAudioStreamIndex":3,"DefaultSubtitleStreamIndex":7}
            """)
        let route = try client.playbackRoute(for: account, itemID: "show", info: source)
        let report = PlaybackReport(itemId: "show", route: route, positionTicks: 300,
                                    isPaused: false, actualTracks: .init(audioStreamIndex: nil, subtitleStreamIndex: -1),
                                    failed: false)
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(report)) as? [String: Any])
        XCTAssertNil(fields["AudioStreamIndex"])
        XCTAssertEqual(fields["SubtitleStreamIndex"] as? Int, -1)
        XCTAssertEqual(fields["MediaSourceId"] as? String, "mp4")
    }

    func testRejectsUnexpectedSameServerEndpointAndDisabledCopy() throws {
        let client = JellyfinClient(transport: JellyfinTransport())
        let account = try fixtureAccount()
        let unexpected = try info("""
            {"Id":"x","SupportsTranscoding":true,"TranscodingUrl":"/Items/my-private-item",
             "MediaStreams":[{"Index":0,"Type":"Video","Codec":"vp9"}]}
            """)
        XCTAssertThrowsError(try client.playbackRoute(for: account, itemID: "show", info: unexpected, allowTranscode: true)) {
            XCTAssertEqual($0 as? JellyfinError, .invalidMediaRoute)
        }
        let copyDisabled = try info("""
            {"Id":"x","SupportsTranscoding":true,"TranscodingUrl":"/Videos/show/master.m3u8?allowVideoStreamCopy=false",
             "MediaStreams":[{"Index":0,"Type":"Video","Codec":"h264"}]}
            """)
        XCTAssertThrowsError(try client.playbackRoute(for: account, itemID: "show", info: copyDisabled)) {
            XCTAssertEqual($0 as? JellyfinError, .transcodingRequired)
        }
    }

    func testCredentialsAndNegotiationURLsDoNotAppearInCommonDebugOutput() throws {
        let client = JellyfinClient(transport: JellyfinTransport())
        let account = try fixtureAccount()
        let auth = client.playbackAuthorization(for: account)
        let result = try info("""
            {"Id":"x","SupportsTranscoding":true,"TranscodingUrl":"/Videos/show/master.m3u8?ApiKey=fixture-secret",
             "MediaStreams":[{"Index":0,"Type":"Video","Codec":"vp9"}]}
            """)
        for value in [account as Any, auth, result, result.mediaSources[0]] {
            XCTAssertFalse(String(reflecting: value).contains("fixture-secret"))
            XCTAssertTrue(Mirror(reflecting: value).children.isEmpty)
        }
    }

    private func info(_ sources: String) throws -> PlaybackInfo {
        try JSONDecoder().decode(PlaybackInfo.self, from: Data("{\"PlaySessionId\":\"sample\",\"MediaSources\":[\(sources)]}".utf8))
    }

    private func fixtureAccount() throws -> JellyfinAccount {
        let profile = AccountProfile(server: try ServerAddress("https://media.example/jellyfin"), serverName: "Fixture",
                                     userID: "user", username: "Viewer")
        return try JellyfinAccount(profile: profile, keychainCredential: Data("fixture-secret".utf8))
    }
}
