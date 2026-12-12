import AVFoundation
import ViewArcCore

@MainActor
struct NativePlaybackTracks {
    private struct IndexedOption {
        let option: AVMediaSelectionOption
        let appTrack: PlaybackTrack
        let serverIndex: Int?
    }

    private let audioGroup: AVMediaSelectionGroup?
    private let subtitleGroup: AVMediaSelectionGroup?
    private let audio: [IndexedOption]
    private let subtitles: [IndexedOption]

    var audioOptions: [PlaybackTrack] { audio.map(\.appTrack) }
    var subtitleOptions: [PlaybackTrack] { subtitles.map(\.appTrack) }
    var canDisableSubtitle: Bool { subtitleGroup?.allowsEmptySelection ?? false }

    static func load(from item: AVPlayerItem, route: PlaybackRoute) async -> Self {
        let asset = item.asset
        async let audible = try? asset.loadMediaSelectionGroup(for: .audible)
        async let legible = try? asset.loadMediaSelectionGroup(for: .legible)
        let (audioGroup, legibleGroup) = await (audible, legible)
        let subtitleGroup = route.subtitleDelivery == .burned ? nil : legibleGroup
        async let indexedAudio = makeOptions(for: audioGroup, serverTracks: route.source.audioStreams, subtitles: false)
        let subtitleStreams = route.source.subtitleStreams.filter { !route.url.isFileURL || !$0.isExternal }
        async let indexedSubtitles = makeOptions(for: subtitleGroup, serverTracks: subtitleStreams, subtitles: true)
        let (audio, subtitles) = await (indexedAudio, indexedSubtitles)
        return Self(audioGroup: audioGroup, subtitleGroup: subtitleGroup, audio: audio, subtitles: subtitles)
    }

    private static func makeOptions(for group: AVMediaSelectionGroup?, serverTracks: [MediaStreamInfo],
                                    subtitles: Bool) async -> [IndexedOption] {
        guard let group else { return [] }
        let options = group.options.filter(\.isPlayable)
        var identities: [NativeTrackIdentity] = []
        for option in options {
            if Task.isCancelled { return [] }
            let titleMetadata = option.commonMetadata.first { $0.identifier == .commonIdentifierTitle }
            let title = try? await titleMetadata?.load(.stringValue)
            identities.append(NativeTrackIdentity(title: title, language: option.extendedLanguageTag,
                                                 isForced: subtitles ? option.hasMediaCharacteristic(.containsOnlyForcedSubtitles) : nil))
        }
        let serverIdentities = serverTracks.map {
            NativeTrackIdentity(title: $0.title, language: $0.language, isForced: subtitles ? $0.isForced : nil)
        }
        return options.enumerated().map { index, option in
            // Match only when both catalogs uniquely identify the same pair. AV's ordering is unrelated to server indexes.
            let match = NativeTrackIdentity.uniqueMatch(in: serverIdentities, matching: identities[index])
            let serverIndex = match.flatMap { serverOffset in
                NativeTrackIdentity.uniqueMatch(in: identities, matching: serverIdentities[serverOffset]) == index
                    ? serverTracks[serverOffset].index : nil
            }
            return IndexedOption(option: option, appTrack: PlaybackTrack(id: String(index), title: option.displayName),
                                 serverIndex: serverIndex)
        }
    }

    func applyRequestedSelection(on item: AVPlayerItem, route: PlaybackRoute) -> String? {
        var notices: [String] = []
        if route.mode == .directPlay, let index = route.audioStreamIndex, index >= 0 {
            if let audioGroup, let match = audio.first(where: { $0.serverIndex == index }) {
                item.select(match.option, in: audioGroup)
            } else if route.source.audioStreams.count > 1 {
                notices.append("系统无法明确匹配所选音轨。")
            }
        }
        if route.subtitleDelivery == .burned {
            notices.append("该字幕已由服务器烧录进画面。")
        } else if let index = route.subtitleStreamIndex, !route.url.isFileURL || route.subtitleDelivery != .external {
            if index < 0, let subtitleGroup, subtitleGroup.allowsEmptySelection {
                item.select(nil, in: subtitleGroup)
            } else if index < 0, subtitleGroup != nil {
                notices.append("当前媒体要求保留一条字幕轨道。")
            } else if index >= 0, let subtitleGroup, let match = subtitles.first(where: { $0.serverIndex == index }) {
                item.select(match.option, in: subtitleGroup)
            } else if index >= 0 {
                notices.append("系统无法明确匹配所选字幕。")
            }
        }
        return notices.isEmpty ? nil : notices.joined(separator: "\n")
    }

    func selectedAudioID(in item: AVPlayerItem) -> String? {
        selectedOption(audio, in: audioGroup, item: item)?.appTrack.id
    }

    func selectedSubtitleID(in item: AVPlayerItem) -> String? {
        selectedOption(subtitles, in: subtitleGroup, item: item)?.appTrack.id
    }

    func actualSelection(in item: AVPlayerItem, route: PlaybackRoute) -> PlaybackTrackSelection {
        let nativeAudio = selectedOption(audio, in: audioGroup, item: item)?.serverIndex
        let actualAudio = nativeAudio ?? ((audioGroup?.options.count ?? 0) <= 1 ? route.boundAudioStreamIndex : nil)
        let actualSubtitle: Int?
        if route.subtitleDelivery == .burned {
            actualSubtitle = route.boundSubtitleStreamIndex
        } else if let subtitleGroup, item.currentMediaSelection.selectedMediaOption(in: subtitleGroup) == nil {
            actualSubtitle = -1
        } else if route.boundSubtitleStreamIndex == -1, subtitleGroup == nil {
            actualSubtitle = -1
        } else {
            actualSubtitle = selectedOption(subtitles, in: subtitleGroup, item: item)?.serverIndex
        }
        return PlaybackTrackSelection(audioStreamIndex: actualAudio, subtitleStreamIndex: actualSubtitle)
    }

    func restore(_ selection: PlaybackTrackSelection, on item: AVPlayerItem, route: PlaybackRoute) {
        if route.mode == .directPlay, let index = selection.audioStreamIndex, let audioGroup,
           let choice = audio.first(where: { $0.serverIndex == index }) {
            item.select(choice.option, in: audioGroup)
        }
        guard route.subtitleDelivery != .burned, let index = selection.subtitleStreamIndex, let subtitleGroup else { return }
        if index < 0, subtitleGroup.allowsEmptySelection {
            item.select(nil, in: subtitleGroup)
        } else if let choice = subtitles.first(where: { $0.serverIndex == index }) {
            item.select(choice.option, in: subtitleGroup)
        }
    }

    func selectAudio(_ id: String, on item: AVPlayerItem) {
        guard let audioGroup, let choice = audio.first(where: { $0.appTrack.id == id }) else { return }
        item.select(choice.option, in: audioGroup)
    }

    func selectSubtitle(_ id: String?, on item: AVPlayerItem) {
        guard let subtitleGroup else { return }
        if let id {
            guard let choice = subtitles.first(where: { $0.appTrack.id == id }) else { return }
            item.select(choice.option, in: subtitleGroup)
        } else if subtitleGroup.allowsEmptySelection {
            item.select(nil, in: subtitleGroup)
        }
    }

    private func selectedOption(_ choices: [IndexedOption], in group: AVMediaSelectionGroup?, item: AVPlayerItem) -> IndexedOption? {
        guard let group, let selected = item.currentMediaSelection.selectedMediaOption(in: group) else { return nil }
        return choices.first { $0.option == selected }
    }
}
