import Foundation

public struct PlaybackInfo: Decodable, Sendable, CustomStringConvertible, CustomReflectable {
    public let mediaSources: [MediaSourceInfo]
    public let playSessionID: String?
    public let errorCode: String?

    private enum CodingKeys: String, CodingKey {
        case mediaSources = "MediaSources", playSessionID = "PlaySessionId", errorCode = "ErrorCode"
    }

    public init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        mediaSources = try fields.decodeIfPresent([MediaSourceInfo].self, forKey: .mediaSources) ?? []
        playSessionID = try fields.decodeIfPresent(String.self, forKey: .playSessionID)
        errorCode = try fields.decodeIfPresent(String.self, forKey: .errorCode)
    }

    public var description: String { "PlaybackInfo" }
    public var customMirror: Mirror { Mirror(self, children: [:]) }
}

public struct MediaSourceInfo: Decodable, Identifiable, Hashable, Sendable, CustomStringConvertible, CustomReflectable {
    public let id: String
    public let name: String?
    public let container: String?
    public let bitrate: Int?
    public let size: Int64?
    public let path: String?
    public let runtimeTicks: Int64?
    public let video3DFormat: String?
    public let mediaStreams: [MediaStreamInfo]
    public let defaultAudioStreamIndex: Int?
    public let defaultSubtitleStreamIndex: Int?
    public let supportsDirectPlay: Bool
    public let supportsDirectStream: Bool
    public let supportsTranscoding: Bool
    let requiresOpening: Bool
    public let isRemote: Bool
    let videoType: String?
    let transcodingURL: String?

    public var videoStream: MediaStreamInfo? { mediaStreams.first { $0.kind == "Video" } }
    public var audioStreams: [MediaStreamInfo] { mediaStreams.filter { $0.kind == "Audio" } }
    public var subtitleStreams: [MediaStreamInfo] { mediaStreams.filter { $0.kind == "Subtitle" } }
    public var fileName: String? {
        guard let path else { return nil }
        let mediaPath = path.contains("://") ? URLComponents(string: path)?.path : path
        return mediaPath?.replacingOccurrences(of: "\\", with: "/").split(separator: "/").last.map(String.init)
    }

    public init(localID: String, name: String, container: String, bitrate: Int?, size: Int64, path: String,
                runtimeTicks: Int64?, streams: [MediaStreamInfo], defaultAudioStreamIndex: Int?,
                defaultSubtitleStreamIndex: Int?) {
        id = localID
        self.name = name
        self.container = container
        self.bitrate = bitrate
        self.size = size
        self.path = path
        self.runtimeTicks = runtimeTicks
        video3DFormat = nil
        mediaStreams = streams
        self.defaultAudioStreamIndex = defaultAudioStreamIndex
        self.defaultSubtitleStreamIndex = defaultSubtitleStreamIndex
        supportsDirectPlay = true
        supportsDirectStream = false
        supportsTranscoding = false
        requiresOpening = false
        isRemote = false
        videoType = nil
        transcodingURL = nil
    }

    private enum CodingKeys: String, CodingKey {
        case id = "Id", name = "Name", container = "Container", bitrate = "Bitrate", runtimeTicks = "RunTimeTicks"
        case size = "Size", path = "Path"
        case video3DFormat = "Video3DFormat", mediaStreams = "MediaStreams"
        case defaultAudioStreamIndex = "DefaultAudioStreamIndex", defaultSubtitleStreamIndex = "DefaultSubtitleStreamIndex"
        case supportsDirectPlay = "SupportsDirectPlay", supportsDirectStream = "SupportsDirectStream"
        case supportsTranscoding = "SupportsTranscoding", requiresOpening = "RequiresOpening", isRemote = "IsRemote"
        case videoType = "VideoType", transcodingURL = "TranscodingUrl"
    }

    public init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        id = try fields.decode(String.self, forKey: .id)
        guard !id.isEmpty, id.utf8.count <= 128 else { throw JellyfinError.invalidResponse }
        name = try fields.decodeIfPresent(String.self, forKey: .name)
        container = try fields.decodeIfPresent(String.self, forKey: .container)
        bitrate = try fields.decodeIfPresent(Int.self, forKey: .bitrate)
        size = try fields.decodeIfPresent(Int64.self, forKey: .size)
        path = try fields.decodeIfPresent(String.self, forKey: .path)
        runtimeTicks = try fields.decodeIfPresent(Int64.self, forKey: .runtimeTicks)
        video3DFormat = try fields.decodeIfPresent(String.self, forKey: .video3DFormat)
        mediaStreams = try fields.decodeIfPresent([MediaStreamInfo].self, forKey: .mediaStreams) ?? []
        defaultAudioStreamIndex = try fields.decodeIfPresent(Int.self, forKey: .defaultAudioStreamIndex)
        defaultSubtitleStreamIndex = try fields.decodeIfPresent(Int.self, forKey: .defaultSubtitleStreamIndex)
        supportsDirectPlay = try fields.decodeIfPresent(Bool.self, forKey: .supportsDirectPlay) ?? false
        supportsDirectStream = try fields.decodeIfPresent(Bool.self, forKey: .supportsDirectStream) ?? false
        supportsTranscoding = try fields.decodeIfPresent(Bool.self, forKey: .supportsTranscoding) ?? false
        requiresOpening = try fields.decodeIfPresent(Bool.self, forKey: .requiresOpening) ?? false
        isRemote = try fields.decodeIfPresent(Bool.self, forKey: .isRemote) ?? false
        videoType = try fields.decodeIfPresent(String.self, forKey: .videoType)
        transcodingURL = try fields.decodeIfPresent(String.self, forKey: .transcodingURL)
    }

    public var description: String { "MediaSourceInfo" }
    public var customMirror: Mirror { Mirror(self, children: [:]) }
}

public struct MediaStreamInfo: Decodable, Identifiable, Hashable, Sendable, CustomStringConvertible, CustomReflectable {
    public let index: Int
    public let kind: String
    public let codec: String?
    public let title: String?
    public let displayTitle: String?
    public let language: String?
    public let width: Int?
    public let height: Int?
    public let bitRate: Int?
    public let bitDepth: Int?
    public let videoRange: String?
    public let videoRangeType: String?
    public let video3DFormat: String?
    public let isExternal: Bool
    public let isDefault: Bool
    public let isForced: Bool
    public let isTextSubtitleStream: Bool
    public let deliveryURL: String?
    public let supportsExternalStream: Bool
    public let path: String?
    public let displayLanguage: String?
    public let averageFrameRate: Double?
    public let realFrameRate: Double?
    public let channels: Int?
    public let channelLayout: String?
    public let profile: String?
    public let codecTag: String?
    public let colorSpace: String?
    public let colorTransfer: String?
    public let colorPrimaries: String?

    let delivery: PlaybackSubtitleDelivery?

    public var id: Int { index }

    public init(localIndex: Int, kind: String, codec: String?, title: String? = nil, language: String? = nil,
                width: Int? = nil, height: Int? = nil, bitRate: Int? = nil, channels: Int? = nil,
                codecTag: String? = nil, averageFrameRate: Double? = nil, videoRangeType: String? = nil,
                isDefault: Bool = false, isForced: Bool = false, isTextSubtitleStream: Bool = false,
                externalPath: String? = nil) {
        index = localIndex
        self.kind = kind
        self.codec = codec
        self.title = title
        displayTitle = title
        self.language = language
        self.width = width
        self.height = height
        self.bitRate = bitRate
        bitDepth = nil
        videoRange = nil
        self.videoRangeType = videoRangeType
        video3DFormat = nil
        isExternal = externalPath != nil
        self.isDefault = isDefault
        self.isForced = isForced
        self.isTextSubtitleStream = isTextSubtitleStream
        delivery = kind == "Subtitle" ? (isExternal ? .external : .embedded) : nil
        deliveryURL = nil
        supportsExternalStream = isExternal
        path = externalPath
        displayLanguage = nil
        self.averageFrameRate = averageFrameRate
        realFrameRate = nil
        self.channels = channels
        channelLayout = nil
        profile = nil
        self.codecTag = codecTag
        colorSpace = nil
        colorTransfer = nil
        colorPrimaries = nil
    }

    private enum CodingKeys: String, CodingKey {
        case index = "Index", kind = "Type", codec = "Codec", title = "Title", displayTitle = "DisplayTitle", language = "Language"
        case width = "Width", height = "Height", bitRate = "BitRate", bitDepth = "BitDepth", videoRange = "VideoRange"
        case videoRangeType = "VideoRangeType", video3DFormat = "Video3DFormat"
        case isExternal = "IsExternal", isDefault = "IsDefault", isForced = "IsForced"
        case isTextSubtitleStream = "IsTextSubtitleStream", delivery = "DeliveryMethod"
        case deliveryURL = "DeliveryUrl", supportsExternalStream = "SupportsExternalStream", path = "Path"
        case displayLanguage = "DisplayLanguage", averageFrameRate = "AverageFrameRate", realFrameRate = "RealFrameRate"
        case channels = "Channels", channelLayout = "ChannelLayout", profile = "Profile", codecTag = "CodecTag"
        case colorSpace = "ColorSpace", colorTransfer = "ColorTransfer", colorPrimaries = "ColorPrimaries"
    }

    public init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        index = try fields.decode(Int.self, forKey: .index)
        kind = try fields.decodeIfPresent(String.self, forKey: .kind) ?? "Unknown"
        codec = try fields.decodeIfPresent(String.self, forKey: .codec)
        title = try fields.decodeIfPresent(String.self, forKey: .title)
        displayTitle = try fields.decodeIfPresent(String.self, forKey: .displayTitle)
        language = try fields.decodeIfPresent(String.self, forKey: .language)
        width = try fields.decodeIfPresent(Int.self, forKey: .width)
        height = try fields.decodeIfPresent(Int.self, forKey: .height)
        bitRate = try fields.decodeIfPresent(Int.self, forKey: .bitRate)
        bitDepth = try fields.decodeIfPresent(Int.self, forKey: .bitDepth)
        videoRange = try fields.decodeIfPresent(String.self, forKey: .videoRange)
        videoRangeType = try fields.decodeIfPresent(String.self, forKey: .videoRangeType)
        video3DFormat = try fields.decodeIfPresent(String.self, forKey: .video3DFormat)
        isExternal = try fields.decodeIfPresent(Bool.self, forKey: .isExternal) ?? false
        isDefault = try fields.decodeIfPresent(Bool.self, forKey: .isDefault) ?? false
        isForced = try fields.decodeIfPresent(Bool.self, forKey: .isForced) ?? false
        let textCodecs: Set<String> = ["ass", "ssa", "srt", "subrip", "mov_text", "vtt", "webvtt", "text"]
        isTextSubtitleStream = try fields.decodeIfPresent(Bool.self, forKey: .isTextSubtitleStream)
            ?? (kind == "Subtitle" && codec.map { textCodecs.contains($0.lowercased()) } == true)
        delivery = try fields.decodeIfPresent(String.self, forKey: .delivery).flatMap(PlaybackSubtitleDelivery.init)
        deliveryURL = try fields.decodeIfPresent(String.self, forKey: .deliveryURL)
        supportsExternalStream = try fields.decodeIfPresent(Bool.self, forKey: .supportsExternalStream) ?? false
        path = try fields.decodeIfPresent(String.self, forKey: .path)
        displayLanguage = try fields.decodeIfPresent(String.self, forKey: .displayLanguage)
        averageFrameRate = try fields.decodeIfPresent(Double.self, forKey: .averageFrameRate)
        realFrameRate = try fields.decodeIfPresent(Double.self, forKey: .realFrameRate)
        channels = try fields.decodeIfPresent(Int.self, forKey: .channels)
        channelLayout = try fields.decodeIfPresent(String.self, forKey: .channelLayout)
        profile = try fields.decodeIfPresent(String.self, forKey: .profile)
        codecTag = try fields.decodeIfPresent(String.self, forKey: .codecTag)
        colorSpace = try fields.decodeIfPresent(String.self, forKey: .colorSpace)
        colorTransfer = try fields.decodeIfPresent(String.self, forKey: .colorTransfer)
        colorPrimaries = try fields.decodeIfPresent(String.self, forKey: .colorPrimaries)
    }

    public var description: String { "MediaStreamInfo(index: \(index))" }
    public var customMirror: Mirror { Mirror(self, children: [:]) }
}

public enum PlaybackMode: String, CaseIterable, Hashable, Sendable {
    case directPlay = "DirectPlay"
    case remux = "DirectStream"
    case transcode = "Transcode"
}

public enum PlaybackEvent: Equatable, Sendable {
    case start
    case progress
    case stop
}

public struct PlaybackTrackSelection: Equatable, Sendable {
    public let audioStreamIndex: Int?
    public let subtitleStreamIndex: Int?

    public init(audioStreamIndex: Int?, subtitleStreamIndex: Int?) {
        self.audioStreamIndex = audioStreamIndex
        self.subtitleStreamIndex = subtitleStreamIndex
    }
}

public enum PlaybackSubtitleDelivery: Hashable, Sendable {
    case embedded
    case external
    case hls
    case burned
    case dropped

    init?(_ serverValue: String) {
        switch serverValue.lowercased() {
        case "embed": self = .embedded
        case "external": self = .external
        case "hls": self = .hls
        case "encode": self = .burned
        case "drop": self = .dropped
        default: return nil
        }
    }
}

public struct PlaybackRoute: Sendable, CustomStringConvertible, CustomReflectable {
    public let url: URL
    public let mode: PlaybackMode
    public let source: MediaSourceInfo
    public let playSessionID: String?
    public let audioStreamIndex: Int?
    public let subtitleStreamIndex: Int?
    public let subtitleDelivery: PlaybackSubtitleDelivery?
    public let boundAudioStreamIndex: Int?
    public let boundSubtitleStreamIndex: Int?

    public var description: String { "PlaybackRoute(\(mode.rawValue))" }
    public var customMirror: Mirror { Mirror(self, children: [:]) }
}

public extension PlaybackRoute {
    init(localFileURL: URL, source: MediaSourceInfo, audioStreamIndex: Int?, subtitleStreamIndex: Int?) {
        self.init(url: localFileURL, mode: .directPlay, source: source, playSessionID: nil,
                  audioStreamIndex: audioStreamIndex, subtitleStreamIndex: subtitleStreamIndex,
                  subtitleDelivery: subtitleStreamIndex.flatMap { index in
                      source.subtitleStreams.first { $0.index == index }?.delivery
                  }, boundAudioStreamIndex: source.audioStreams.count == 1 ? source.audioStreams.first?.index : nil,
                  boundSubtitleStreamIndex: subtitleStreamIndex == -1 ? -1 : nil)
    }
}
