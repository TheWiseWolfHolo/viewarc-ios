import SwiftUI
import ViewArcCore

@MainActor
struct MediaDetailsView: View {
    let model: AppModel
    let account: JellyfinAccount
    let initial: MediaItem

    @State private var detail: MediaItem?
    @State private var loadedSourceOptions: [MediaSourceInfo]?
    @State private var sourceOptionsTask: Task<Void, Never>?
    @State private var issue: String?
    @State private var notice: String?
    @State private var sourceID: String?
    @State private var audioIndex: Int?
    @State private var subtitleIndex: Int?
    @State private var shouldConfirmConversion = false
    @State private var compatibilityAttempt: PlaybackAttempt?
    @State private var pendingRetry: PlaybackAttempt?
    @State private var playOperation: Task<Void, Never>?
    @State private var changingFavorite = false
    @State private var playing: PlayerPresentation?

    private var item: MediaItem { detail ?? initial }
    private var sourceOptions: [MediaSourceInfo] { loadedSourceOptions ?? item.mediaSources ?? [] }
    private var source: MediaSourceInfo? {
        sourceOptions.first { $0.id == sourceID } ?? sourceOptions.first
    }
    private var resumeSeconds: Double { Double(item.positionTicks ?? 0) / 10_000_000 }
    private var preparingPlayback: Bool { playOperation != nil }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                MediaArtwork(model: model, account: account, item: item, width: 900, ratio: 16 / 9)
                VStack(alignment: .leading, spacing: 7) {
                    Text(item.name).font(.system(.largeTitle, design: .serif, weight: .semibold))
                        .accessibilityAddTraits(.isHeader)
                    let metadata = [item.productionYear.map { String($0) }, runtime, source?.container?.uppercased()]
                        .compactMap { $0 }.joined(separator: " · ")
                    if !metadata.isEmpty { Text(metadata).font(.subheadline).foregroundStyle(.secondary) }
                }

                if item.isPlayable || source != nil {
                    playButtons
                    if let source {
                        mediaOptions(source, sources: sourceOptions).disabled(preparingPlayback)
                    }
                    if loadedSourceOptions == nil, sourceOptions.isEmpty || sourceOptions.contains(where: { $0.videoStream == nil }) {
                        Button("读取片源选项", action: loadSourceOptions)
                            .font(.subheadline)
                            .disabled(preparingPlayback || sourceOptionsTask != nil)
                        if sourceOptionsTask != nil { ProgressView("正在读取选项").font(.footnote) }
                    }
                } else if detail != nil || issue != nil {
                    Label("没有可播放的视频片源", systemImage: "film")
                        .font(.subheadline).foregroundStyle(.secondary)
                } else {
                    ProgressView("正在读取片源")
                }

                if let issue {
                    VStack(alignment: .leading, spacing: 8) {
                        Label(issue, systemImage: "exclamationmark.circle").font(.subheadline)
                        Button("重新载入详情") { Task { await reload(force: true) } }
                    }
                }

                if let overview = item.overview?.trimmingCharacters(in: .whitespacesAndNewlines), !overview.isEmpty {
                    Text(overview).font(.body).foregroundStyle(.secondary).textSelection(.enabled)
                }
            }
            .frame(maxWidth: 660, alignment: .leading)
            .padding(20)
            .frame(maxWidth: .infinity)
        }
        .background(ArcPalette.background)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    Task { await toggleFavorite() }
                } label: {
                    Label(item.isFavorite ? "取消收藏" : "收藏", systemImage: item.isFavorite ? "heart.fill" : "heart")
                }
                .disabled(changingFavorite)
            }
        }
        .task(id: model.libraryRevision) { await reload() }
        .onDisappear {
            playOperation?.cancel()
            sourceOptionsTask?.cancel()
        }
        .onChange(of: audioIndex) { _, _ in compatibilityAttempt = nil }
        .onChange(of: subtitleIndex) { _, _ in compatibilityAttempt = nil }
        .fullScreenCover(item: $playing, onDismiss: retryAfterClosing) { presentation in
            PlayerScreen(model: model, presentation: presentation, onRetry: { position, tracks in
                pendingRetry = presentation.attempt.retry(mode: presentation.input.route.mode, position: position, tracks: tracks)
            }, onCompatibility: { position, tracks in
                compatibilityAttempt = presentation.attempt.retry(mode: nil, position: position, tracks: tracks)
            })
        }
        .alert("允许 Jellyfin 转码？", isPresented: $shouldConfirmConversion, presenting: compatibilityAttempt) { attempt in
            Button("允许本次转码") { beginPlayback(attempt.retry(mode: .transcode)) }
            Button("取消", role: .cancel) {}
        } message: { _ in
            Text("Jellyfin 将重新编码为 H.264／AAC，输出最高 3840 × 2160、30 帧／秒，按 20 Mbps 上限协商。高分辨率片源可能降低画质。")
        }
        .alert("影片", isPresented: .init(get: { notice != nil }, set: { if !$0 { notice = nil } })) {
            Button("好", role: .cancel) { notice = nil }
        } message: { Text(notice ?? "") }
    }

    private var playButtons: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button { beginPlayback(initialAttempt(at: resumeSeconds)) } label: {
                Label(resumeSeconds > 2 ? "继续观看" : "播放", systemImage: "play.fill")
                    .frame(maxWidth: .infinity, minHeight: 30)
            }
            .buttonStyle(.borderedProminent)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 18) { alternateButtons }
                VStack(alignment: .leading, spacing: 9) { alternateButtons }
            }.font(.subheadline)
            if preparingPlayback { ProgressView("正在准备播放").font(.subheadline) }
        }
        .disabled(preparingPlayback || sourceOptionsTask != nil)
    }

    @ViewBuilder private var alternateButtons: some View {
        if resumeSeconds > 2 {
            Button("从头播放") { beginPlayback(initialAttempt(at: 0)) }
        }
        if let compatibilityAttempt {
            Button("尝试无损转封装") { beginPlayback(compatibilityAttempt.retry(mode: .remux)) }
            Button("尝试兼容播放") { shouldConfirmConversion = true }
        }
    }

    private func mediaOptions(_ source: MediaSourceInfo, sources: [MediaSourceInfo]) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            if sources.count > 1 {
                Picker("片源", selection: Binding(
                    get: { sourceID },
                    set: { selection in
                        sourceID = selection
                        audioIndex = nil
                        subtitleIndex = nil
                        compatibilityAttempt = nil
                    }
                )) {
                    Text("自动选择").tag(nil as String?)
                    ForEach(sources, id: \.id) { entry in
                        Text(entry.name ?? entry.container?.uppercased() ?? "影片片源").tag(Optional(entry.id))
                    }
                }
            }
            if (sourceID != nil || sources.count == 1), source.audioStreams.count > 1 {
                Picker("音轨", selection: $audioIndex) {
                    Text("自动").tag(nil as Int?)
                    ForEach(source.audioStreams, id: \.index) { track in
                        Text(track.displayTitle ?? track.language ?? "音轨 \(track.index)").tag(Optional(track.index))
                    }
                }
            }
            if (sourceID != nil || sources.count == 1), !source.subtitleStreams.isEmpty {
                Picker("字幕", selection: $subtitleIndex) {
                    Text("自动").tag(nil as Int?)
                    Text("关闭").tag(Optional(-1))
                    ForEach(source.subtitleStreams, id: \.index) { track in
                        Text(track.displayTitle ?? track.language ?? "字幕 \(track.index)").tag(Optional(track.index))
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .font(.subheadline)
    }

    private var runtime: String? {
        guard let ticks = item.runtimeTicks, ticks >= 600_000_000 else { return nil }
        return "\(ticks / 600_000_000) 分钟"
    }

    private func reload(force: Bool = false) async {
        issue = nil
        if let snapshot = model.catalogCache.item(for: account.profile, id: initial.id) {
            detail = snapshot.value
            if !force, snapshot.isFresh { return }
        }
        do {
            let loaded = try await model.client.item(for: account, id: initial.id)
            try Task.checkCancellation()
            guard model.isCurrent(account) else { return }
            model.catalogCache.storeItem(loaded, for: account.profile)
            detail = loaded
            if let sourceID, !sourceOptions.contains(where: { $0.id == sourceID }) {
                self.sourceID = nil
                audioIndex = nil
                subtitleIndex = nil
            }
        } catch where !Task.isCancelled {
            model.handle(error, account: account)
            issue = arcMessage(error)
        } catch {}
    }

    private func loadSourceOptions() {
        guard sourceOptionsTask == nil, playOperation == nil else { return }
        sourceOptionsTask = Task {
            defer { sourceOptionsTask = nil }
            do {
                let info = try await model.client.playbackInfo(for: account, itemID: initial.id)
                try Task.checkCancellation()
                loadedSourceOptions = info.mediaSources
                if info.mediaSources.isEmpty { notice = "服务器没有返回可选的媒体片源。" }
            } catch where !Task.isCancelled {
                model.handle(error, account: account)
                notice = arcMessage(error)
            } catch {}
        }
    }

    private func toggleFavorite() async {
        guard !changingFavorite else { return }
        changingFavorite = true
        defer { changingFavorite = false }
        do {
            try await model.client.setFavorite(for: account, itemID: item.id, isFavorite: !item.isFavorite)
            await reload(force: true)
        } catch {
            model.handle(error, account: account)
            notice = arcMessage(error)
        }
    }

    private func initialAttempt(at position: Double) -> PlaybackAttempt {
        PlaybackAttempt(sourceID: sourceID, audioIndex: audioIndex, subtitleIndex: subtitleIndex,
                        position: position, mode: nil)
    }

    private func retryAfterClosing() {
        guard let pendingRetry else { return }
        self.pendingRetry = nil
        beginPlayback(pendingRetry)
    }

    private func beginPlayback(_ attempt: PlaybackAttempt) {
        guard playOperation == nil, sourceOptionsTask == nil, playing == nil, model.isCurrent(account) else { return }
        playOperation = Task {
            defer { playOperation = nil }
            await play(attempt)
        }
    }

    private func play(_ attempt: PlaybackAttempt) async {
        let media = item
        let compatibility = attempt.mode == .transcode
        do {
            let negotiated = try await model.client.playbackInfo(
                for: account, itemID: media.id, sourceID: attempt.sourceID,
                audioStreamIndex: attempt.audioIndex, subtitleStreamIndex: attempt.subtitleIndex,
                enableDirectPlay: attempt.mode == nil || attempt.mode == .directPlay,
                enableDirectStream: !compatibility, forceCompatibility: compatibility
            )
            try Task.checkCancellation()
            guard model.isCurrent(account) else { return }
            let excluded = attempt.mode.map { mode in Set(PlaybackMode.allCases.filter { $0 != mode }) } ?? []
            let route = try model.client.playbackRoute(
                for: account, itemID: media.id, info: negotiated, sourceID: attempt.sourceID,
                audioStreamIndex: attempt.audioIndex, subtitleStreamIndex: attempt.subtitleIndex,
                allowTranscode: compatibility, excludingModes: excluded
            )
            let key = AppModel.preferenceID(account.profile.id + "/" + media.id)
            let formatKey = AppModel.preferenceID(key + "/" + route.source.id)
            let video = route.source.videoStream
            let detection = VRSettings.detected(name: media.name, sourceName: route.source.name,
                                                width: video?.width, height: video?.height,
                                                video3DFormat: video?.video3DFormat ?? route.source.video3DFormat ?? media.video3DFormat,
                                                tags: media.tags ?? [])
            let automaticFormat = VRVideoFormat(settings: detection.settings)
            let manualFormat = VRVideoFormatPreferences.load(for: formatKey)
            var settings = VRPreferences.load(for: key) ?? detection.settings
            if settings.projection != (manualFormat ?? automaticFormat).projection {
                settings.yaw = 0
                settings.pitch = 0
            }
            automaticFormat.apply(to: &settings)
            let input = PlaybackInput(
                route: route, authorization: model.client.playbackAuthorization(for: account),
                resumeSeconds: attempt.position, settings: settings,
                waitForRequestedNativeTracks: route.mode == .directPlay && (attempt.audioIndex != nil || attempt.subtitleIndex != nil),
                allowsExternalMediaRedirects: model.allowsExternalMediaRedirects(for: account.profile.server),
                manualVRFormat: manualFormat, nameIndicatesUnsupportedProjection: detection.unsupportedProjection
            ) { event in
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
                    try await model.client.reportPlayback(for: account, itemID: media.id, route: route,
                                                          event: kind, positionTicks: PlaybackAttempt.ticks(seconds),
                                                          isPaused: paused, actualTracks: tracks)
                    if kind == .stop { await model.refreshAfterPlayback(account: account, itemID: media.id) }
                } catch let error as JellyfinError {
                    await model.recordReportFailure(error, account: account)
                } catch {
                    await model.recordReportFailure(nil, account: account)
                }
            }
            model.playbackReportIssue = nil
            compatibilityAttempt = nil
            let started = PlaybackAttempt(sourceID: route.source.id, audioIndex: attempt.audioIndex,
                                          subtitleIndex: attempt.subtitleIndex, position: attempt.position, mode: route.mode)
            playing = PlayerPresentation(title: media.name, mediaKey: key, formatKey: formatKey, input: input, attempt: started)
        } catch JellyfinError.transcodingRequired where !compatibility && !Task.isCancelled {
            compatibilityAttempt = attempt
            if attempt.mode == .remux {
                notice = "服务器未为此片源提供无损转封装。"
            } else {
                shouldConfirmConversion = true
            }
        } catch where !Task.isCancelled {
            model.handle(error, account: account)
            notice = arcMessage(error)
        } catch {}
    }
}

struct PlaybackAttempt {
    let sourceID: String?
    let audioIndex: Int?
    let subtitleIndex: Int?
    let position: Double
    let mode: PlaybackMode?

    func retry(mode: PlaybackMode?, position: Double? = nil, tracks: PlaybackTrackSelection? = nil) -> Self {
        Self(sourceID: sourceID, audioIndex: tracks?.audioStreamIndex ?? audioIndex,
             subtitleIndex: tracks?.subtitleStreamIndex ?? subtitleIndex,
             position: position ?? self.position, mode: mode)
    }

    static func ticks(_ seconds: Double) -> Int64 {
        Int64(min(31_536_000, max(0, seconds.isFinite ? seconds : 0)) * 10_000_000)
    }
}

struct PlayerPresentation: Identifiable {
    let id = UUID()
    let title: String
    let mediaKey: String
    let formatKey: String
    let input: PlaybackInput
    let attempt: PlaybackAttempt
}
