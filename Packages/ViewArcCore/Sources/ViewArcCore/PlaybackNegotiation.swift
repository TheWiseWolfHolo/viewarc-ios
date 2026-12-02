import Foundation

extension JellyfinClient {
    public func playbackInfo(for account: JellyfinAccount, itemID: String, sourceID: String? = nil,
                             audioStreamIndex: Int? = nil, subtitleStreamIndex: Int? = nil,
                             enableDirectPlay: Bool = true, enableDirectStream: Bool = true,
                             startPositionTicks: Int64? = nil) async throws -> PlaybackInfo {
        let fields = PlaybackInfoRequest(userId: account.profile.userID, mediaSourceId: sourceID,
                                         audioStreamIndex: audioStreamIndex, subtitleStreamIndex: subtitleStreamIndex,
                                         enableDirectPlay: enableDirectPlay, enableDirectStream: enableDirectStream,
                                         startTimeTicks: startPositionTicks)
        return try await call(["Items", itemID, "PlaybackInfo"], server: account.profile.server,
                              token: account.accessToken, method: "POST", body: fields, byteLimit: 4 * 1024 * 1024)
    }

    public func playbackRoute(for account: JellyfinAccount, itemID: String, info: PlaybackInfo, sourceID: String? = nil,
                              audioStreamIndex: Int? = nil, subtitleStreamIndex: Int? = nil,
                              allowTranscode: Bool = false, excludingModes: Set<PlaybackMode> = []) throws -> PlaybackRoute {
        let candidates = info.mediaSources.filter { source in
            !source.requiresOpening && (sourceID == nil || source.id == sourceID)
        }
        let server = account.profile.server
        for mode in PlaybackMode.allCases where !excludingModes.contains(mode) {
            for source in candidates {
                let audio = audioStreamIndex ?? source.defaultAudioStreamIndex
                let subtitle = subtitleStreamIndex ?? source.defaultSubtitleStreamIndex
                let url: URL
                switch mode {
                case .directPlay:
                    guard source.supportsDirectPlay,
                          !["dvd", "bluray", "iso"].contains(source.videoType?.lowercased() ?? "") else { continue }
                    var query: [URLQueryItem] = [
                        .init(name: "Static", value: "true"), .init(name: "MediaSourceId", value: source.id),
                        .init(name: "DeviceId", value: deviceID),
                    ]
                    if let sessionID = info.playSessionID { query.append(.init(name: "PlaySessionId", value: sessionID)) }
                    let nativeContainers: Set<String> = ["mp4", "m4v", "mov"]
                    let container = source.container?.lowercased()
                    let endpoint = container.flatMap { nativeContainers.contains($0) ? "stream.\($0)" : nil } ?? "stream"
                    url = try server.apiURL(["Videos", itemID, endpoint], query: query)
                case .remux:
                    guard let offered = source.transcodingURL,
                          source.supportsTranscoding || source.supportsDirectStream,
                          Self.canCopy(source, audioStreamIndex: audio, subtitleStreamIndex: subtitle) else { continue }
                    let negotiated = try Self.hlsURL(offered, server: server, itemID: itemID)
                    guard let remux = Self.copyOnlyURL(negotiated) else { continue }
                    url = remux
                case .transcode:
                    guard source.supportsTranscoding, let offered = source.transcodingURL else { continue }
                    guard allowTranscode else { throw JellyfinError.transcodingRequired }
                    url = try Self.hlsURL(offered, server: server, itemID: itemID)
                }
                return PlaybackRoute(url: url, mode: mode, source: source, playSessionID: info.playSessionID,
                                     audioStreamIndex: audio, subtitleStreamIndex: subtitle)
            }
        }
        if !allowTranscode && candidates.contains(where: \.supportsTranscoding) {
            throw JellyfinError.transcodingRequired
        }
        if info.errorCode == "NotAllowed" { throw JellyfinError.forbidden }
        throw JellyfinError.unsupportedMedia
    }

    public func reportPlayback(for account: JellyfinAccount, itemID: String, route: PlaybackRoute,
                               event: PlaybackEvent, positionTicks: Int64, isPaused: Bool,
                               failed: Bool = false) async throws {
        let path: [String]
        switch event {
        case .start: path = ["Sessions", "Playing"]
        case .progress: path = ["Sessions", "Playing", "Progress"]
        case .stop: path = ["Sessions", "Playing", "Stopped"]
        }
        let body = PlaybackReport(itemId: itemID, mediaSourceId: route.source.id, playSessionId: route.playSessionID,
                                  positionTicks: max(positionTicks, 0), isPaused: isPaused, canSeek: true,
                                  playMethod: route.mode.rawValue, audioStreamIndex: route.audioStreamIndex,
                                  subtitleStreamIndex: route.subtitleStreamIndex, failed: failed)
        try await perform(path, server: account.profile.server, token: account.accessToken, method: "POST", body: body)
    }

    private static func canCopy(_ source: MediaSourceInfo, audioStreamIndex: Int?, subtitleStreamIndex: Int?) -> Bool {
        guard !source.isRemote, let video = source.videoStream?.codec?.lowercased(),
              ["h264", "hevc"].contains(video) else { return false }
        if let index = subtitleStreamIndex, index >= 0 {
            // Subtitle burn-in requires a video encode. This route leaves subtitle handling to the player.
            return false
        }
        if source.audioStreams.isEmpty { return true }
        let audioIndex = audioStreamIndex.flatMap { $0 >= 0 ? $0 : nil }
        let chosenAudio = audioIndex.flatMap { index in source.audioStreams.first { $0.index == index } }
            ?? source.audioStreams.first(where: \.isDefault) ?? source.audioStreams.first
        guard let audio = chosenAudio, !audio.isExternal, let codec = audio.codec?.lowercased() else {
            return false
        }
        return ["aac", "ac3", "eac3", "alac"].contains(codec)
    }

    private static func hlsURL(_ supplied: String, server: ServerAddress, itemID: String) throws -> URL {
        let resolved = try server.playbackURL(supplied)
        let expected = try server.apiURL(["Videos", itemID, "master.m3u8"])
        guard resolved.path.caseInsensitiveCompare(expected.path) == .orderedSame else { throw JellyfinError.invalidMediaRoute }
        return resolved
    }

    private static func copyOnlyURL(_ supplied: URL) -> URL? {
        guard var url = URLComponents(url: supplied, resolvingAgainstBaseURL: false) else { return nil }
        let query = url.queryItems ?? []
        let forbiddenReasons = ["bitrate", "directplayerror", "videoprofile", "videolevel", "videobitdepth", "videorangenot"]
        for field in query {
            let name = field.name.lowercased()
            let value = field.value?.lowercased() ?? ""
            if ["allowvideostreamcopy", "allowaudiostreamcopy"].contains(name), value == "false" { return nil }
            if name == "transcodereasons", forbiddenReasons.contains(where: value.contains) { return nil }
        }
        let replaced: Set<String> = ["videocodec", "audiocodec", "allowvideostreamcopy", "allowaudiostreamcopy"]
        url.queryItems = query.filter { !replaced.contains($0.name.lowercased()) } + [
            .init(name: "VideoCodec", value: "copy"), .init(name: "AudioCodec", value: "copy"),
            .init(name: "AllowVideoStreamCopy", value: "true"), .init(name: "AllowAudioStreamCopy", value: "true"),
        ]
        return url.url
    }
}

private struct PlaybackInfoRequest: Encodable {
    let userId: String
    let mediaSourceId: String?
    let audioStreamIndex: Int?
    let subtitleStreamIndex: Int?
    let enableDirectPlay: Bool
    let enableDirectStream: Bool
    let startTimeTicks: Int64?
    let enableTranscoding = true
    let autoOpenLiveStream = false
    let deviceProfile = ApplePlaybackProfile()

    enum CodingKeys: String, CodingKey {
        case userId = "UserId", mediaSourceId = "MediaSourceId", audioStreamIndex = "AudioStreamIndex"
        case subtitleStreamIndex = "SubtitleStreamIndex", enableDirectPlay = "EnableDirectPlay"
        case enableDirectStream = "EnableDirectStream", enableTranscoding = "EnableTranscoding"
        case autoOpenLiveStream = "AutoOpenLiveStream", deviceProfile = "DeviceProfile", startTimeTicks = "StartTimeTicks"
    }
}

private struct ApplePlaybackProfile: Encodable {
    let name = "ViewArc AVFoundation"
    let maxStreamingBitrate = 240_000_000
    let maxStaticBitrate = 240_000_000
    let directPlayProfiles = [
        DirectPlayProfile(container: "mp4,m4v,mov", type: "Video", videoCodec: "h264,hevc",
                          audioCodec: "aac,ac3,eac3,alac,mp3,pcm_s16le,pcm_s24le"),
    ]
    let transcodingProfiles = [TranscodingProfile()]
    let subtitleProfiles = [SubtitleProfile(format: "mov_text", method: "Embed"),
                            SubtitleProfile(format: "webvtt", method: "Hls")]

    enum CodingKeys: String, CodingKey {
        case name = "Name", maxStreamingBitrate = "MaxStreamingBitrate", maxStaticBitrate = "MaxStaticBitrate"
        case directPlayProfiles = "DirectPlayProfiles", transcodingProfiles = "TranscodingProfiles"
        case subtitleProfiles = "SubtitleProfiles"
    }
}

private struct DirectPlayProfile: Encodable {
    let container: String
    let type: String
    let videoCodec: String
    let audioCodec: String

    enum CodingKeys: String, CodingKey {
        case container = "Container", type = "Type", videoCodec = "VideoCodec", audioCodec = "AudioCodec"
    }
}

private struct TranscodingProfile: Encodable {
    let container = "mp4"
    let protocolName = "hls"
    let type = "Video"
    let context = "Streaming"
    let videoCodec = "h264,hevc"
    let audioCodec = "aac,ac3,eac3"
    let minSegments = 1

    enum CodingKeys: String, CodingKey {
        case container = "Container", protocolName = "Protocol", type = "Type", context = "Context"
        case videoCodec = "VideoCodec", audioCodec = "AudioCodec", minSegments = "MinSegments"
    }
}

private struct SubtitleProfile: Encodable {
    let format: String
    let method: String

    enum CodingKeys: String, CodingKey { case format = "Format", method = "Method" }
}

private struct PlaybackReport: Encodable {
    let itemId: String
    let mediaSourceId: String
    let playSessionId: String?
    let positionTicks: Int64
    let isPaused: Bool
    let canSeek: Bool
    let playMethod: String
    let audioStreamIndex: Int?
    let subtitleStreamIndex: Int?
    let failed: Bool

    enum CodingKeys: String, CodingKey {
        case itemId = "ItemId", mediaSourceId = "MediaSourceId", playSessionId = "PlaySessionId"
        case positionTicks = "PositionTicks", isPaused = "IsPaused", canSeek = "CanSeek", playMethod = "PlayMethod"
        case audioStreamIndex = "AudioStreamIndex", subtitleStreamIndex = "SubtitleStreamIndex", failed = "Failed"
    }
}
