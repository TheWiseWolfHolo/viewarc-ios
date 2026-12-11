import AVFoundation
import CryptoKit
import Foundation
import ViewArcCore

/// 本机上的一个视频文件。
struct LocalVideo: Identifiable, Hashable, Sendable {
    /// 稳定键：续播进度、投影偏好都按它保存，移动沙盒路径后保持不变。
    let id: String
    /// 应用文件夹内的文件，或已取得安全作用域访问权的外部文件。
    let url: URL
    /// 显示名，不含扩展名。
    let name: String
    let bytes: Int64
    let modifiedAt: Date
}

/// 交给播放界面的全部内容。
struct LocalPlayback: Sendable {
    let input: PlaybackInput
    let item: MediaItem
    let source: MediaSourceInfo
    let formatKey: String
}

struct LocalPlaybackError: LocalizedError {
    let errorDescription: String?
}

final class LocalPlaybackFileAccess {
    private let scopedURL: URL?

    init(_ url: URL) { scopedURL = url.startAccessingSecurityScopedResource() ? url : nil }

    deinit { scopedURL?.stopAccessingSecurityScopedResource() }
}

enum LocalPlaybackLoader {
    private static let progress = LocalPlaybackResumeStore()

    /// 探测文件并组装播放输入。全程不访问网络。
    static func load(_ video: LocalVideo) async throws -> LocalPlayback {
        guard video.url.isFileURL, ["", "localhost"].contains(video.url.host?.lowercased() ?? "") else {
            throw LocalPlaybackError(errorDescription: "请选择本机上的视频文件。")
        }
        let probeTask = Task.detached(priority: .userInitiated) { try Self.probe(video) }
        let probe = try await withTaskCancellationHandler {
            try await probeTask.value
        } onCancel: {
            probeTask.cancel()
        }
        try Task.checkCancellation()

        let source = probe.source
        let preferences = SubtitlePreferences.load()
        let audio = SubtitleController.preferredIndex(language: preferences.preferredAudioLanguage, streams: source.audioStreams)
            ?? source.defaultAudioStreamIndex
        let subtitle = SubtitleController.preferredIndex(language: preferences.preferredSubtitleLanguage, streams: source.subtitleStreams)
            ?? source.defaultSubtitleStreamIndex ?? -1
        let route = PlaybackRoute(localFileURL: video.url, source: source, audioStreamIndex: audio, subtitleStreamIndex: subtitle)

        let formatKey = key(for: video.id)
        let width = source.videoStream?.width
        let height = source.videoStream?.height
        let detection = VRSettings.detected(name: video.name, sourceName: video.url.lastPathComponent, width: width, height: height)
        let defaults = GlobalVRPreferences.load().applying(to: detection.settings, width: width, height: height)
        var inferred = probe.format.refining(VRVideoFormat(settings: defaults),
                                             nameIndicatesUnsupportedProjection: detection.unsupportedProjection)
        if ["mp4", "mov"].contains(source.container?.lowercased() ?? ""),
           probe.format.projection == nil || probe.format.stereo == nil {
            let access = LocalPlaybackFileAccess(video.url)
            defer { withExtendedLifetime(access) {} }
            // AVFoundation can surface st3d modes the FFmpeg demuxer does not expose.
            if let embedded = try? await EmbeddedVRVideoFormat.read(from: AVURLAsset(url: video.url)) {
                inferred = embedded.refining(inferred, nameIndicatesUnsupportedProjection: detection.unsupportedProjection)
            }
        }
        try Task.checkCancellation()
        var settings = VRPreferences.load(for: formatKey) ?? defaults
        inferred.apply(to: &settings)

        let (session, saved) = progress.open(formatKey)
        let resume = saved.flatMap { LocalMediaProgress.resumePosition($0, duration: probe.duration) }
        let sidecars = probe.sidecars
        let duration = probe.duration
        let input = PlaybackInput(route: route, authorization: nil, resumeSeconds: resume ?? 0, settings: settings,
                                  waitForRequestedNativeTracks: true, allowsExternalMediaRedirects: false,
                                  manualVRFormat: VRVideoFormatPreferences.load(for: formatKey),
                                  nameIndicatesUnsupportedProjection: detection.unsupportedProjection,
                                  externalSubtitleURL: { stream in
                                      guard let url = sidecars[stream.index] else { throw URLError(.fileDoesNotExist) }
                                      return url
                                  }) { event in
            switch event {
            case .started: break
            case .progress(let position, _, _, let measuredDuration):
                Self.progress.record(position: position, duration: measuredDuration ?? duration, completed: false,
                                     key: formatKey, session: session)
            case .stopped(let position, _, let measuredDuration, let completed):
                Self.progress.record(position: position, duration: measuredDuration ?? duration, completed: completed,
                                     key: formatKey, session: session)
            }
        }
        let item = MediaItem(localSource: source, name: video.name, positionTicks: resume.flatMap(LocalMediaProgress.ticks(for:)))
        return LocalPlayback(input: input, item: item, source: source, formatKey: formatKey)
    }

    /// 上次看到的位置（秒）；没看过返回 nil。
    static func resumeSeconds(for id: String) -> Double? {
        progress.seconds(for: key(for: id))
    }

    /// 删除文件时清掉它的进度。
    static func forget(_ id: String) {
        progress.forget(key(for: id))
    }

    private static func key(for id: String) -> String {
        SHA256.hash(data: Data(("local/" + id).utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private struct Probe: Sendable {
        let source: MediaSourceInfo
        let duration: Double?
        let format: EmbeddedVRVideoFormat
        let sidecars: [Int: URL]
    }

    private static func probe(_ video: LocalVideo) throws -> Probe {
        try Task.checkCancellation()
        let url = video.url
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
              let session = VANativeVRCreate() else {
            throw LocalPlaybackError(errorDescription: "无法读取这份本机视频文件。")
        }
        defer { VANativeVRClose(session) }

        var info = VANativeVRMediaInfo()
        let code = url.path.withCString { VANativeVRProbeLocal(session, $0, &info) }
        guard code >= 0, let container = info.container.flatMap({ String(validatingCString: $0) }) else {
            throw LocalPlaybackError(errorDescription: "无法识别视频容器或视频轨道。请检查文件是否完整。")
        }
        try Task.checkCancellation()

        let trackCount = VANativeVRTrackCount(session)
        var streams: [MediaStreamInfo] = []
        for index in 0..<trackCount {
            let track = VANativeVRTrack(session, index)
            let kind: String
            switch track.kind {
            case Int32(VA_NATIVE_VR_VIDEO): kind = "Video"
            case Int32(VA_NATIVE_VR_AUDIO): kind = "Audio"
            case Int32(VA_NATIVE_VR_SUBTITLE): kind = "Subtitle"
            default: continue
            }
            let primaryVideo = index == info.videoIndex
            let stream = MediaStreamInfo(
                localIndex: Int(index), kind: kind, codec: track.codec.flatMap { String(validatingCString: $0) },
                title: track.title.flatMap { String(validatingCString: $0) },
                language: track.language.flatMap { String(validatingCString: $0) },
                width: track.width > 0 ? Int(track.width) : nil, height: track.height > 0 ? Int(track.height) : nil,
                bitRate: track.bitRate > 0 ? Int(exactly: track.bitRate) : nil,
                channels: track.channels > 0 ? Int(track.channels) : nil, codecTag: codecTag(track.codecTag),
                averageFrameRate: primaryVideo && info.framesPerSecond > 0 ? info.framesPerSecond : nil,
                videoRangeType: track.hdr ? "HDR" : nil, isDefault: track.isDefault, isForced: track.isForced,
                isTextSubtitleStream: track.text
            )
            if primaryVideo { streams.insert(stream, at: 0) }
            else { streams.append(stream) }
        }
        let defaultSubtitle = streams.first { $0.kind == "Subtitle" && $0.isDefault }
            ?? streams.first { $0.kind == "Subtitle" && $0.isForced }
        var sidecars: [Int: URL] = [:]
        for (offset, file) in subtitleFiles(for: url).enumerated() {
            let index = Int(trackCount) + offset
            sidecars[index] = file.url
            streams.append(MediaStreamInfo(localIndex: index, kind: "Subtitle", codec: file.codec,
                title: file.url.lastPathComponent, language: file.language, isTextSubtitleStream: file.isText,
                externalPath: file.url.path))
        }
        let source = MediaSourceInfo(localID: video.id, name: video.name, container: container,
            bitrate: info.bitRate > 0 ? Int(exactly: info.bitRate) : nil, size: video.bytes, path: url.path,
            runtimeTicks: LocalMediaProgress.ticks(for: info.duration), streams: streams,
            defaultAudioStreamIndex: info.audioIndex >= 0 ? Int(info.audioIndex) : nil,
            defaultSubtitleStreamIndex: defaultSubtitle?.index)
        return Probe(source: source, duration: info.duration > 0 ? info.duration : nil,
                     format: info.embeddedVRFormat, sidecars: sidecars)
    }

    private static func codecTag(_ value: UInt32) -> String? {
        let bytes = [0, 8, 16, 24].map { UInt8(truncatingIfNeeded: value >> $0) }
        guard bytes.allSatisfy({ (32...126).contains($0) }) else { return nil }
        return String(decoding: bytes, as: UTF8.self)
    }

    private static func subtitleFiles(for videoURL: URL) -> [LocalSubtitleFile] {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey]
        // Access to an individual file from a document picker may not cover its siblings.
        guard let siblings = try? FileManager.default.contentsOfDirectory(at: videoURL.deletingLastPathComponent(),
                includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles]) else { return [] }
        return siblings.sorted { $0.lastPathComponent < $1.lastPathComponent }.compactMap { url in
            guard let file = LocalSubtitleFile(url: url, videoURL: videoURL),
                  let values = try? url.resourceValues(forKeys: keys),
                  values.isRegularFile == true, values.isSymbolicLink != true else { return nil }
            return file
        }
    }
}

private final class LocalPlaybackResumeStore: @unchecked Sendable {
    final class Session: Sendable {}

    private let lock = NSLock()
    private let sessions = NSMapTable<NSString, Session>.strongToWeakObjects()
    private let defaults = UserDefaults.standard

    func open(_ key: String) -> (Session, Double?) {
        lock.withLock {
            // 每次打开都换新会话，上一次播放迟到的停止上报不能再写进度。
            let session = Session()
            sessions.setObject(session, forKey: key as NSString)
            return (session, storedSeconds(for: key))
        }
    }

    func seconds(for key: String) -> Double? {
        lock.withLock { storedSeconds(for: key) }
    }

    func forget(_ key: String) {
        lock.withLock {
            sessions.removeObject(forKey: key as NSString)
            defaults.removeObject(forKey: storageKey(key))
        }
    }

    func record(position: Double, duration: Double?, completed: Bool, key: String, session: Session) {
        lock.withLock {
            guard sessions.object(forKey: key as NSString) === session, position.isFinite, position >= 0 else { return }
            if !completed, let resume = LocalMediaProgress.resumePosition(position, duration: duration) {
                defaults.set(resume, forKey: storageKey(key))
            } else {
                defaults.removeObject(forKey: storageKey(key))
            }
        }
    }

    private func storedSeconds(for key: String) -> Double? {
        LocalMediaProgress.resumePosition(defaults.double(forKey: storageKey(key)), duration: nil)
    }

    private func storageKey(_ key: String) -> String { "viewarc.local.resume.v1." + key }
}
