import AVFoundation
import Foundation
import ViewArcCore

@MainActor
protocol PlaybackEngine: AnyObject {
    func setPaused(_ paused: Bool)
    func setRate(_ rate: Float)
    func setVideoEnabled(_ enabled: Bool)
}

extension PlaybackEngine {
    func setVideoEnabled(_ enabled: Bool) {}

    func resume(at rate: Float) {
        setRate(rate)
        setPaused(false)
    }
}

@MainActor
final class AVPlaybackEngine: PlaybackEngine {
    let player = AVPlayer()

    init() {
        player.allowsExternalPlayback = false
        player.automaticallyWaitsToMinimizeStalling = true
    }

    func setPaused(_ paused: Bool) {
        if paused { player.pause() } else { player.play() }
    }

    func setRate(_ rate: Float) {
        player.defaultRate = rate
        if player.timeControlStatus != .paused { player.rate = rate }
    }
}

extension MPVPlayback: PlaybackEngine {
    func setVideoEnabled(_ enabled: Bool) { setAudioOnly(!enabled) }
}

enum PlaybackEngineSuspension: Equatable {
    case pause, audioOnly, keepPictureInPicture

    init(backgroundAudio: Bool, pictureInPicture: Bool) {
        if pictureInPicture { self = .keepPictureInPicture }
        else { self = backgroundAudio ? .audioOnly : .pause }
    }

    @MainActor
    func apply(to engine: any PlaybackEngine) {
        switch self {
        case .pause: engine.setPaused(true)
        case .audioOnly: engine.setVideoEnabled(false)
        case .keepPictureInPicture: break
        }
    }
}

enum PlaybackEngineSelection {
    enum Engine: Equatable { case avPlayer, directMetal, mpv }

    static func engine(for route: PlaybackRoute, settings: VRSettings, subtitles: SubtitlePreferences,
                       tracks: PlaybackTrackSelection? = nil) -> Engine {
        guard route.mode == .directPlay else { return .avPlayer }
        let source = route.source
        let local = route.url.isFileURL
        let audioIndex = tracks?.audioStreamIndex ?? route.audioStreamIndex ?? source.defaultAudioStreamIndex
        let audio = source.audioStreams.first(where: { $0.index == audioIndex }) ?? source.audioStreams.first
        let subtitleIndex = tracks?.subtitleStreamIndex ?? route.subtitleStreamIndex ?? source.defaultSubtitleStreamIndex
        let subtitle = source.subtitleStreams.first(where: { $0.index == subtitleIndex })
        if let subtitle, !subtitle.isTextSubtitleStream || subtitles.usesNativePresentation(codec: subtitle.codec, headset: settings.display == .headset) {
            return .mpv
        }
        if let video = source.videoStream,
           !local || video.codec?.lowercased() != "hevc" || video.codecTag?.lowercased() == "hvc1",
           supportsNativeDirect(container: source.container, videoCodec: video.codec, videoTag: video.codecTag,
                               audioCodec: audio.map { $0.codec ?? "" }, requiresSubtitleRendering: false,
                               projectionEnabled: settings.requiresProjection) { return .avPlayer }
        if local { return settings.requiresProjection ? .directMetal : .mpv }
        return source.videoStream == nil && !settings.requiresProjection ? .mpv : .directMetal
    }

    static func supportsNativeDirect(container: String?, videoCodec: String?, videoTag: String?, audioCodec: String?,
                                     requiresSubtitleRendering: Bool, projectionEnabled: Bool) -> Bool {
        let containers = container?.lowercased().split(separator: ",") ?? []
        guard !projectionEnabled, !requiresSubtitleRendering,
              containers.contains(where: { $0 == "mp4" || $0 == "mov" || $0 == "m4v" }),
              let videoCodec = videoCodec?.lowercased(),
              videoCodec == "h264" || (videoCodec == "hevc" && videoTag?.lowercased() != "hev1") else { return false }
        return audioCodec.map { ["aac", "ac3", "eac3", "alac", "mp3"].contains($0.lowercased()) } ?? true
    }

    static func canSwitchToMPV(permitted: Bool, usingMPV: Bool, switchedBefore: Bool, hasVideo: Bool,
                               relayHadIssue: Bool, localURLAvailable: Bool) -> Bool {
        permitted && !usingMPV && !switchedBefore && hasVideo && !relayHadIssue && localURLAvailable
    }
}
