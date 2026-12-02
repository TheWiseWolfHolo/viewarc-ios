import SwiftUI
import UIKit
import ViewArcCore

@MainActor
struct MediaDetailsView: View {
    let model: AppModel
    let account: JellyfinAccount
    let initial: MediaItem
    var siblingEpisodes: [MediaItem] = []
    var autoplay = false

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
    @State private var pendingRetryItem: MediaItem?
    @State private var compatibilityItem: MediaItem?
    @State private var playOperation: Task<Void, Never>?
    @State private var changingFavorite = false
    @State private var playing: PlayerPresentation?
    @State private var loadedParts: (itemID: String, items: [MediaItem])?
    @State private var discoveredEpisodes: [MediaItem] = []
    @State private var related: [MediaItem] = []
    @State private var specials: [MediaItem] = []
    @State private var overviewExpanded = false
    @State private var didAutoplay = false

    private var item: MediaItem { detail ?? initial }
    private var sourceOptions: [MediaSourceInfo] { loadedSourceOptions ?? item.mediaSources ?? [] }
    private var source: MediaSourceInfo? {
        sourceOptions.first { $0.id == sourceID } ?? sourceOptions.first
    }
    private var resumeSeconds: Double { Double(item.positionTicks ?? 0) / 10_000_000 }
    private var preparingPlayback: Bool { playOperation != nil }
    private var favorite: Bool { model.userData.value(.favorite, item: item, account: account) }
    private var watched: Bool { model.userData.value(.watched, item: item, account: account) }
    private var partsItemID: String? {
        guard detail != nil else { return nil }
        if let sourceID, sourceID != item.id { return sourceID }
        return (item.partCount ?? 1) > 1 ? item.id : nil
    }

    private var partEntries: [PlaybackQueueItem] {
        guard let loadedParts, loadedParts.itemID == partsItemID, !loadedParts.items.isEmpty else { return [] }
        return PlaybackQueueItem.parts(main: item, sourceID: sourceID, additional: loadedParts.items)
    }

    private var queueItems: [PlaybackQueueItem] {
        let episodes = discoveredEpisodes.isEmpty ? siblingEpisodes : discoveredEpisodes
        var queue = PlaybackQueueItem.episodes(episodes)
        let parts = partEntries
        guard !parts.isEmpty else { return queue }
        guard let index = queue.firstIndex(where: { $0.id == item.id }) else { return parts }
        queue.replaceSubrange(index...index, with: parts)
        return queue
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                hero
                VStack(alignment: .leading, spacing: 18) {
                    metadataHeader

                    if item.isPlayable || source != nil {
                        playButtons
                        actionBar
                        if let source {
                            mediaOptions(source, sources: sourceOptions).disabled(preparingPlayback)
                        } else if sourceOptionsTask != nil {
                            ProgressView("正在读取音轨与字幕").font(.footnote)
                        }
                    } else if detail != nil || issue != nil {
                        Label("没有可播放的视频片源", systemImage: "film").font(.subheadline).foregroundStyle(.secondary)
                    } else {
                        ProgressView("正在读取片源")
                    }
                    if let issue {
                        Label(issue, systemImage: "exclamationmark.circle").font(.subheadline).foregroundStyle(ArcTheme.warning)
                        Button("重新载入详情") { Task { await reload(force: true) } }.frame(minHeight: 44)
                    }
                    partsShelf
                    if let overview = item.overview?.trimmingCharacters(in: .whitespacesAndNewlines), !overview.isEmpty {
                        DisclosureGroup("简介", isExpanded: $overviewExpanded) {
                            Text(overview).foregroundStyle(ArcTheme.textSecondary).lineSpacing(4)
                                .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding(.top, 8)
                        }
                    }
                    castShelf
                    chaptersShelf
                    streamDetails
                    relatedShelf("特别内容", entries: specials)
                    relatedShelf("相关推荐", entries: related)
                }.frame(maxWidth: 850, alignment: .leading).padding(20).frame(maxWidth: .infinity)
            }
        }
        .background(ArcPalette.background)
        .navigationBarTitleDisplayMode(.inline)
        .navigationDestination(for: MediaItem.self) { CatalogDestination(model: model, account: account, item: $0) }
        .task(id: model.libraryRevision) { await reload() }
        .task(id: initial.id) {
            if autoplay, !didAutoplay {
                didAutoplay = true
                beginPlayback(initialAttempt(at: resumeSeconds))
            }
            if !autoplay { loadSourceOptions() }
        }
        .task(id: detail?.id) { if detail != nil { await loadSupplemental() } }
        .task(id: partsItemID) { await loadAdditionalParts(for: partsItemID) }
        .refreshable {
            await reload(force: true)
            await loadAdditionalParts(for: partsItemID)
            await loadSupplemental()
        }
        .onDisappear {
            playOperation?.cancel()
            sourceOptionsTask?.cancel()
        }
        .onChange(of: audioIndex) { _, _ in compatibilityAttempt = nil }
        .onChange(of: subtitleIndex) { _, _ in compatibilityAttempt = nil }
        .fullScreenCover(item: $playing, onDismiss: retryAfterClosing) { presentation in
            PlayerScreen(model: model, account: account, initialPresentation: presentation, queueItems: queueItems, onRetry: { active, position, tracks in
                pendingRetryItem = active.item
                pendingRetry = active.attempt.retry(mode: active.input.route.mode, position: position, tracks: tracks)
            }, onCompatibility: { active, position, tracks in
                compatibilityItem = active.item
                compatibilityAttempt = active.attempt.retry(mode: nil, position: position, tracks: tracks)
            })
        }
        .alert("允许 Jellyfin 转码？", isPresented: $shouldConfirmConversion, presenting: compatibilityAttempt) { attempt in
            Button("允许本次转码") { beginPlayback(attempt.retry(mode: .transcode), media: compatibilityItem) }
            Button("取消", role: .cancel) {}
        } message: { _ in
            Text("Jellyfin 将重新编码为 H.264／AAC，输出最高 3840 × 2160、30 帧／秒，按 20 Mbps 上限协商。高分辨率片源可能降低画质。")
        }
        .alert("影片", isPresented: .init(get: { notice != nil }, set: { if !$0 { notice = nil } })) {
            Button("好", role: .cancel) { notice = nil }
        } message: { Text(notice ?? "") }
    }

    private var hero: some View {
        let height: CGFloat = UIDevice.current.userInterfaceIdiom == .pad ? 420 : 310
        return GeometryReader { proxy in
            let ratio = max(1, proxy.size.width / max(1, proxy.size.height))
            ZStack(alignment: .bottomLeading) {
                MediaArtwork(model: model, account: account, item: item, width: 1280, ratio: ratio,
                             preferred: [.backdrop, .thumb, .primary])
                ArcTheme.heroBackdropScrim
                VStack(alignment: .leading, spacing: 6) {
                    if !item.images(preferred: [.logo]).isEmpty {
                        MediaArtwork(model: model, account: account, item: item, width: 512, ratio: 4,
                                     preferred: [.logo], fit: true).frame(maxWidth: 270, maxHeight: 68)
                    } else {
                        Text(item.name).font(.system(size: UIDevice.current.userInterfaceIdiom == .pad ? 34 : 28, weight: .bold))
                            .tracking(-0.3).accessibilityAddTraits(.isHeader)
                    }
                }.padding(20)
            }
        }
        .frame(height: height)
    }

    private var metadataHeader: some View {
        VStack(alignment: .leading, spacing: 8) {
            let score = item.communityRating.map { String(format: "%.1f 分", $0) }
            let end: String? = item.runtimeTicks.flatMap { ticks in
                let seconds = max(0, Double(ticks) / 1e7 - resumeSeconds)
                guard seconds > 0, seconds < 86_400 else { return nil }
                return "约 " + Date().addingTimeInterval(seconds).formatted(date: .omitted, time: .shortened) + " 结束"
            }
            let fields = [item.productionYear.map { String($0) }, runtime, end, score, item.officialRating].compactMap { $0 }
            if !fields.isEmpty { Text(fields.joined(separator: " · ")).font(.subheadline).monospacedDigit().foregroundStyle(ArcTheme.textSecondary) }
            if let video = source?.videoStream {
                ScrollView(.horizontal) {
                    HStack(spacing: 6) {
                        let format = VRSettings.detected(name: item.name, sourceName: source?.name, width: video.width, height: video.height,
                                                         video3DFormat: video.video3DFormat ?? source?.video3DFormat ?? item.video3DFormat,
                                                         tags: item.tags ?? []).settings
                        if format.usesMetal { ArcBadge(title: format.projection == .flat ? "3D" : format.projection.title, isVR: true) }
                        if let width = video.width, width >= 3840 { ArcBadge(title: width >= 7680 ? "8K" : "4K") }
                        if let range = video.videoRangeType, !range.isEmpty, range != "SDR" { ArcBadge(title: range.uppercased()) }
                        if let fps = video.averageFrameRate, fps.isFinite, fps >= 1, fps <= 240 { ArcBadge(title: "\(Int(fps.rounded())) FPS") }
                        if let codec = video.codec { ArcBadge(title: codec.uppercased()) }
                        if source?.subtitleStreams.contains(where: { ["zho", "chi", "zh"].contains($0.language?.lowercased() ?? "") }) == true { ArcBadge(title: "中字") }
                    }
                }.scrollIndicators(.hidden)
            }
            let labels = Set(item.genres + visibleMediaTags(item.tags ?? [])).sorted()
            if !labels.isEmpty {
                ScrollView(.horizontal) {
                    HStack(spacing: 6) {
                        ForEach(labels.prefix(12), id: \.self) { label in
                            ArcFilterPill(title: label) { model.requestedSearch = label; model.requestedTab = "search" }
                        }
                    }
                }.scrollIndicators(.hidden)
            }
        }
    }

    private var actionBar: some View {
        HStack(spacing: 8) {
            detailAction("从头播放", symbol: "arrow.counterclockwise") { beginPlayback(initialAttempt(at: 0)) }
            detailAction(favorite ? "已收藏" : "收藏", symbol: favorite ? "heart.fill" : "heart") { change(.favorite, !favorite) }
            detailAction(watched ? "已观看" : "标记已看", symbol: watched ? "checkmark.circle.fill" : "checkmark.circle") { change(.watched, !watched) }
            Menu {
                CatalogItemActions(model: model, account: account, item: item)
                if !item.externalURLs.isEmpty {
                    ForEach(item.externalURLs.filter { $0.url?.hasPrefix("https://") == true }, id: \.self) { link in
                        if let raw = link.url, let url = URL(string: raw) { Link(link.name ?? "查看外部资料", destination: url) }
                    }
                }
            } label: {
                VStack(spacing: 4) { Image(systemName: "ellipsis"); Text("更多").font(.caption) }.frame(minWidth: 44, minHeight: 44)
            }
            .frame(maxWidth: .infinity)
        }.buttonStyle(.plain).disabled(preparingPlayback)
    }

    private func detailAction(_ title: String, symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 4) { Image(systemName: symbol); Text(title).font(.caption).lineLimit(1) }
                .frame(maxWidth: .infinity, minHeight: 44).contentShape(Rectangle())
        }
    }

    @ViewBuilder private var partsShelf: some View {
        let entries = partEntries
        if !entries.isEmpty {
            ArcSectionHeader(title: "分段影片")
            ScrollView(.horizontal) {
                LazyHStack(spacing: 12) {
                    ForEach(entries) { entry in
                        Button {
                            let seconds = Double(entry.item.positionTicks ?? 0) / 10_000_000
                            let attempt = entry.id == item.id ? initialAttempt(at: seconds)
                                : PlaybackAttempt(sourceID: nil, audioIndex: nil, subtitleIndex: nil, position: seconds, mode: nil)
                            beginPlayback(attempt, media: entry.item)
                        } label: {
                            ArcContinueCard(title: entry.subtitle ?? entry.title,
                                            remaining: entry.item.runtimeTicks.map { "\($0 / 600_000_000) 分钟" },
                                            progress: Double(entry.item.positionTicks ?? 0) / Double(max(1, entry.item.runtimeTicks ?? 1))) {
                                MediaArtwork(model: model, account: account, item: entry.item, ratio: 16 / 9,
                                             preferred: [.thumb, .backdrop, .primary])
                            }.frame(width: 174)
                        }.buttonStyle(.plain)
                    }
                }
            }.scrollIndicators(.hidden)
        }
    }

    @ViewBuilder private var castShelf: some View {
        if !item.people.isEmpty {
            ArcSectionHeader(title: "演职员")
            ScrollView(.horizontal) {
                LazyHStack(alignment: .top, spacing: 16) {
                    ForEach(item.people.prefix(24)) { person in
                        NavigationLink {
                            PersonDetailView(model: model, account: account, personID: person.id, name: person.name)
                        } label: {
                            VStack(spacing: 6) {
                                PersonPortrait(client: model.client, account: account, person: person)
                                Text(person.name).font(.caption.weight(.semibold)).lineLimit(2)
                                if let role = person.role { Text(role).font(.caption2).foregroundStyle(ArcTheme.textSecondary).lineLimit(1) }
                            }.frame(width: 76)
                        }.buttonStyle(.plain)
                    }
                }
            }.scrollIndicators(.hidden)
        }
    }

    @ViewBuilder private var chaptersShelf: some View {
        if !item.chapters.isEmpty {
            ArcSectionHeader(title: "章节")
            ScrollView(.horizontal) {
                HStack(spacing: 8) {
                    ForEach(Array(item.chapters.enumerated()), id: \.offset) { index, chapter in
                        Button {
                            beginPlayback(initialAttempt(at: Double(chapter.startPositionTicks) / 1e7))
                        } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                ChapterArtwork(client: model.client, account: account, itemID: item.id, index: index, tag: chapter.imageTag)
                                Text(chapter.name ?? "第 \(index + 1) 章").lineLimit(1).font(.caption)
                                Text(arcTime(Double(chapter.startPositionTicks) / 1e7)).font(ArcTheme.timecode)
                                    .foregroundStyle(ArcTheme.textSecondary)
                            }.frame(width: 120)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }.scrollIndicators(.hidden)
        }
    }

    @ViewBuilder private var streamDetails: some View {
        if let source {
            DisclosureGroup("媒体与流信息") {
                VStack(alignment: .leading, spacing: 8) {
                    if let container = source.container { LabeledContent("容器", value: container.uppercased()) }
                    if let size = source.size, size > 0 { LabeledContent("文件大小", value: ByteCountFormatter.string(fromByteCount: size, countStyle: .file)) }
                    if let video = source.videoStream, let width = video.width, let height = video.height { LabeledContent("分辨率", value: "\(width) × \(height)") }
                    if let bitrate = source.bitrate { LabeledContent("码率", value: String(format: "%.1f Mbps", Double(bitrate) / 1e6)) }
                }.monospacedDigit().font(.subheadline).padding(.vertical, 8)
            }
            .padding(12).background(ArcTheme.surfaceCard, in: .rect(cornerRadius: 12))
        }
    }

    @ViewBuilder private func relatedShelf(_ title: String, entries: [MediaItem]) -> some View {
        if !entries.isEmpty {
            ArcSectionHeader(title: title)
            ScrollView(.horizontal) {
                LazyHStack(spacing: 12) {
                    ForEach(entries, id: \.id) { entry in
                        NavigationLink(value: entry) {
                            MediaCard(model: model, account: account, item: entry, ratio: 2 / 3).frame(width: 110)
                        }.buttonStyle(.plain)
                    }
                }
            }.scrollIndicators(.hidden)
        }
    }

    private var playButtons: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button { beginPlayback(initialAttempt(at: resumeSeconds)) } label: {
                Label(resumeSeconds > 2 ? "继续观看" : "播放", systemImage: "play.fill")
            }
            .buttonStyle(ArcPrimaryButtonStyle())
            .overlay(alignment: .bottom) {
                if resumeSeconds > 2, let ticks = item.runtimeTicks, ticks > 0 {
                    GeometryReader { bounds in
                        let progress = min(1, max(0, resumeSeconds / (Double(ticks) / 1e7)))
                        Capsule().fill(ArcTheme.accent).frame(width: bounds.size.width * CGFloat(progress), height: 3)
                    }.frame(height: 3).padding(.horizontal, 6).padding(.bottom, 2).allowsHitTesting(false)
                }
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 18) { alternateButtons }
                VStack(alignment: .leading, spacing: 9) { alternateButtons }
            }.font(.subheadline)
            if preparingPlayback { ProgressView("正在准备播放").font(.subheadline) }
        }
        .disabled(preparingPlayback)
    }

    @ViewBuilder private var alternateButtons: some View {
        if resumeSeconds > 2 {
            Button("从头播放") { beginPlayback(initialAttempt(at: 0)) }
        }
        if let compatibilityAttempt {
            Button("尝试无损转封装") { beginPlayback(compatibilityAttempt.retry(mode: .remux), media: compatibilityItem) }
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
                        Text(versionTitle(entry)).tag(Optional(entry.id))
                    }
                }
            }
            if !source.audioStreams.isEmpty {
                Picker("音轨", selection: $audioIndex) {
                    Text("自动").tag(nil as Int?)
                    ForEach(source.audioStreams, id: \.index) { track in
                        Text(track.displayTitle ?? track.language ?? "音轨 \(track.index)").tag(Optional(track.index))
                    }
                }
            }
            if !source.subtitleStreams.isEmpty {
                Picker("字幕", selection: $subtitleIndex) {
                    Text("自动").tag(nil as Int?)
                    Text("关闭").tag(Optional(-1))
                    ForEach(source.subtitleStreams, id: \.index) { track in
                        Text(SubtitleController.label(for: track)).tag(Optional(track.index))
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

    private func versionTitle(_ entry: MediaSourceInfo) -> String {
        let video = entry.videoStream
        let dimensions: String? = if let width = video?.width, let height = video?.height { "\(width)×\(height)" } else { nil }
        return [entry.name ?? entry.container?.uppercased() ?? "影片片源", dimensions,
                entry.bitrate.map { String(format: "%.1f Mbps", Double($0) / 1e6) },
                entry.size.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) }]
            .compactMap { $0 }.joined(separator: " · ")
    }

    private func change(_ field: UserDataStore.Field, _ value: Bool) {
        guard !changingFavorite else { return }
        changingFavorite = true
        Task {
            defer { changingFavorite = false }
            do {
                try await model.updateUserData(field, value: value, item: item, account: account)
                UINotificationFeedbackGenerator().notificationOccurred(.success)
            } catch is CancellationError { return }
            catch { notice = arcMessage(error) }
        }
    }

    private func loadSupplemental() async {
        let subject = item
        async let episodes = supplement {
            guard let series = subject.seriesID else { return [] }
            return try await model.client.episodes(for: account, seriesID: series, seasonID: nil)
        }
        async let similar = supplement {
            try await model.client.similar(for: account, itemID: subject.id, limit: 14)
        }
        async let features = supplement {
            guard (subject.specialFeatureCount ?? 0) > 0 else { return [] }
            return try await model.client.specialFeatures(for: account, itemID: subject.id)
        }
        let (newEpisodes, neighbors, extras) = await (episodes, similar, features)
        guard !Task.isCancelled, model.isCurrent(account) else { return }
        discoveredEpisodes = newEpisodes
        related = neighbors
        specials = extras
    }

    private func loadAdditionalParts(for id: String?) async {
        guard let id else { return }
        let items = await supplement { try await model.client.additionalParts(for: account, itemID: id) }
        guard !Task.isCancelled, model.isCurrent(account), id == partsItemID else { return }
        loadedParts = (id, items)
    }

    private func supplement(_ load: () async throws -> [MediaItem]) async -> [MediaItem] {
        do { return try await load() }
        catch is CancellationError { return [] }
        catch { model.handle(error, account: account); return [] }
    }

    private func initialAttempt(at position: Double) -> PlaybackAttempt {
        PlaybackAttempt(sourceID: sourceID, audioIndex: audioIndex, subtitleIndex: subtitleIndex,
                        position: position, mode: nil)
    }

    private func retryAfterClosing() {
        guard let pendingRetry else { return }
        self.pendingRetry = nil
        let media = pendingRetryItem
        pendingRetryItem = nil
        beginPlayback(pendingRetry, media: media)
    }

    private func beginPlayback(_ attempt: PlaybackAttempt, media: MediaItem? = nil) {
        guard playOperation == nil, playing == nil, model.isCurrent(account) else { return }
        let media = media ?? item
        playOperation = Task {
            defer { playOperation = nil }
            await play(attempt, media: media)
        }
    }

    private func play(_ attempt: PlaybackAttempt, media: MediaItem) async {
        let compatibility = attempt.mode == .transcode
        do {
            let title = partEntries.first { $0.id == media.id }?.title
            let prepared = try await PlaybackLaunchCoordinator(model: model, account: account).prepare(
                media, attempt: attempt, displayTitle: title
            )
            model.clearReportIssue()
            compatibilityAttempt = nil
            compatibilityItem = nil
            playing = prepared
        } catch JellyfinError.transcodingRequired where !compatibility && !Task.isCancelled {
            compatibilityAttempt = attempt
            compatibilityItem = media
            if attempt.mode == .remux { notice = "服务器未为此片源提供无损转封装。" }
            else { shouldConfirmConversion = true }
        } catch is CancellationError { return }
        catch {
            guard !Task.isCancelled else { return }
            model.handle(error, account: account)
            notice = arcMessage(error)
        }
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
    let item: MediaItem
}

private struct PersonPortrait: View {
    let client: JellyfinClient
    let account: JellyfinAccount
    let person: MediaPerson
    @State private var image: UIImage?

    var body: some View {
        ZStack {
            ArcTheme.surfaceCard
            if let image { Image(uiImage: image).resizable().scaledToFill() }
            else { Image(systemName: "person.fill").font(.title2).foregroundStyle(ArcTheme.textSecondary) }
        }
        .frame(width: 72, height: 72).clipShape(Circle()).accessibilityHidden(true)
        .task(id: person.id) {
            guard let tag = person.primaryImageTag else { return }
            do {
                let bytes = try await client.image(for: account, itemID: person.id, kind: .primary, tag: tag, width: 240)
                if !Task.isCancelled { image = UIImage(data: bytes) }
            } catch { return }
        }
    }
}

private struct ChapterArtwork: View {
    let client: JellyfinClient
    let account: JellyfinAccount
    let itemID: String
    let index: Int
    let tag: String?
    @State private var image: UIImage?

    var body: some View {
        ZStack {
            ArcTheme.surfaceCard
            if let image { Image(uiImage: image).resizable().scaledToFill() }
            else { Image(systemName: "film").foregroundStyle(ArcTheme.textSecondary) }
        }.frame(width: 120, height: 68).clipShape(.rect(cornerRadius: 8)).accessibilityHidden(true)
        .task(id: tag) {
            guard let tag else { return }
            do {
                let bytes = try await client.image(for: account, itemID: itemID, kind: .chapter, tag: tag, width: 240, index: index)
                if !Task.isCancelled { image = UIImage(data: bytes) }
            } catch { return }
        }
    }
}
