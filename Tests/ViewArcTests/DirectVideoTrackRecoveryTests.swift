import AudioToolbox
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
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mov")
        defer { try? FileManager.default.removeItem(at: url) }
        try await writeFixture(to: url)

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
    func testMPVOutputsVisiblePixelsFromOriginalAsset() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mov")
        defer { try? FileManager.default.removeItem(at: url) }
        try await writeFixture(to: url)

        let playback = try MPVPlayback(localURL: url, resume: 0, rate: 1)
        defer { playback.close() }
        var restoredFrame: CVPixelBuffer?
        var snapshot = MPVPlayback.Snapshot()
        try await waitUntil {
            snapshot = playback.sample()
            restoredFrame = playback.takeFrame()
            return snapshot.errorCode != nil || restoredFrame != nil
        }
        XCTAssertNil(snapshot.errorCode)
        XCTAssertTrue(snapshot.loaded)
        XCTAssertEqual(snapshot.videoTrackCount, 1)
        XCTAssertTrue(snapshot.tracks.contains { $0.type == "audio" })
        let frame = try XCTUnwrap(restoredFrame)
        XCTAssertEqual(CVPixelBufferGetWidth(frame), dimension)
        XCTAssertEqual(CVPixelBufferGetHeight(frame), dimension)
        XCTAssertEqual(CVPixelBufferGetPixelFormatType(frame), kCVPixelFormatType_32BGRA)
        XCTAssertEqual(CVPixelBufferLockBaseAddress(frame, .readOnly), kCVReturnSuccess)
        defer { CVPixelBufferUnlockBaseAddress(frame, .readOnly) }
        let bytes = try XCTUnwrap(CVPixelBufferGetBaseAddress(frame)).assumingMemoryBound(to: UInt8.self)
        let center = (dimension / 2) * CVPixelBufferGetBytesPerRow(frame) + (dimension / 2) * 4
        XCTAssertGreaterThan(bytes[center], 70)
        XCTAssertGreaterThan(bytes[center + 1], 70)
        XCTAssertGreaterThan(bytes[center + 2], 70)
    }

    @MainActor
    private func writeFixture(to url: URL) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let settings: [String: Any] = [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: dimension, AVVideoHeightKey: dimension]
        guard writer.canApply(outputSettings: settings, forMediaType: .video) else {
            throw XCTSkip("The test destination cannot author the H.264 fixture")
        }
        let video = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        video.marksOutputTrackAsEnabled = false
        let attributes: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: NSNumber(value: kCVPixelFormatType_32BGRA),
            kCVPixelBufferWidthKey as String: dimension,
            kCVPixelBufferHeightKey as String: dimension,
        ]
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: video, sourcePixelBufferAttributes: attributes)
        let silence = try silentAudio()
        let audio = AVAssetWriterInput(mediaType: .audio, outputSettings: nil, sourceFormatHint: CMSampleBufferGetFormatDescription(silence))
        writer.add(video)
        writer.add(audio)
        guard writer.startWriting() else { throw writer.error ?? FixtureError.couldNotWrite }
        defer { if writer.status == .writing { writer.cancelWriting() } }
        writer.startSession(atSourceTime: .zero)

        try await waitUntil { audio.isReadyForMoreMediaData || writer.status == .failed }
        guard audio.append(silence) else { throw writer.error ?? FixtureError.couldNotWrite }
        audio.markAsFinished()
        let pool = try XCTUnwrap(adaptor.pixelBufferPool)
        for index in 0..<12 {
            try await waitUntil { video.isReadyForMoreMediaData || writer.status == .failed }
            var buffer: CVPixelBuffer?
            XCTAssertEqual(CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer), kCVReturnSuccess)
            let image = try XCTUnwrap(buffer)
            XCTAssertEqual(CVPixelBufferLockBaseAddress(image, []), kCVReturnSuccess)
            if let address = CVPixelBufferGetBaseAddress(image) {
                _ = address.initializeMemory(as: UInt8.self, repeating: 150, count: CVPixelBufferGetBytesPerRow(image) * dimension)
            }
            CVPixelBufferUnlockBaseAddress(image, [])
            let timestamp = CMTime(value: CMTimeValue(index), timescale: 12)
            guard adaptor.append(image, withPresentationTime: timestamp) else { throw writer.error ?? FixtureError.couldNotWrite }
        }
        video.markAsFinished()
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? FixtureError.couldNotWrite }
    }

    private func silentAudio() throws -> CMSampleBuffer {
        let frames = 48_000
        let byteCount = frames * 2
        var asbd = AudioStreamBasicDescription(mSampleRate: Double(frames), mFormatID: kAudioFormatLinearPCM,
                                               mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
                                               mBytesPerPacket: 2, mFramesPerPacket: 1, mBytesPerFrame: 2,
                                               mChannelsPerFrame: 1, mBitsPerChannel: 16, mReserved: 0)
        var format: CMAudioFormatDescription?
        XCTAssertEqual(CMAudioFormatDescriptionCreate(allocator: nil, asbd: &asbd, layoutSize: 0, layout: nil,
                                                       magicCookieSize: 0, magicCookie: nil, extensions: nil,
                                                       formatDescriptionOut: &format), noErr)
        var bytes: CMBlockBuffer?
        XCTAssertEqual(CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: byteCount,
                                                           blockAllocator: nil, customBlockSource: nil, offsetToData: 0,
                                                           dataLength: byteCount, flags: kCMBlockBufferAssureMemoryNowFlag,
                                                           blockBufferOut: &bytes), noErr)
        let data = try XCTUnwrap(bytes)
        XCTAssertEqual(CMBlockBufferFillDataBytes(with: 0, blockBuffer: data, offsetIntoDestination: 0, dataLength: byteCount), noErr)
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: CMTimeScale(frames)), presentationTimeStamp: .zero,
                                        decodeTimeStamp: .invalid)
        var size = 2
        var buffer: CMSampleBuffer?
        XCTAssertEqual(CMSampleBufferCreateReady(allocator: nil, dataBuffer: data, formatDescription: try XCTUnwrap(format),
                                                  sampleCount: frames, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                                                  sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &buffer), noErr)
        return try XCTUnwrap(buffer)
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

    private enum FixtureError: Error { case couldNotWrite, timedOut }
}
