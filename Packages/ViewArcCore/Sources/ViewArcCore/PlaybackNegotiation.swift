import Foundation

extension JellyfinClient {
    public func playbackInfo(for account: JellyfinAccount, itemID: String, sourceID: String? = nil,
                             audioStreamIndex: Int? = nil, subtitleStreamIndex: Int? = nil,
                             enableDirectPlay: Bool = true, enableDirectStream: Bool = true,
                             startPositionTicks: Int64? = nil, forceCompatibility: Bool = false) async throws -> PlaybackInfo {
        let policy: TranscodingPolicy?
        if forceCompatibility {
            // Jellyfin may force copy even when the route forbids it if the user cannot transcode.
            let currentUser: PlaybackUser = try await call(["Users", "Me"], server: account.profile.server,
                                                          token: account.accessToken, byteLimit: 256 * 1024,
                                                          distinguishAuthorization: false)
            guard currentUser.policy.video else { throw JellyfinError.transcodingNotAllowed }
            policy = currentUser.policy
        } else {
            policy = nil
        }
        let fields = PlaybackInfoRequest(userId: account.profile.userID, mediaSourceId: sourceID,
                                         audioStreamIndex: audioStreamIndex, subtitleStreamIndex: subtitleStreamIndex,
                                         enableDirectPlay: enableDirectPlay, enableDirectStream: enableDirectStream,
                                         startTimeTicks: startPositionTicks, forceCompatibility: forceCompatibility)
        let info: PlaybackInfo = try await call(["Items", itemID, "PlaybackInfo"], server: account.profile.server,
                                                token: account.accessToken, method: "POST", body: fields,
                                                expectedUserID: account.profile.userID, byteLimit: 4 * 1024 * 1024)
        if policy?.audio == false, info.mediaSources.contains(where: { !$0.audioStreams.isEmpty }) {
            throw JellyfinError.transcodingNotAllowed
        }
        return info
    }

    public func playbackRoute(for account: JellyfinAccount, itemID: String, info: PlaybackInfo, sourceID: String? = nil,
                              audioStreamIndex: Int? = nil, subtitleStreamIndex: Int? = nil,
                              allowTranscode: Bool = false, excludingModes: Set<PlaybackMode> = [],
                              tracksBySource: [String: PlaybackTrackSelection] = [:]) throws -> PlaybackRoute {
        let candidates = info.mediaSources.filter { source in
            !source.requiresOpening && (sourceID == nil || source.id == sourceID)
        }
        let server = account.profile.server
        for mode in PlaybackMode.allCases where !excludingModes.contains(mode) {
            for source in candidates {
                let tracks = tracksBySource[source.id]
                let audio = tracks?.audioStreamIndex ?? audioStreamIndex ?? source.defaultAudioStreamIndex
                let subtitle = tracks?.subtitleStreamIndex ?? subtitleStreamIndex ?? source.defaultSubtitleStreamIndex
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
                    let container = source.container?.lowercased().split(separator: ",")
                        .map { $0.trimmingCharacters(in: .whitespaces) }.first(where: nativeContainers.contains)
                    let endpoint = container.map { "stream.\($0)" } ?? "stream"
                    url = try server.apiURL(["Videos", itemID, endpoint], query: query)
                case .remux:
                    guard let offered = source.transcodingURL,
                          source.supportsTranscoding || source.supportsDirectStream else { continue }
                    let negotiated = try Self.hlsURL(offered, server: server, itemID: itemID)
                    guard let remux = Self.copyOnlyURL(negotiated, source: source,
                                                       audioStreamIndex: audio,
                                                       subtitleStreamIndex: subtitle) else { continue }
                    url = remux
                case .transcode:
                    guard source.supportsTranscoding, let offered = source.transcodingURL else { continue }
                    guard allowTranscode else { throw JellyfinError.transcodingRequired }
                    let negotiated = try Self.hlsURL(offered, server: server, itemID: itemID)
                    url = try Self.compatibilityURL(negotiated, subtitlesOff: subtitle == -1)
                }
                guard mode == .directPlay || !playbackAuthorization(for: account).containsCredential(in: url) else {
                    throw JellyfinError.invalidMediaRoute
                }
                let urlFields = mode == .directPlay ? nil : HLSQuery(url: url)
                let boundSubtitle = urlFields?.index("SubtitleStreamIndex")
                let delivery: PlaybackSubtitleDelivery? = if subtitle == -1 || boundSubtitle == -1 {
                    .dropped
                } else if let method = urlFields?.value("SubtitleMethod") {
                    PlaybackSubtitleDelivery(method)
                } else {
                    source.subtitleStreams.first { $0.index == subtitle }?.delivery
                }
                return PlaybackRoute(url: url, mode: mode, source: source, playSessionID: info.playSessionID,
                                     audioStreamIndex: audio, subtitleStreamIndex: subtitle,
                                     subtitleDelivery: delivery, boundAudioStreamIndex: urlFields?.index("AudioStreamIndex"),
                                     boundSubtitleStreamIndex: boundSubtitle)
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
                               actualTracks: PlaybackTrackSelection? = nil,
                               failed: Bool = false) async throws {
        let body = PlaybackReport(itemId: itemID, route: route, positionTicks: positionTicks,
                                  isPaused: isPaused, actualTracks: actualTracks, failed: failed)
        try await reportPlayback(for: account, event: event, report: body)
    }

    public func reportPlayback(for account: JellyfinAccount, event: PlaybackEvent, report: PlaybackReport) async throws {
        let path: [String]
        switch event {
        case .start: path = ["Sessions", "Playing"]
        case .progress: path = ["Sessions", "Playing", "Progress"]
        case .stop: path = ["Sessions", "Playing", "Stopped"]
        }
        try await perform(path, account: account, method: "POST", body: report)
    }

    private static func canCopy(_ source: MediaSourceInfo, audioStreamIndex: Int?) -> Bool {
        guard !source.isRemote, let video = source.videoStream?.codec?.lowercased(),
              ["h264", "hevc"].contains(video) else { return false }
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
        let actualPath = resolved.pathComponents
        let expectedPath = expected.pathComponents
        let itemOffset = expectedPath.count - 2
        guard !resolved.hasDirectoryPath, actualPath.count == expectedPath.count, expectedPath.indices.allSatisfy({ offset in
            let actual = actualPath[offset]
            let intended = expectedPath[offset]
            if actual.caseInsensitiveCompare(intended) == .orderedSame { return true }
            guard offset == itemOffset, let actualID = JellyfinUUID.normalized(actual),
                  let intendedID = JellyfinUUID.normalized(intended) else { return false }
            return actualID == intendedID
        }) else { throw JellyfinError.invalidMediaRoute }
        return resolved
    }

    private static func copyOnlyURL(_ supplied: URL, source: MediaSourceInfo,
                                    audioStreamIndex: Int?, subtitleStreamIndex: Int?) -> URL? {
        guard let query = HLSQuery(url: supplied) else { return nil }
        let boundAudio = query.index("AudioStreamIndex")
        let boundSubtitle = query.index("SubtitleStreamIndex")
        if let audioStreamIndex, let boundAudio, audioStreamIndex != boundAudio { return nil }
        guard Self.canCopy(source, audioStreamIndex: boundAudio ?? audioStreamIndex) else { return nil }

        let chosenSubtitle = subtitleStreamIndex ?? boundSubtitle
        if let chosenSubtitle, chosenSubtitle >= 0 {
            guard let stream = source.subtitleStreams.first(where: { $0.index == chosenSubtitle && $0.isTextSubtitleStream })
            else { return nil }
            let urlMethod = query.value("SubtitleMethod")
            let method = urlMethod.flatMap(PlaybackSubtitleDelivery.init)
            let supportedExternal = stream.isExternal && stream.codec.map {
                ApplePlaybackProfile.externalSubtitleFormats.contains($0.lowercased())
            } == true
            let matchesBound = chosenSubtitle == boundSubtitle && (method == .hls || (method == .external && supportedExternal))
            let unboundExternal = boundSubtitle == nil && urlMethod == nil && supportedExternal && stream.delivery == .external
            guard matchesBound || unboundExternal else { return nil }
        }
        if subtitleStreamIndex == -1, let boundSubtitle, boundSubtitle >= 0 { return nil }

        let forbiddenReasons = [
            "bitrate", "directplayerror", "videoprofile", "videolevel", "videobitdepth", "videorangenot",
            "videoresolutionnotsupported", "videoframeratenotsupported", "anamorphicvideonotsupported",
            "interlacedvideonotsupported",
        ]
        for field in query.fields {
            let name = field.name.lowercased()
            let value = field.value?.lowercased() ?? ""
            if ["allowvideostreamcopy", "allowaudiostreamcopy", "enableautostreamcopy"].contains(name), value == "false" { return nil }
            if name == "alwaysburninsubtitlewhentranscoding", value == "true" { return nil }
            if name == "subtitlemethod", value == "encode", let boundSubtitle, boundSubtitle >= 0 { return nil }
            if name == "transcodereasons", forbiddenReasons.contains(where: value.contains) { return nil }
        }
        var replacements: [URLQueryItem] = [
            .init(name: "VideoCodec", value: "copy"), .init(name: "AudioCodec", value: "copy"),
            .init(name: "AllowVideoStreamCopy", value: "true"), .init(name: "AllowAudioStreamCopy", value: "true"),
        ]
        if subtitleStreamIndex == -1 { replacements += Self.disabledSubtitles }
        return query.replacing(replacements)
    }

    private static let disabledSubtitles: [URLQueryItem] = [
        .init(name: "SubtitleStreamIndex", value: "-1"),
        .init(name: "SubtitleMethod", value: "Drop"),
        .init(name: "EnableSubtitlesInManifest", value: "false"),
    ]

    private static func compatibilityURL(_ offered: URL, subtitlesOff: Bool) throws -> URL {
        guard let query = HLSQuery(url: offered) else { throw JellyfinError.invalidMediaRoute }
        var replacements: [URLQueryItem] = [
            .init(name: "VideoCodec", value: "h264"), .init(name: "AudioCodec", value: "aac"),
            .init(name: "AllowVideoStreamCopy", value: "false"), .init(name: "AllowAudioStreamCopy", value: "false"),
            .init(name: "EnableAutoStreamCopy", value: "false"),
            query.limitInteger("MaxWidth", to: CompatibilityLimits.width),
            query.limitInteger("MaxHeight", to: CompatibilityLimits.height),
            query.limitFrameRate(to: CompatibilityLimits.frameRate),
            query.limitInteger("VideoBitRate", to: CompatibilityLimits.videoBitrate),
        ]
        if subtitlesOff {
            replacements += Self.disabledSubtitles
            replacements.append(.init(name: "AlwaysBurnInSubtitleWhenTranscoding", value: "false"))
        }
        guard let url = query.replacing(replacements) else { throw JellyfinError.invalidMediaRoute }
        return url
    }
}

private struct PlaybackUser: Decodable {
    let policy: TranscodingPolicy

    enum CodingKeys: String, CodingKey { case policy = "Policy" }
}

private struct TranscodingPolicy: Decodable {
    let video: Bool
    let audio: Bool

    enum CodingKeys: String, CodingKey {
        case video = "EnableVideoPlaybackTranscoding", audio = "EnableAudioPlaybackTranscoding"
    }
}

private struct HLSQuery {
    private let components: URLComponents
    let fields: [URLQueryItem]

    init?(url: URL) {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        self.components = components
        fields = components.queryItems ?? []
    }

    func index(_ name: String) -> Int? { value(name).flatMap(Int.init) }

    func value(_ name: String) -> String? {
        fields.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }?.value
    }

    func limitInteger(_ name: String, to maximum: Int) -> URLQueryItem {
        let offered = values(name).compactMap(Int.init).filter { $0 > 0 }
        return URLQueryItem(name: name, value: String(min(offered.min() ?? maximum, maximum)))
    }

    func limitFrameRate(to maximum: Int) -> URLQueryItem {
        let name = "MaxFramerate"
        let offered = values(name).compactMap(Double.init).filter { $0.isFinite && $0 > 0 }
        let lower = offered.min().flatMap { $0 < Double(maximum) ? $0 : nil }
        return URLQueryItem(name: name, value: lower.map { String($0) } ?? String(maximum))
    }

    private func values(_ name: String) -> [String] {
        fields.filter { $0.name.caseInsensitiveCompare(name) == .orderedSame }.compactMap(\.value)
    }

    func replacing(_ replacements: [URLQueryItem]) -> URL? {
        let names = Set(replacements.map { $0.name.lowercased() })
        var result = components
        result.queryItems = fields.filter { !names.contains($0.name.lowercased()) } + replacements
        return result.url
    }
}

private enum CompatibilityLimits {
    static let width = 3_840
    static let height = 2_160
    static let frameRate = 30
    static let streamingBitrate = 20_000_000
    static let videoBitrate = streamingBitrate - 500_000
}

struct PlaybackInfoRequest: Encodable {
    let userId: String
    let mediaSourceId: String?
    let audioStreamIndex: Int?
    let subtitleStreamIndex: Int?
    let enableDirectPlay: Bool
    let enableDirectStream: Bool
    let startTimeTicks: Int64?
    let allowVideoStreamCopy: Bool
    let allowAudioStreamCopy: Bool
    let maxStreamingBitrate: Int?
    let enableTranscoding = true
    let autoOpenLiveStream = false
    private let deviceProfile: ApplePlaybackProfile

    init(userId: String, mediaSourceId: String?, audioStreamIndex: Int?, subtitleStreamIndex: Int?,
         enableDirectPlay: Bool, enableDirectStream: Bool, startTimeTicks: Int64?, forceCompatibility: Bool) {
        self.userId = userId
        self.mediaSourceId = mediaSourceId
        self.audioStreamIndex = audioStreamIndex
        self.subtitleStreamIndex = subtitleStreamIndex
        self.enableDirectPlay = enableDirectPlay && !forceCompatibility
        self.enableDirectStream = enableDirectStream && !forceCompatibility
        self.startTimeTicks = startTimeTicks
        allowVideoStreamCopy = !forceCompatibility
        allowAudioStreamCopy = !forceCompatibility
        maxStreamingBitrate = forceCompatibility ? CompatibilityLimits.streamingBitrate : nil
        deviceProfile = ApplePlaybackProfile(forceCompatibility: forceCompatibility,
                                             offersDirectPlay: enableDirectPlay && !forceCompatibility)
    }

    enum CodingKeys: String, CodingKey {
        case userId = "UserId", mediaSourceId = "MediaSourceId", audioStreamIndex = "AudioStreamIndex"
        case subtitleStreamIndex = "SubtitleStreamIndex", enableDirectPlay = "EnableDirectPlay"
        case enableDirectStream = "EnableDirectStream", enableTranscoding = "EnableTranscoding"
        case allowVideoStreamCopy = "AllowVideoStreamCopy", allowAudioStreamCopy = "AllowAudioStreamCopy"
        case maxStreamingBitrate = "MaxStreamingBitrate"
        case autoOpenLiveStream = "AutoOpenLiveStream", deviceProfile = "DeviceProfile", startTimeTicks = "StartTimeTicks"
    }
}

private struct ApplePlaybackProfile: Encodable {
    static let externalSubtitleFormats = ["srt", "ass", "ssa", "vtt", "webvtt", "subrip"]
    let name = "ViewArc AVFoundation and libmpv"
    let maxStreamingBitrate: Int
    let maxStaticBitrate = 240_000_000
    let directPlayProfiles = [
        DirectPlayProfile(container: "mp4,m4v,mov,mkv,webm,ts,flv,avi", type: "Video", videoCodec: "h264,hevc,vp9,av1",
                          audioCodec: "aac,ac3,eac3,alac,mp3,opus,flac,vorbis,dts,truehd,pcm_s16le,pcm_s24le"),
    ]
    let transcodingProfiles: [TranscodingProfile]
    let subtitleProfiles: [SubtitleProfile]

    init(forceCompatibility: Bool, offersDirectPlay: Bool) {
        maxStreamingBitrate = forceCompatibility ? CompatibilityLimits.streamingBitrate : 240_000_000
        transcodingProfiles = [TranscodingProfile(forceCompatibility: forceCompatibility)]
        let hls = [SubtitleProfile(format: "webvtt", method: "Hls")]
        if offersDirectPlay {
            let external = Self.externalSubtitleFormats.map { SubtitleProfile(format: $0, method: "External") }
            let embedded = ["srt", "ass", "ssa", "mov_text", "webvtt", "pgssub", "dvdsub"]
                .map { SubtitleProfile(format: $0, method: "Embed") }
            subtitleProfiles = hls + external + embedded
        } else {
            subtitleProfiles = hls
        }
    }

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
    let videoCodec: String
    let audioCodec: String
    let minSegments = 1
    let enableSubtitlesInManifest = true
    let conditions: [TranscodingCondition]?

    init(forceCompatibility: Bool) {
        videoCodec = forceCompatibility ? "h264" : "h264,hevc"
        audioCodec = forceCompatibility ? "aac" : "aac,ac3,eac3"
        conditions = forceCompatibility ? [
            .init(property: "Width", value: String(CompatibilityLimits.width)),
            .init(property: "Height", value: String(CompatibilityLimits.height)),
            .init(property: "VideoFramerate", value: String(CompatibilityLimits.frameRate)),
        ] : nil
    }

    enum CodingKeys: String, CodingKey {
        case container = "Container", protocolName = "Protocol", type = "Type", context = "Context"
        case videoCodec = "VideoCodec", audioCodec = "AudioCodec", minSegments = "MinSegments"
        case enableSubtitlesInManifest = "EnableSubtitlesInManifest"
        case conditions = "Conditions"
    }
}

private struct TranscodingCondition: Encodable {
    let condition = "LessThanEqual"
    let property: String
    let value: String

    enum CodingKeys: String, CodingKey {
        case condition = "Condition", property = "Property", value = "Value"
    }
}

private struct SubtitleProfile: Encodable {
    let format: String
    let method: String

    enum CodingKeys: String, CodingKey { case format = "Format", method = "Method" }
}

/// 上报只包含播放标识、位置和轨道，不含媒体地址及请求凭据。
public struct PlaybackReport: Codable, Sendable {
    public let itemId: String
    let mediaSourceId: String
    let playSessionId: String?
    public let positionTicks: Int64
    let isPaused: Bool
    let canSeek: Bool
    let playMethod: String
    let audioStreamIndex: Int?
    let subtitleStreamIndex: Int?
    let failed: Bool

    public init(itemId: String, route: PlaybackRoute, positionTicks: Int64, isPaused: Bool,
                actualTracks: PlaybackTrackSelection?, failed: Bool, canSeek: Bool = true) {
        self.canSeek = canSeek
        let tracks = actualTracks ?? PlaybackTrackSelection(audioStreamIndex: route.audioStreamIndex,
                                                            subtitleStreamIndex: route.subtitleStreamIndex)
        self.itemId = itemId
        mediaSourceId = route.source.id
        playSessionId = route.playSessionID
        self.positionTicks = max(positionTicks, 0)
        self.isPaused = isPaused
        playMethod = route.mode.rawValue
        audioStreamIndex = tracks.audioStreamIndex
        subtitleStreamIndex = tracks.subtitleStreamIndex
        self.failed = failed
    }

    enum CodingKeys: String, CodingKey {
        case itemId = "ItemId", mediaSourceId = "MediaSourceId", playSessionId = "PlaySessionId"
        case positionTicks = "PositionTicks", isPaused = "IsPaused", canSeek = "CanSeek", playMethod = "PlayMethod"
        case audioStreamIndex = "AudioStreamIndex", subtitleStreamIndex = "SubtitleStreamIndex", failed = "Failed"
    }
}
