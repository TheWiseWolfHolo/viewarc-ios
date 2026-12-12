import Foundation
import XCTest
@testable import ViewArcCore

final class RoutesTests: XCTestCase {
    func testPastedWebPagePreservesReverseProxyPrefixAndRecognizesLAN() throws {
        let page = try ServerAddress("https://Media.Example/jellyfin/web/index.html#!/login.html?serverId=fixture")
        XCTAssertEqual(page.url.absoluteString, "https://media.example/jellyfin")
        for suffix in ["/web", "/web/", "/web/#/home.html", "/WEB/?serverId=fixture#/home.html"] {
            XCTAssertEqual(try ServerAddress("https://Media.Example/jellyfin\(suffix)").url.absoluteString,
                           "https://media.example/jellyfin")
        }
        XCTAssertEqual(try ServerAddress("https://Media.Example/web/#/home.html").url.absoluteString, "https://media.example")
        XCTAssertEqual(try ServerAddress("192.168.1.7/share").url.absoluteString, "http://192.168.1.7/share")
        XCTAssertEqual(try ServerAddress("media.example:8096/jellyfin").url.absoluteString, "http://media.example:8096/jellyfin")
        XCTAssertEqual(try ServerAddress("https://192.168.1.7:8096").url.scheme, "https")
    }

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
            {"Id":"original","Container":"mov,mp4,m4a,3gp,3g2,mj2","SupportsDirectPlay":true,
             "MediaStreams":[{"Index":0,"Type":"Video","Codec":"hevc"}]}
            """)
        let direct = try client.playbackRoute(for: account, itemID: "show", info: directAndCopy)
        XCTAssertEqual(direct.mode, .directPlay)
        XCTAssertEqual(direct.source.id, "original")
        XCTAssertEqual(direct.url.pathExtension, "mov")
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
        XCTAssertEqual(compatible["MaxWidth"], "3840")
        XCTAssertEqual(compatible["MaxHeight"], "2160")
        XCTAssertEqual(compatible["MaxFramerate"], "30")
        XCTAssertEqual(compatible["VideoBitRate"], "19500000")
    }

    func testNegotiatedHLSMatchesBothUUIDSpellingsForTheSameItem() throws {
        let client = JellyfinClient(transport: JellyfinTransport())
        let account = try fixtureAccount()
        let compact = "a1b2c3d4e5f640078123456789abcdef"
        let hyphenated = "A1B2C3D4-E5F6-4007-8123-456789ABCDEF"
        for (itemID, offeredID) in [(compact, hyphenated), (hyphenated, compact)] {
            let hls = try info("""
                {"Id":"hls","SupportsDirectStream":true,
                 "TranscodingUrl":"/jellyfin/videos/\(offeredID)/master.m3u8?AudioStreamIndex=1",
                 "MediaStreams":[{"Index":0,"Type":"Video","Codec":"h264"},{"Index":1,"Type":"Audio","Codec":"aac"}]}
                """)
            let route = try client.playbackRoute(for: account, itemID: itemID, info: hls)
            XCTAssertEqual(route.mode, .remux)
            XCTAssertEqual(route.url.path, "/jellyfin/videos/\(offeredID)/master.m3u8")
            XCTAssertThrowsError(try client.playbackRoute(for: account, itemID: "a1b2c3d4e5f640078123456789abcdee", info: hls)) {
                XCTAssertEqual($0 as? JellyfinError, .invalidMediaRoute)
            }
        }
    }

    func testVideoIncompatibilityReasonsNeverNegotiateCopyOrLeakTokens() throws {
        let client = JellyfinClient(transport: JellyfinTransport())
        let account = try fixtureAccount()
        let reasons = [
            "VideoResolutionNotSupported", "VideoFramerateNotSupported",
            "AnamorphicVideoNotSupported", "InterlacedVideoNotSupported",
        ]
        var random = JellyfinPropertySeed(state: 0x402f)
        for trial in 0..<160 {
            let reason = reasons[trial % reasons.count]
            let name = random.integer(2) == 0 ? "TranscodeReasons" : "transcodereasons"
            let value = random.integer(2) == 0 ? reason.uppercased() : reason
            let codec = random.integer(2) == 0 ? "hevc" : "h264"
            let offered = "/Videos/show/master.m3u8?\(name)=ContainerNotSupported%2C\(value)&api_key=fixture-secret"
            let source = try info("""
                {"Id":"hls","SupportsTranscoding":true,"TranscodingUrl":"\(offered)",
                 "MediaStreams":[{"Index":0,"Type":"Video","Codec":"\(codec)"}]}
                """)
            XCTAssertThrowsError(try client.playbackRoute(for: account, itemID: "show", info: source)) {
                XCTAssertEqual($0 as? JellyfinError, .transcodingRequired)
            }
            let authorized = try client.playbackRoute(for: account, itemID: "show", info: source, allowTranscode: true)
            XCTAssertEqual(authorized.mode, .transcode)
            XCTAssertFalse(authorized.url.absoluteString.contains("fixture-secret"))
            XCTAssertFalse(authorized.url.absoluteString.contains("VideoCodec=copy"))
        }
        let hidden = try info("""
            {"Id":"hls","SupportsTranscoding":true,"TranscodingUrl":"/Videos/show/master.m3u8?custom=%2566ixture-secret",
             "MediaStreams":[{"Index":0,"Type":"Video","Codec":"h264"}]}
            """)
        XCTAssertThrowsError(try client.playbackRoute(for: account, itemID: "show", info: hidden, allowTranscode: true)) {
            XCTAssertEqual($0 as? JellyfinError, .invalidMediaRoute)
        }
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
        XCTAssertEqual(fields["MaxStreamingBitrate"] as? Int, 20_000_000)
        let profile = try XCTUnwrap(fields["DeviceProfile"] as? [String: Any])
        XCTAssertEqual(profile["MaxStreamingBitrate"] as? Int, 20_000_000)
        let hls = try XCTUnwrap((profile["TranscodingProfiles"] as? [[String: Any]])?.first)
        XCTAssertEqual(hls["Protocol"] as? String, "hls")
        XCTAssertEqual(hls["VideoCodec"] as? String, "h264")
        XCTAssertEqual(hls["AudioCodec"] as? String, "aac")
        XCTAssertEqual(hls["EnableSubtitlesInManifest"] as? Bool, true)
        let conditions = try XCTUnwrap(hls["Conditions"] as? [[String: String]])
        XCTAssertEqual(conditions, [
            ["Condition": "LessThanEqual", "Property": "Width", "Value": "3840"],
            ["Condition": "LessThanEqual", "Property": "Height", "Value": "2160"],
            ["Condition": "LessThanEqual", "Property": "VideoFramerate", "Value": "30"],
        ])
    }

    func testCompatibilityPreservesLowerLimitsAndLeavesRemuxUntouched() throws {
        let client = JellyfinClient(transport: JellyfinTransport())
        let account = try fixtureAccount()
        let source = try info("""
            {"Id":"hls","SupportsTranscoding":true,
             "TranscodingUrl":"/Videos/show/master.m3u8?MaxWidth=1920&maxWidth=7680&maxHeight=4320&MaxFramerate=23.976&VideoBitrate=7200000",
             "MediaStreams":[{"Index":0,"Type":"Video","Codec":"hevc"}]}
            """)
        let copied = try client.playbackRoute(for: account, itemID: "show", info: source)
        XCTAssertEqual(copied.mode, .remux)
        XCTAssertTrue(copied.url.absoluteString.contains("maxHeight=4320"))
        XCTAssertFalse(copied.url.absoluteString.contains("MaxHeight=2160"))

        let compatible = try client.playbackRoute(for: account, itemID: "show", info: source, allowTranscode: true,
                                                  excludingModes: [.directPlay, .remux])
        let values = Dictionary(uniqueKeysWithValues: try XCTUnwrap(
            URLComponents(url: compatible.url, resolvingAgainstBaseURL: false)?.queryItems
        ).compactMap { item in item.value.map { (item.name.lowercased(), $0) } })
        XCTAssertEqual(values["maxwidth"], "1920")
        XCTAssertEqual(values["maxheight"], "2160")
        XCTAssertEqual(values["maxframerate"], "23.976")
        XCTAssertEqual(values["videobitrate"], "7200000")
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

    func testRemuxUsesExternalSubtitleMetadataWhenTheHLSURLHasNoBinding() throws {
        let client = JellyfinClient(transport: JellyfinTransport())
        let account = try fixtureAccount()
        func source(codec: String = "subrip", isExternal: Bool = true, delivery: String = "External",
                    extraQuery: String = "") throws -> PlaybackInfo {
            try info("""
                {"Id":"hls","SupportsTranscoding":true,"DefaultSubtitleStreamIndex":7,
                 "TranscodingUrl":"/Videos/show/master.m3u8?AudioStreamIndex=2\(extraQuery)",
                 "MediaStreams":[{"Index":0,"Type":"Video","Codec":"h264"},{"Index":2,"Type":"Audio","Codec":"aac"},
                   {"Index":7,"Type":"Subtitle","Codec":"\(codec)","IsTextSubtitleStream":true,
                    "IsExternal":\(isExternal),"DeliveryMethod":"\(delivery)"}]}
                """)
        }

        let route = try client.playbackRoute(for: account, itemID: "show", info: source())
        XCTAssertEqual(route.mode, .remux)
        XCTAssertEqual(route.subtitleStreamIndex, 7)
        XCTAssertEqual(route.subtitleDelivery, .external)
        XCTAssertNil(route.boundSubtitleStreamIndex)

        for variant in [try source(codec: "mov_text"), try source(isExternal: false),
                        try source(delivery: "Hls"), try source(extraQuery: "&SubtitleMethod=Encode"),
                        try source(extraQuery: "&SubtitleStreamIndex=8")] {
            XCTAssertThrowsError(try client.playbackRoute(for: account, itemID: "show", info: variant)) {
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

    func testTrackNumbersBelongToTheChosenSourceAndReportCanBeRestored() throws {
        let client = JellyfinClient(transport: JellyfinTransport())
        let account = try fixtureAccount()
        let info = try info("""
            {"Id":"first","SupportsDirectPlay":false},{"Id":"second","SupportsDirectPlay":true}
            """)
        let choices: [String: PlaybackTrackSelection] = [
            "first": .init(audioStreamIndex: 5, subtitleStreamIndex: 3),
            "second": .init(audioStreamIndex: 2, subtitleStreamIndex: -1)
        ]
        let route = try client.playbackRoute(for: account, itemID: "show", info: info, tracksBySource: choices)
        XCTAssertEqual(route.source.id, "second")
        XCTAssertEqual(route.audioStreamIndex, 2)
        XCTAssertEqual(route.subtitleStreamIndex, -1)
        let report = PlaybackReport(itemId: "show", route: route, positionTicks: 20_000_000, isPaused: true,
                                    actualTracks: nil, failed: false, canSeek: false)
        let data = try JSONEncoder().encode(report)
        let restored = try JSONDecoder().decode(PlaybackReport.self, from: data)
        XCTAssertEqual(restored.positionTicks, 20_000_000)
        XCTAssertFalse(restored.canSeek)
        XCTAssertEqual(restored.mediaSourceId, "second")
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("fixture-secret"))
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("media.example"))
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

    func testForeignCredentialDetectionAllowsUnrelatedSignedParameters() throws {
        let client = JellyfinClient(transport: JellyfinTransport())
        let authorization = client.playbackAuthorization(for: try fixtureAccount())
        for candidate in [
            "https://cdn.example/media?ApiKey=opaque-cdn-signature&token=new-token",
            "https://cdn.example/media?payload=fixture%2Dother&redirect=%25ff",
        ] {
            XCTAssertFalse(authorization.containsCredential(in: try XCTUnwrap(URL(string: candidate))))
        }
        for candidate in [
            "https://cdn.example/fixture-secret/segment.m4s",
            "https://cdn.example/media?credential=%66ixture-secre%74",
            "https://cdn.example/media?signature=%FF&redirect=fixture%252Dsecret",
        ] {
            XCTAssertTrue(authorization.containsCredential(in: try XCTUnwrap(URL(string: candidate))))
        }
    }

    func testReleaseOrderingAndAssetValidation() throws {
        let repository = "Owner/app"
        let installed = try XCTUnwrap(AppVersion(marketing: "0.2.0", build: "12"))
        func release(_ tag: String, asset: String, digest: String = "AB") -> AppRelease? {
            AppRelease(githubJSON: Data("""
                {"tag_name":"\(tag)","body":"notes","html_url":"https://github.com/Owner/app/releases/tag/\(tag)",
                 "assets":[{"name":"app.ipa","browser_download_url":"\(asset)","size":10,"digest":"sha256:\(digest)"}]}
                """.utf8), repository: repository)
        }
        let own = "https://github.com/Owner/app/releases/download/v/app.ipa"

        XCTAssertGreaterThan(try XCTUnwrap(release("v0.10-b1", asset: own)).version, installed)
        XCTAssertGreaterThan(try XCTUnwrap(release("v0.2-b13", asset: own)).version, installed)
        XCTAssertEqual(try XCTUnwrap(release("v0.2-b12", asset: own)).version, installed)
        XCTAssertEqual(release("v0.3.0-b14", asset: own)?.package?.sha256, "ab")
        XCTAssertNil(release("v0.3.0-b14", asset: own)?.verifiablePackage)
        XCTAssertNil(release("v0.3.0-b14", asset: own, digest: String(repeating: "g", count: 64))?.verifiablePackage)
        let digest = String(repeating: "AB", count: 32)
        XCTAssertEqual(release("v0.3.0-b14", asset: own, digest: digest)?.verifiablePackage?.sha256, digest.lowercased())
        XCTAssertNil(release("v0.3.0-b14", asset: "https://example.com/app.ipa")?.package)
        XCTAssertNil(release("v0.3.0-b14",
                             asset: "https://github.com/Owner/app/releases/../../other/releases/download/v/app.ipa")?.package)
        XCTAssertNil(release("v0.3/..-b14", asset: own))
        XCTAssertNil(release("nightly", asset: own))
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
