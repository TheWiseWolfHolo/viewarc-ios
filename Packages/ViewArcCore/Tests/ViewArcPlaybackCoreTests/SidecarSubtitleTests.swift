import Foundation
import XCTest
import ViewArcPlaybackCore

final class SidecarSubtitleTests: XCTestCase {
    func testSRTOverlappingCuesAtSeekAndDelay() throws {
        let data = Data("""
        1
        00:00:01,000 --> 00:00:08,000
        <i>长台词</i>
        第二行

        2
        00:00:03,500 --> 00:00:04,000
        短台词
        """.utf8)
        let document = try SidecarSubtitleDocument(data: data, format: .srt)
        XCTAssertEqual(document.activeCues(at: 3.5).map(\.text), ["长台词\n第二行", "短台词"])
        XCTAssertTrue(document.activeCues(at: 4).first?.italic == true)
        XCTAssertTrue(document.activeCues(at: 1, delay: 0.1).isEmpty)
        XCTAssertEqual(document.activeCues(at: 3.3, delay: -0.3).count, 2)
        XCTAssertTrue(document.activeCues(at: 8).isEmpty)
    }

    func testWebVTTIgnoresNotesAndPositionSettings() throws {
        let data = Data("""
        WEBVTT

        NOTE
        00:01.000 --> 00:02.000
        Not a caption

        letter
        00:01.000 --> 00:02.500 align:center position:50%
        <i>Hello</i> &amp; goodbye
        """.utf8)
        let document = try SidecarSubtitleDocument(data: data, format: .vtt)
        XCTAssertEqual(document.activeCues(at: 2).map(\.text), ["Hello & goodbye"])
        XCTAssertTrue(document.cues[0].italic)
    }

    func testASSUsesDeclaredFormatAndPreservesTextCommas() throws {
        let data = Data(#"""
        [Events]
        Format: Layer, Start, End, Style, Text
        Dialogue: 0,0:00:02.10,0:00:03.50,Default,{\i1}上句, 字幕\N下句
        """#.utf8)
        let document = try SidecarSubtitleDocument(data: data, format: .ass)
        XCTAssertEqual(document.activeCues(at: 2.1).map(\.text), ["上句, 字幕\n下句"])
        XCTAssertTrue(document.cues[0].italic)
    }

    func testAutomaticEncodingReadsUTF16WithBOM() throws {
        let source = "1\n00:00:01,000 --> 00:00:02,000\n你好"
        let data = try XCTUnwrap(source.data(using: .utf16))
        let document = try SidecarSubtitleDocument(data: data, format: .srt)
        XCTAssertEqual(document.cues[0].text, "你好")
    }

    func testWithExplicitChineseLegacyEncodings() throws {
        let header = Data("1\n00:00:01,000 --> 00:00:02,000\n".utf8)
        let fixtures: [(SidecarSubtitleEncoding, [UInt8])] = [
            (.gb18030, [0xC4, 0xE3, 0xBA, 0xC3]),
            (.big5, [0xA7, 0x41, 0xA6, 0x6E]),
        ]
        for (encoding, payload) in fixtures {
            let document = try SidecarSubtitleDocument(data: header + Data(payload), format: .srt, encoding: encoding)
            XCTAssertEqual(document.cues[0].text, "你好", encoding.displayName)
        }
    }
}
