import Foundation
import XCTest
import ViewArcPlaybackCore

final class HLSPlaylistTests: XCTestCase {
    private let base = URL(string: "https://private.example/jellyfin/videos/root/master.m3u8")!

    func testRewritesRelativeSegmentsAndAllStandardURIAttributesWithCRLF() throws {
        let playlist = [
            "#EXTM3U",
            #"#EXT-X-MEDIA:TYPE=AUDIO,URI="audio/index.m3u8",NAME="stereo""#,
            #"#EXT-X-MAP:URI="video.init.mp4""#,
            "#EXT-X-STREAM-INF:BANDWIDTH=10000",
            "main.m3u8?runtime=1",
            "#EXTINF:3,",
            "parts/0001.ts"
        ].joined(separator: "\r\n")
        var upstream: [URL] = []
        let local = try HLSPlaylist.rewrite(Data(playlist.utf8), relativeTo: base) { url in
            upstream.append(url)
            return URL(string: "http://127.0.0.1:45123/opaque/\(upstream.count)")!
        }
        XCTAssertEqual(upstream.map(\.lastPathComponent), ["index.m3u8", "video.init.mp4", "main.m3u8", "0001.ts"])
        XCTAssertEqual(upstream[2].query, "runtime=1")
        let text = try XCTUnwrap(String(data: local, encoding: .utf8))
        XCTAssertTrue(text.contains(#"URI="http://127.0.0.1:45123/opaque/1""#))
        XCTAssertFalse(text.contains("private.example"))
    }

    func testPropagatesRejectionForExternalKeyOrUnsupportedSteering() {
        let externalKey = "#EXTM3U\n" + #"#EXT-X-KEY:METHOD=AES-128,URI="//other.example/key""#
        XCTAssertThrowsError(try HLSPlaylist.rewrite(Data(externalKey.utf8), relativeTo: base) { url in
            guard url.host == self.base.host else { throw URLError(.redirectToNonExistentLocation) }
            return url
        })
        let steering = "#EXTM3U\n" + #"#EXT-X-CONTENT-STEERING:SERVER-URI="pathway.json""#
        XCTAssertThrowsError(try HLSPlaylist.rewrite(Data(steering.utf8), relativeTo: base) { $0 })
    }

    func testCopyOnlyRemuxDiscardsJellyfinSDRFallbackVariants() throws {
        let playlist = """
        #EXTM3U
        #EXT-X-STREAM-INF:BANDWIDTH=50000000,VIDEO-RANGE=PQ
        main.m3u8?VideoCodec=copy&AllowVideoStreamCopy=true
        #EXT-X-STREAM-INF:BANDWIDTH=50000000,VIDEO-RANGE=SDR
        main.m3u8?VideoCodec=h264&AllowVideoStreamCopy=false
        """
        let body = try HLSPlaylist.rewrite(Data(playlist.utf8), relativeTo: base,
                                           allowVariant: HLSPlaylist.preservesStreamCopy) { $0 }
        let text = try XCTUnwrap(String(data: body, encoding: .utf8))
        XCTAssertTrue(text.contains("VIDEO-RANGE=PQ"))
        XCTAssertFalse(text.contains("VIDEO-RANGE=SDR"))
        XCTAssertFalse(text.contains("VideoCodec=h264"))
    }
}
