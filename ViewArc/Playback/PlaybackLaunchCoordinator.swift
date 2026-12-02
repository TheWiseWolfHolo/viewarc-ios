import Foundation
import ViewArcCore

@MainActor
struct PlaybackLaunchCoordinator {
    let model: AppModel
    let account: JellyfinAccount

    func prepare(_ item: MediaItem, attempt: PlaybackAttempt, inheritedSettings: VRSettings? = nil,
                 inheritedTracks: (source: MediaSourceInfo, selection: PlaybackTrackSelection)? = nil,
                 displayTitle: String? = nil) async throws -> PlayerPresentation {
        let compatibility = attempt.mode == .transcode
        let client = model.client
        let info = try await client.playbackInfo(
            for: account, itemID: item.id, sourceID: attempt.sourceID,
            audioStreamIndex: attempt.audioIndex, subtitleStreamIndex: attempt.subtitleIndex,
            enableDirectPlay: attempt.mode == nil || attempt.mode == .directPlay,
            enableDirectStream: !compatibility, forceCompatibility: compatibility
        )
        try Task.checkCancellation()
        guard model.isCurrent(account) else { throw CancellationError() }
        let excluded = attempt.mode.map { mode in Set(PlaybackMode.allCases.filter { $0 != mode }) } ?? []
        let preferences = SubtitlePreferences.load()
        let defaultSource = info.mediaSources.first { $0.id == attempt.sourceID } ?? info.mediaSources.first
        let audioStreams = defaultSource?.audioStreams ?? []
        let subtitleStreams = defaultSource?.subtitleStreams ?? []
        let oldAudio = inheritedTracks?.source.audioStreams.first { $0.index == inheritedTracks?.selection.audioStreamIndex }
        let oldSubtitle = inheritedTracks?.source.subtitleStreams.first { $0.index == inheritedTracks?.selection.subtitleStreamIndex }
        let inheritedSubtitle = inheritedTracks?.selection.subtitleStreamIndex == -1 ? -1 : matchingTrack(oldSubtitle, in: subtitleStreams)
        let audio = attempt.audioIndex ?? matchingTrack(oldAudio, in: audioStreams)
            ?? SubtitleController.preferredIndex(language: preferences.preferredAudioLanguage, streams: audioStreams)
        let subtitle = attempt.subtitleIndex ?? inheritedSubtitle
            ?? SubtitleController.preferredIndex(language: preferences.preferredSubtitleLanguage, streams: subtitleStreams)
        let route = try client.playbackRoute(for: account, itemID: item.id, info: info, sourceID: attempt.sourceID,
                                             audioStreamIndex: audio, subtitleStreamIndex: subtitle,
                                             allowTranscode: compatibility, excludingModes: excluded)
        let mediaKey = AppModel.preferenceID(account.profile.id + "/" + item.id)
        let formatKey = AppModel.preferenceID(mediaKey + "/" + route.source.id)
        let video = route.source.videoStream
        let detection = VRSettings.detected(name: item.name, sourceName: route.source.name, width: video?.width,
                                            height: video?.height, video3DFormat: video?.video3DFormat ?? route.source.video3DFormat ?? item.video3DFormat,
                                            tags: item.tags ?? [], sourcePath: route.source.path,
                                            contextNames: [item.subtitle].compactMap { $0 } + item.genres)
        let defaults = GlobalVRPreferences.load().applying(to: detection.settings, libraryKey: item.parentID.map(AppModel.preferenceID))
        let inferred = VRVideoFormat(settings: defaults)
        let manual = VRVideoFormatPreferences.load(for: formatKey)
        var settings = inheritedSettings ?? VRPreferences.load(for: mediaKey) ?? defaults
        if inheritedSettings == nil {
            if settings.projection != (manual ?? inferred).projection { settings.yaw = 0; settings.pitch = 0 }
            inferred.apply(to: &settings)
        }
        let account = account
        let itemID = item.id
        let model = model
        let input = PlaybackInput(
            route: route, authorization: client.playbackAuthorization(for: account),
            resumeSeconds: attempt.position, settings: settings,
            waitForRequestedNativeTracks: route.mode == .directPlay && (audio != nil || subtitle != nil),
            allowsExternalMediaRedirects: model.allowsExternalMediaRedirects(for: account.profile.server),
            manualVRFormat: manual,
            nameIndicatesUnsupportedProjection: detection.unsupportedProjection,
            externalSubtitleURL: { stream in
                try client.externalSubtitleURL(for: account, itemID: itemID, sourceID: route.source.id, stream: stream)
            }
        ) { event in
            await model.sendPlaybackReport(event, account: account, itemID: itemID, route: route)
        }
        let started = PlaybackAttempt(sourceID: route.source.id, audioIndex: audio, subtitleIndex: subtitle,
                                      position: attempt.position, mode: route.mode)
        return PlayerPresentation(title: displayTitle ?? item.name, mediaKey: mediaKey, formatKey: formatKey, input: input,
                                  attempt: started, item: item)
    }

    private func matchingTrack(_ previous: MediaStreamInfo?, in streams: [MediaStreamInfo]) -> Int? {
        guard let previous else { return nil }
        if let title = previous.title, !title.isEmpty,
           let match = streams.first(where: { $0.title == title && $0.language == previous.language }) {
            return match.index
        }
        guard let language = previous.language else { return nil }
        return SubtitleController.preferredIndex(language: language, streams: streams)
    }
}

extension AppModel {
    func sendPlaybackReport(_ event: PlaybackEvent, account: JellyfinAccount, itemID: String, route: PlaybackRoute) async {
        let kind: ViewArcCore.PlaybackEvent
        let seconds: Double
        let paused: Bool
        let tracks: PlaybackTrackSelection
        switch event {
        case .started(let position, let isPaused, let actual): (kind, seconds, paused, tracks) = (.start, position, isPaused, actual)
        case .progress(let position, let isPaused, let actual): (kind, seconds, paused, tracks) = (.progress, position, isPaused, actual)
        case .stopped(let position, let actual): (kind, seconds, paused, tracks) = (.stop, position, true, actual)
        }
        do {
            try await client.reportPlayback(for: account, itemID: itemID, route: route, event: kind,
                                            positionTicks: PlaybackAttempt.ticks(seconds), isPaused: paused, actualTracks: tracks)
            if kind == .stop { refreshAfterPlayback(account: account, itemID: itemID) }
        } catch {
            recordReportFailure(error as? JellyfinError, account: account) { [weak self] in
                guard let self, self.isCurrent(account) else { return }
                self.clearReportIssue()
                await self.sendPlaybackReport(event, account: account, itemID: itemID, route: route)
            }
        }
    }
}
