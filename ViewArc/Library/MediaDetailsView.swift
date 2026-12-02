import SwiftUI
import ViewArcCore

@MainActor
struct MediaDetailsView: View {
    let model: AppModel
    let account: JellyfinAccount
    let initial: MediaItem

    @State private var detail: MediaItem?
    @State private var info: PlaybackInfo?
    @State private var issue: String?
    @State private var notice: String?
    @State private var sourceID: String?
    @State private var audioIndex: Int?
    @State private var subtitleIndex: Int?
    @State private var shouldConfirmConversion = false
    @State private var showCompatibility = false
    @State private var changingFavorite = false
    @State private var preparingPlayback = false
    @State private var playing: PlayerPresentation?

    private var item: MediaItem { detail ?? initial }
    private var source: MediaSourceInfo? {
        info?.mediaSources.first { $0.id == sourceID } ?? info?.mediaSources.first
    }
    private var resumeSeconds: Double { Double(item.positionTicks ?? 0) / 10_000_000 }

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

                if let info, info.mediaSources.isEmpty {
                    Label("没有可播放的视频片源", systemImage: "film")
                        .font(.subheadline).foregroundStyle(.secondary)
                } else if item.isPlayable || source != nil {
                    playButtons
                    if let source, let info { mediaOptions(source, info: info).disabled(preparingPlayback) }
                } else if !item.isFolder, info != nil || issue != nil {
                    Label("没有可播放的视频片源", systemImage: "film")
                        .font(.subheadline).foregroundStyle(.secondary)
                } else {
                    ProgressView("正在读取片源")
                }

                if let issue {
                    VStack(alignment: .leading, spacing: 8) {
                        Label(issue, systemImage: "exclamationmark.circle").font(.subheadline)
                        Button("重新载入详情") { Task { await reload() } }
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
        .fullScreenCover(item: $playing) { presentation in
            PlayerScreen(model: model, presentation: presentation) {
                showCompatibility = true
            }
        }
        .confirmationDialog("允许 Jellyfin 转码？", isPresented: $shouldConfirmConversion, titleVisibility: .visible) {
            Button("允许本次转码") { Task { await play(resume: true, retry: .transcode) } }
        } message: {
            Text("服务器可能重新编码视频。高分辨率全景片源会增加服务器负载，也可能降低画质。")
        }
        .alert("影片", isPresented: .init(get: { notice != nil }, set: { if !$0 { notice = nil } })) {
            Button("好", role: .cancel) { notice = nil }
        } message: { Text(notice ?? "") }
    }

    private var playButtons: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button { Task { await play(resume: true) } } label: {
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
        .disabled(preparingPlayback || info?.mediaSources.isEmpty != false)
    }

    @ViewBuilder private var alternateButtons: some View {
        if resumeSeconds > 2 {
            Button("从头播放") { Task { await play(resume: false) } }
        }
        if showCompatibility {
            Button("尝试无损转封装") { Task { await play(resume: true, retry: .remux) } }
            Button("尝试兼容播放") { shouldConfirmConversion = true }
        }
    }

    private func mediaOptions(_ source: MediaSourceInfo, info: PlaybackInfo) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            if info.mediaSources.count > 1 {
                Picker("片源", selection: Binding(
                    get: { sourceID ?? source.id },
                    set: { sourceID = $0; audioIndex = nil; subtitleIndex = nil; showCompatibility = false }
                )) {
                    ForEach(info.mediaSources, id: \.id) { entry in
                        Text(entry.name ?? entry.container?.uppercased() ?? "影片片源").tag(entry.id)
                    }
                }
            }
            if source.audioStreams.count > 1 {
                Picker("串流音轨", selection: $audioIndex) {
                    Text("自动").tag(nil as Int?)
                    ForEach(source.audioStreams, id: \.index) { track in
                        Text(track.displayTitle ?? track.language ?? "音轨 \(track.index)").tag(Optional(track.index))
                    }
                }
            }
            if !source.subtitleStreams.isEmpty {
                Picker("串流字幕", selection: $subtitleIndex) {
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

    private func reload() async {
        issue = nil
        do {
            let loaded = try await model.client.item(for: account, id: initial.id)
            try Task.checkCancellation()
            detail = loaded
            let sources = try await model.client.playbackInfo(for: account, itemID: loaded.id, sourceID: nil)
            try Task.checkCancellation()
            info = sources
        } catch where !Task.isCancelled {
            model.handle(error, account: account)
            issue = arcMessage(error)
        } catch {}
    }

    private func toggleFavorite() async {
        guard !changingFavorite else { return }
        changingFavorite = true
        defer { changingFavorite = false }
        do {
            try await model.client.setFavorite(for: account, itemID: item.id, isFavorite: !item.isFavorite)
            detail = try await model.client.item(for: account, id: item.id)
        } catch {
            model.handle(error, account: account)
            notice = arcMessage(error)
        }
    }

    private func play(resume: Bool, retry: PlaybackMode? = nil) async {
        guard let info, !preparingPlayback else { return }
        preparingPlayback = true
        defer { preparingPlayback = false }
        do {
            let selectedAudio = audioIndex
            let selectedSubtitle = subtitleIndex
            let usesSelectedStreams = selectedAudio != nil || selectedSubtitle != nil
            let selectedSourceID = retry != nil || usesSelectedStreams ? source?.id : sourceID
            let position = resume ? resumeSeconds : 0
            let negotiated: PlaybackInfo
            if retry != nil || usesSelectedStreams {
                negotiated = try await model.client.playbackInfo(
                    for: account, itemID: item.id, sourceID: selectedSourceID,
                    audioStreamIndex: selectedAudio, subtitleStreamIndex: selectedSubtitle,
                    enableDirectPlay: retry == nil, enableDirectStream: retry != .transcode,
                    startPositionTicks: Int64(max(0, min(31_536_000, position)) * 10_000_000)
                )
            } else {
                negotiated = info
            }
            try Task.checkCancellation()
            guard model.isCurrent(account) else { return }
            var excluded: Set<PlaybackMode> = []
            if retry != nil { excluded.insert(.directPlay) }
            if retry == .transcode { excluded.insert(.remux) }
            let route = try model.client.playbackRoute(
                for: account, itemID: item.id, info: negotiated, sourceID: selectedSourceID,
                audioStreamIndex: selectedAudio, subtitleStreamIndex: selectedSubtitle,
                allowTranscode: retry == .transcode, excludingModes: excluded
            )
            let itemID = item.id
            let key = AppModel.preferenceID(account.profile.id + "/" + itemID)
            let video = route.source.videoStream
            var suggested = VRSettings.inferred(name: item.name, width: video?.width, height: video?.height)
            if let format = (route.source.video3DFormat ?? item.video3DFormat)?.lowercased() {
                switch format {
                case "fullsidebyside", "halfsidebyside": suggested.stereo = .sideBySide
                case "fulltopandbottom", "halftopandbottom": suggested.stereo = .topBottom
                default: break
                }
                if suggested.stereo != .mono {
                    if format.hasPrefix("full") { suggested.packing = .full }
                    if format.hasPrefix("half") { suggested.packing = .half }
                }
            }
            let input = PlaybackInput(
                route: route, authorization: model.client.playbackAuthorization(for: account),
                resumeSeconds: position, settings: VRPreferences.load(for: key) ?? suggested
            ) { event in
                let kind: ViewArcCore.PlaybackEvent
                let seconds: Double
                let paused: Bool
                switch event {
                case .started(let position, let isPaused): (kind, seconds, paused) = (.start, position, isPaused)
                case .progress(let position, let isPaused): (kind, seconds, paused) = (.progress, position, isPaused)
                case .stopped(let position): (kind, seconds, paused) = (.stop, position, true)
                }
                let ticks = Int64(min(31_536_000, max(0, seconds.isFinite ? seconds : 0)) * 10_000_000)
                do {
                    try await model.client.reportPlayback(for: account, itemID: itemID, route: route,
                                                          event: kind, positionTicks: ticks, isPaused: paused)
                    if kind == .stop { await model.refreshAfterPlayback(account: account) }
                } catch let error as JellyfinError {
                    await model.recordReportFailure(error, account: account)
                } catch {
                    await model.recordReportFailure(nil, account: account)
                }
            }
            model.playbackReportIssue = nil
            playing = PlayerPresentation(title: item.name, mediaKey: key, input: input)
        } catch JellyfinError.transcodingRequired where retry != .transcode {
            showCompatibility = true
            if retry == .remux {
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

struct PlayerPresentation: Identifiable {
    let id = UUID()
    let title: String
    let mediaKey: String
    let input: PlaybackInput
}
