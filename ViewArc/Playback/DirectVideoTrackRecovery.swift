import AVFoundation
import CoreMedia

@MainActor
enum DirectVideoTrackRecovery {
    static func enableSingleMissingVideo(in item: AVPlayerItem, trackID: CMPersistentTrackID,
                                         isDecodable: Bool?) -> Bool {
        let videoTracks = item.tracks.filter { $0.assetTrack?.mediaType == .video }
        guard isDecodable == true, videoTracks.count == 1, let track = videoTracks.first,
              !track.isEnabled, track.assetTrack?.trackID == trackID else { return false }
        track.isEnabled = true
        return track.isEnabled
    }
}
