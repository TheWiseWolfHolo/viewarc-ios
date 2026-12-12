import Foundation
import ViewArcCore

@MainActor
struct PlaybackLaunchCoordinator {
    let model: AppModel
    let account: JellyfinAccount

    func prepare(_ item: MediaItem, attempt: PlaybackAttempt, inheritedSettings: VRSettings? = nil, inheritedFormatKey: String? = nil,
                 inheritedTracks: (source: MediaSourceInfo, selection: PlaybackTrackSelection)? = nil,
                 displayTitle: String? = nil, queueItems: [PlaybackQueueItem] = [], partContext: PlaybackQueueItem.PartContext? = nil,
                 knownSources: [MediaSourceInfo] = []) async throws -> PlayerPresentation {
        let account = self.account
        let model = self.model
        let startedAt = ProcessInfo.processInfo.systemUptime
        let compatibility = attempt.mode == .transcode
        let client = model.client
        let preferencesVR = GlobalVRPreferences.load()
        let owner = partContext?.parent ?? item
        async let projectionKey = libraryProjection(for: owner, preferences: preferencesVR, needed: inheritedSettings == nil)
        let info = try await client.playbackInfo(
            for: account, itemID: item.id, sourceID: attempt.sourceID,
            audioStreamIndex: attempt.audioIndex, subtitleStreamIndex: attempt.subtitleIndex,
            enableDirectPlay: attempt.mode == nil || attempt.mode == .directPlay,
            enableDirectStream: !compatibility, startPositionTicks: PlaybackAttempt.ticks(attempt.position),
            forceCompatibility: compatibility
        )
        try Task.checkCancellation()
        guard model.isCurrent(account) else { throw CancellationError() }
        let excluded = attempt.mode.map { mode in Set(PlaybackMode.allCases.filter { $0 != mode }) } ?? []
        let preferences = SubtitlePreferences.load()
        let mediaKey = AppModel.preferenceID(account.profile.id + "/" + item.id)
        let seriesKey = item.seriesID.map { AppModel.preferenceID(account.profile.id + "/series/" + $0) }
        let resumeVersion = attempt.position > 0 ? ViewingChoices.previousVersion(media: mediaKey, in: info.mediaSources) : nil
        let selectedSource = attempt.sourceID ?? resumeVersion
        var tracksBySource: [String: PlaybackTrackSelection] = [:]
        for source in info.mediaSources where selectedSource == nil || selectedSource == source.id {
            let choices = ViewingChoices(key: AppModel.preferenceID(mediaKey + "/" + source.id), series: seriesKey)
            let preferred = choices.selection(in: source, inherited: inheritedTracks, defaults: preferences)
            tracksBySource[source.id] = PlaybackTrackSelection(
                audioStreamIndex: attempt.audioIndex ?? preferred.audioStreamIndex,
                subtitleStreamIndex: attempt.subtitleIndex ?? preferred.subtitleStreamIndex)
        }
        let route = try client.playbackRoute(for: account, itemID: item.id, info: info, sourceID: selectedSource,
                                             allowTranscode: compatibility, excludingModes: excluded, tracksBySource: tracksBySource)
        let audio = tracksBySource[route.source.id]?.audioStreamIndex
        let subtitle = tracksBySource[route.source.id]?.subtitleStreamIndex
        let preparedQueue = await resolveQueue(for: item, sourceID: route.source.id, queue: queueItems, context: partContext)
        try Task.checkCancellation()
        guard model.isCurrent(account) else { throw CancellationError() }
        let part = preparedQueue.context
        let title = displayTitle ?? part?.parent.name ?? item.name
        let formatKey = AppModel.preferenceID(mediaKey + "/" + route.source.id)
        let video = route.source.videoStream
        let format = video?.video3DFormat ?? route.source.video3DFormat ?? item.video3DFormat ?? part?.parent.video3DFormat
        let detection = VRSettings.detected(name: item.name, sourceName: route.source.name, width: video?.width,
                                            height: video?.height, video3DFormat: format,
                                            tags: part?.tags(for: item) ?? item.tags ?? [], sourcePath: route.source.path,
                                            contextNames: part?.contextNames(for: item, displayTitle: title)
                                                ?? ([item.subtitle].compactMap { $0 } + item.genres))
        let libraryKey = await projectionKey
        try Task.checkCancellation()
        guard model.isCurrent(account) else { throw CancellationError() }
        let defaults = preferencesVR.applying(to: detection.settings, libraryKey: libraryKey,
                                                         width: video?.width, height: video?.height)
        let inferred = VRVideoFormat(settings: defaults)
        let manual = VRVideoFormatPreferences.load(for: formatKey)
        var settings = inheritedSettings ?? VRPreferences.load(for: formatKey, legacyKey: mediaKey) ?? defaults
        if inheritedSettings == nil {
            inferred.apply(to: &settings)
        } else if inheritedFormatKey != formatKey {
            if settings.fisheyeLens?.swapsEyes == true { settings.eyeSwap = false }
            if inferred.projection.isFisheye {
                inferred.apply(to: &settings)
            } else {
                settings.fisheye = .default(for: settings.projection)
                settings.fisheyeLens = nil
                settings.cubePadding = nil
                settings.sourceDeclaresMono = defaults.sourceDeclaresMono
                if settings.sourceDeclaresMono {
                    settings.stereo = .mono
                    settings.packing = .automatic
                    settings.eyeSwap = false
                }
            }
        }
        let itemID = item.id
        let parentID = part?.parent.id == itemID ? nil : part?.parent.id
        let subject = part?.parent ?? item
        let vocabulary = [subject.name] + subject.genres + subject.people.prefix(8).map(\.name)
        let session = ViewingSession(model: model, account: account, item: item, parentID: parentID, route: route)
        let input = PlaybackInput(
            route: route, authorization: client.playbackAuthorization(for: account),
            resumeSeconds: attempt.position, preciseStart: attempt.preciseStart, settings: settings,
            waitForRequestedNativeTracks: route.mode == .directPlay && (audio != nil || subtitle != nil),
            allowsExternalMediaRedirects: model.allowsExternalMediaRedirects(for: account.profile.server),
            manualVRFormat: manual,
            nameIndicatesUnsupportedProjection: detection.unsupportedProjection,
            externalSubtitleURL: { stream in
                try client.externalSubtitleURL(for: account, itemID: itemID, sourceID: route.source.id, stream: stream)
            },
            translationMedia: AITranslationMedia(serverID: AppModel.preferenceID(account.profile.id),
                                                 itemID: AppModel.preferenceID(itemID),
                                                 sourceID: AppModel.preferenceID(route.source.id), words: vocabulary),
            choices: ViewingChoices(key: formatKey, series: seriesKey),
            explicitTracks: attempt.audioIndex != nil || attempt.subtitleIndex != nil,
            preparationStarted: startedAt,
            checkpoint: { event, seekable in session.capture(event, seekable: seekable) },
            reportLane: model.history.lane,
            report: { event in await session.send(event) }
        )
        let started = PlaybackAttempt(sourceID: route.source.id, audioIndex: audio, subtitleIndex: subtitle,
                                      position: attempt.position, mode: route.mode, preciseStart: attempt.preciseStart)
        var seenSources = Set<String>()
        let sources = (info.mediaSources + knownSources + (item.mediaSources ?? []))
            .filter { seenSources.insert($0.id).inserted }
        return PlayerPresentation(title: title, mediaKey: mediaKey, formatKey: formatKey, input: input,
                                  attempt: started, item: item, queueItems: preparedQueue.items, partContext: part,
                                  mediaSources: sources)
    }

    private func libraryProjection(for item: MediaItem, preferences: GlobalVRPreferences, needed: Bool) async -> String? {
        guard needed else { return nil }
        do {
            return try await model.catalogCache.projectionKey(for: item, preferences: preferences, account: account, client: model.client)
        } catch {
            if !Task.isCancelled { model.handle(error, account: account) }
            return nil
        }
    }

    private func resolveQueue(for item: MediaItem, sourceID: String, queue: [PlaybackQueueItem],
                              context: PlaybackQueueItem.PartContext?) async -> (items: [PlaybackQueueItem], context: PlaybackQueueItem.PartContext?) {
        let context = context ?? queue.first(where: { $0.id == item.id })?.partContext
        if let context, context.parent.id != item.id { return (queue, context) }
        guard let ownerID = PlaybackQueueItem.partsOwnerID(for: item, sourceID: sourceID) else { return (queue, context) }
        let matching = queue.filter { $0.partContext?.parent.id == item.id && $0.partContext?.partsItemID == ownerID }
        let isAlternate = ownerID != item.id
        let knownCount = isAlternate ? 2 : max(2, item.partCount ?? 1)
        if matching.count >= knownCount, let first = matching.first?.partContext { return (queue, first) }

        do {
            let additional = try await model.catalogCache.additionalParts(for: account, itemID: ownerID, client: model.client)
            guard !additional.isEmpty else { return (PlaybackQueueItem.replacingParts(in: queue, for: item, with: []), nil) }
            let parts = PlaybackQueueItem.parts(main: item, sourceID: sourceID, partsItemID: ownerID, additional: additional)
            return (PlaybackQueueItem.replacingParts(in: queue, for: item, with: parts), parts.first?.partContext)
        } catch {
            model.handle(error, account: account)
            if let present = matching.first?.partContext { return (queue, present) }
            return (PlaybackQueueItem.replacingParts(in: queue, for: item, with: []),
                    PlaybackQueueItem.PartContext(parent: item, partsItemID: ownerID))
        }
    }

    static func versionTitle(_ entry: MediaSourceInfo, for item: MediaItem) -> String {
        let video = entry.videoStream
        let dimensions: String? = if let width = video?.width, let height = video?.height, width > 0, height > 0 {
            "\(width)×\(height)"
        } else { nil }
        let format = VRSettings.detected(name: item.name, sourceName: entry.name, width: video?.width, height: video?.height,
                                         video3DFormat: video?.video3DFormat ?? entry.video3DFormat ?? item.video3DFormat,
                                         tags: item.tags ?? [], sourcePath: entry.path, contextNames: item.genres).settings
        var labels = [dimensions, video?.videoRangeType ?? video?.videoRange,
                      format.projection == .flat ? nil : format.projection.title, video?.codec?.uppercased()].compactMap { $0 }
        labels.removeAll { $0.caseInsensitiveCompare("SDR") == .orderedSame }
        if entry.subtitleStreams.contains(where: { ["zho", "chi", "zh", "zh-cn", "zh-tw"].contains($0.language?.lowercased() ?? "") }) {
            labels.append("中字")
        }
        if let rate = entry.bitrate, rate > 0 { labels.append(String(format: "%.1f Mbps", Double(rate) / 1e6)) }
        if labels.isEmpty { return entry.container?.uppercased() ?? "影片片源" }
        return labels.joined(separator: " · ")
    }
}
