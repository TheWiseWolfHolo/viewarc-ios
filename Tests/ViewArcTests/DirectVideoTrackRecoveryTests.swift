import AVFoundation
import CoreMedia
import CoreVideo
import QuartzCore
import XCTest
@testable import ViewArc

final class DirectVideoTrackRecoveryTests: XCTestCase {
    private let dimension = 64

    @MainActor
    func testDisabledLocalVideoCanBeEnabledAndDecodedWithoutNetwork() async throws {
        // 一秒的 64×64 H.264（12 帧）和单声道静音 PCM，仅视频轨的 tkhd 启用位为 0。
        // 样片只打进测试包，避免冷启动时临时编码与清理文件的时序影响播放验证。
        let bundle = Bundle(for: DirectVideoTrackRecoveryTests.self)
        let url = try XCTUnwrap(bundle.url(forResource: "DisabledVideo", withExtension: "mov"))
        let asset = AVURLAsset(url: url)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        XCTAssertEqual(tracks.count, 1)
        let assetTrack = try XCTUnwrap(tracks.first)
        let (containerEnabled, decodable) = try await assetTrack.load(.isEnabled, .isDecodable)
        XCTAssertFalse(containerEnabled, "The fixture must have its video track disabled in the file")
        XCTAssertTrue(decodable)

        let item = AVPlayerItem(asset: asset, automaticallyLoadedAssetKeys: [.tracks])
        let output = AVPlayerItemVideoOutput(pixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: NSNumber(value: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange),
        ])
        // This host test uses a pixel consumer and stays independent of any visible window or Metal device.
        output.suppressesPlayerRendering = true
        item.add(output)
        let player = AVPlayer(playerItem: item)
        player.isMuted = true
        defer { player.pause(); player.replaceCurrentItem(with: nil) }

        try await waitUntil {
            item.status == .failed || (item.status == .readyToPlay && item.tracks.contains { $0.assetTrack?.trackID == assetTrack.trackID })
        }
        XCTAssertEqual(item.status, .readyToPlay, "The silent audio track keeps the fixture playable")
        let itemTrack = try XCTUnwrap(item.tracks.first { $0.assetTrack?.trackID == assetTrack.trackID })
        XCTAssertFalse(itemTrack.isEnabled)
        XCTAssertFalse(DirectVideoTrackRecovery.enableSingleMissingVideo(in: item, trackID: assetTrack.trackID, isDecodable: nil))
        XCTAssertFalse(DirectVideoTrackRecovery.enableSingleMissingVideo(in: item, trackID: kCMPersistentTrackID_Invalid, isDecodable: true))
        XCTAssertTrue(DirectVideoTrackRecovery.enableSingleMissingVideo(in: item, trackID: assetTrack.trackID, isDecodable: decodable))
        XCTAssertTrue(itemTrack.isEnabled)
        XCTAssertFalse(DirectVideoTrackRecovery.enableSingleMissingVideo(in: item, trackID: assetTrack.trackID, isDecodable: decodable))

        _ = await player.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero)
        player.play()
        var frame: CVPixelBuffer?
        try await waitUntil {
            let desired = output.itemTime(forHostTime: CACurrentMediaTime() + 1.0 / 60)
            if desired.isNumeric { frame = output.copyPixelBuffer(forItemTime: desired, itemTimeForDisplay: nil) }
            if frame == nil {
                let current = player.currentTime()
                if current.isNumeric { frame = output.copyPixelBuffer(forItemTime: current, itemTimeForDisplay: nil) }
            }
            return frame != nil
        }
        let decoded = try XCTUnwrap(frame)
        XCTAssertEqual(CVPixelBufferGetWidth(decoded), dimension)
        XCTAssertEqual(CVPixelBufferGetHeight(decoded), dimension)
    }

    @MainActor
    private func waitUntil(_ condition: () -> Bool) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(5))
        while !condition() {
            guard clock.now < deadline else { throw FixtureError.timedOut }
            try await Task.sleep(for: .milliseconds(15))
        }
    }

    private enum FixtureError: Error { case timedOut }
}
