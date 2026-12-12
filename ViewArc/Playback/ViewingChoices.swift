import Foundation
import ViewArcCore

/// 轨道编号只在一个媒体源内有效。跨集或重排后，按语言、用途和轨道特征恢复。
struct ViewingChoices: Sendable, Equatable {
    let key: String
    let series: String?

    private var audioDelayKey: String { "viewarc.audio.delay." + key }
    var audioDelay: Double {
        let value = UserDefaults.standard.double(forKey: audioDelayKey)
        return (-5...5).contains(value) ? value : 0
    }

    func saveAudioDelay(_ delay: Double) {
        guard (-5...5).contains(delay) else { return }
        if delay == 0 { UserDefaults.standard.removeObject(forKey: audioDelayKey) }
        else { UserDefaults.standard.set(delay, forKey: audioDelayKey) }
    }

    private var glossaryKey: String { "viewarc.glossary." + (series ?? key) }
    var glossary: [String] { UserDefaults.standard.stringArray(forKey: glossaryKey) ?? [] }

    func setGlossary(_ text: String) {
        let terms = text.split(whereSeparator: \.isNewline).map { String($0.prefix(100)) }
        UserDefaults.standard.set(Array(terms.prefix(12)), forKey: glossaryKey)
    }

    private struct Track: Codable {
        let language: String
        let title: String?
        let forced: Bool
        let codec: String?
        let channels: Int?
        let external: Bool

        init(_ stream: MediaStreamInfo) {
            language = stream.language?.lowercased() ?? ""
            let name = stream.title?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            title = name.flatMap { $0.isEmpty ? nil : ThumbnailCacheKey.digest([$0]) }
            forced = stream.isForced
            codec = stream.codec
            channels = stream.channels
            external = stream.isExternal
        }

        func resolve(_ streams: [MediaStreamInfo]) -> Int? {
            guard !language.isEmpty || title != nil else { return nil }
            let sameLanguage = streams.filter { ($0.language?.lowercased() ?? "") == language && $0.isForced == forced }
            let named = sameLanguage.filter { Track($0).title == title }
            // 明确的轨名消失后，不把评论音轨或视障描述误配到普通音轨。
            if named.isEmpty && title != nil { return nil }
            let candidates = named.isEmpty ? sameLanguage : named
            if candidates.count == 1 { return candidates.first?.index }
            let exact = candidates.filter { $0.codec == codec && $0.channels == channels && $0.isExternal == external }
            return exact.count == 1 ? exact.first?.index : nil
        }
    }

    private struct Selection: Codable {
        let audio: Track?
        let subtitle: Track?
        let disabled: Bool

        init(source: MediaSourceInfo, tracks: PlaybackTrackSelection) {
            audio = source.audioStreams.first { $0.index == tracks.audioStreamIndex }.map(Track.init)
            subtitle = source.subtitleStreams.first { $0.index == tracks.subtitleStreamIndex }.map(Track.init)
            disabled = tracks.subtitleStreamIndex == -1
        }
    }

    private func storage(_ id: String) -> String { "viewarc.tracks.v1." + id }

    private func saved(_ id: String) -> Selection? {
        guard let data = UserDefaults.standard.data(forKey: storage(id)) else { return nil }
        return try? JSONDecoder().decode(Selection.self, from: data)
    }

    func selection(in source: MediaSourceInfo, inherited: (source: MediaSourceInfo, selection: PlaybackTrackSelection)?,
                   defaults: SubtitlePreferences) -> PlaybackTrackSelection {
        let prior = inherited.map { Selection(source: $0.source, tracks: $0.selection) }
        let options = [saved(key), series.flatMap(saved), prior].compactMap { $0 }
        let audio = options.lazy.compactMap { $0.audio?.resolve(source.audioStreams) }.first
        let subtitles = options.lazy.compactMap { $0.disabled ? -1 : $0.subtitle?.resolve(source.subtitleStreams) }.first
        return PlaybackTrackSelection(
            audioStreamIndex: audio ?? SubtitleController.preferredIndex(language: defaults.preferredAudioLanguage,
                                                                          streams: source.audioStreams),
            subtitleStreamIndex: subtitles ?? SubtitleController.preferredIndex(language: defaults.preferredSubtitleLanguage,
                                                                                streams: source.subtitleStreams))
    }

    func save(source: MediaSourceInfo, selection: PlaybackTrackSelection, forSeries: Bool) {
        guard let id = (forSeries ? series : key) else { return }
        let choice = Selection(source: source, tracks: selection)
        guard choice.disabled || choice.audio != nil || choice.subtitle != nil,
              let data = try? JSONEncoder().encode(choice) else { return }
        UserDefaults.standard.set(data, forKey: storage(id))
    }

    func clear(forSeries: Bool) {
        if let id = (forSeries ? series : key) { UserDefaults.standard.removeObject(forKey: storage(id)) }
    }

    static func rememberVersion(_ source: MediaSourceInfo, media: String) {
        UserDefaults.standard.set(ThumbnailCacheKey.digest([source.id]), forKey: "viewarc.version." + media)
    }

    static func previousVersion(media: String, in sources: [MediaSourceInfo]) -> String? {
        guard let last = UserDefaults.standard.string(forKey: "viewarc.version." + media) else { return nil }
        return sources.first { ThumbnailCacheKey.digest([$0.id]) == last && ($0.supportsDirectPlay || $0.supportsDirectStream || $0.supportsTranscoding) }?.id
    }

    static func sameCut(_ a: MediaSourceInfo, _ b: MediaSourceInfo) -> Bool {
        guard let first = a.runtimeTicks, let second = b.runtimeTicks, first > 0, second > 0 else { return false }
        return abs(Double(first) - Double(second)) <= 10_000_000
    }
}
