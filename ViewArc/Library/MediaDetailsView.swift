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
    var autoplayFromBeginning = false
    var dialogueAttempt: PlaybackAttempt?

    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.colorScheme) private var colorScheme
    @State private var detail: MediaItem?
    @State private var detailRequest: UUID?
    @State private var loadedSourceOptions: [MediaSourceInfo]?
    @State private var sourceOptionsRequest: UUID?
    @State private var issue: String?
    @State private var notice: String?
    @State private var sourceID: String?
    @State private var audioIndex: Int?
    @State private var subtitleIndex: Int?
    @State private var shouldConfirmConversion = false
    @State private var compatibilityAttempt: PlaybackAttempt?
    @State private var pendingRetry: PlaybackAttempt?
    @State private var pendingRetryItem: MediaItem?
    @State private var pendingRetryPart: PlaybackQueueItem.PartContext?
    @State private var compatibilityItem: MediaItem?
    @State private var compatibilityPart: PlaybackQueueItem.PartContext?
    @State private var playOperation: Task<Void, Never>?
    @State private var playing: PlayerPresentation?
    @State private var loadedParts: (itemID: String, items: [MediaItem])?
    @State private var episodeQueue: [PlaybackQueueItem] = []
    @State private var related: [MediaItem] = []
    @State private var specials: [MediaItem] = []
    @State private var overviewExpanded = false
    @State private var didAutoplay = false
    @State private var hasHeroLogo = false
    @State private var scrolledPastHero = false
    @State private var viewportHeight: CGFloat = 844
    @State private var detectedVRBadge: String?

    private struct VRDetectionKey: Hashable {
        let itemID: String
        let name: String
        let sourceID: String?
        let sourceName: String?
        let width: Int?
        let height: Int?
        let video3DFormat: String?
        let tags: [String]
    }

    private var regularWidth: Bool { ArcLayout.isRegularWidth(horizontalSizeClass) }
    private var item: MediaItem { detail ?? initial }
    private var sourceOptions: [MediaSourceInfo] { loadedSourceOptions ?? item.mediaSources ?? [] }
    private var source: MediaSourceInfo? {
        let sources = sourceOptions
        if let sourceID { return sources.first { $0.id == sourceID } ?? sources.first }
        if sources.count > 1, position(for: item) > 0 {
            let key = AppModel.preferenceID(account.profile.id + "/" + item.id)
            if let id = ViewingChoices.previousVersion(media: key, in: sources) { return sources.first { $0.id == id } }
        }
        return sources.first
    }
    private var vrDetectionKey: VRDetectionKey {
        let video = source?.videoStream
        return VRDetectionKey(
            itemID: item.id,
            name: item.name,
            sourceID: source?.id,
            sourceName: source?.name,
            width: video?.width,
            height: video?.height,
            video3DFormat: video?.video3DFormat ?? source?.video3DFormat ?? item.video3DFormat,
            tags: item.tags ?? []
        )
    }
    private var resumePart: PlaybackQueueItem? { partEntries.first { position(for: $0.item) > 0 } }
    private var resumeItem: MediaItem { resumePart?.item ?? item }
    private var resumeSeconds: Double { position(for: resumeItem) }
    private var hasResume: Bool { resumeSeconds > 0 }
    private var preparingPlayback: Bool { playOperation != nil }
    private var waitingForAutoplay: Bool { autoplay && !didAutoplay }
    private var favorite: Bool { model.userData.value(.favorite, item: item, account: account) }
    private var watched: Bool { model.userData.value(.watched, item: item, account: account) }
    private var heroHeight: CGFloat {
        ArcLayout.heroHeight(regularWidth: regularWidth, compactHeight: verticalSizeClass == .compact, viewportHeight: viewportHeight)
    }
    private var externalLinks: [MediaExternalLink] {
        item.externalURLs.filter { $0.url?.hasPrefix("https://") == true }
    }
    private var partsItemID: String? {
        PlaybackQueueItem.partsOwnerID(for: item, sourceID: source?.id)
    }

    private var partEntries: [PlaybackQueueItem] {
        guard let loadedParts, loadedParts.itemID == partsItemID, !loadedParts.items.isEmpty else { return [] }
        return PlaybackQueueItem.parts(main: item, sourceID: source?.id, partsItemID: loadedParts.itemID, additional: loadedParts.items)
    }

    private var queueItems: [PlaybackQueueItem] {
        var queue = episodeQueue.isEmpty ? PlaybackQueueItem.episodes(siblingEpisodes) : episodeQueue
        let parts = partEntries
        guard !parts.isEmpty else { return queue }
        guard let index = queue.firstIndex(where: { $0.id == item.id }) else { return parts }
        queue.replaceSubrange(index...index, with: parts)
        return queue
    }

    private var detailPage: some View {
        let height = heroHeight
        return ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                hero
                VStack(alignment: .leading, spacing: 20) {
                    metadataHeader

                    if item.isPlayable || source != nil {
                        playbackActions
                        secondaryActions
                        if let compatibilityAttempt {
                            ViewThatFits(in: .horizontal) {
                                HStack(spacing: 8) { compatibilityButtons(compatibilityAttempt) }
                                VStack(alignment: .leading, spacing: 8) { compatibilityButtons(compatibilityAttempt) }
                            }.disabled(preparingPlayback)
                        }
                        if let source {
                            mediaOptions(source, sources: sourceOptions).disabled(preparingPlayback || waitingForAutoplay)
                        } else if sourceOptionsRequest != nil {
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
                        MediaSynopsis(text: overview, expanded: $overviewExpanded)
                    }
                    CastShelf(model: model, account: account, people: item.people)
                    chaptersShelf
                    catalogLinks
                    streamDetails
                    relatedShelf("特别内容", entries: specials)
                    relatedShelf("相关推荐", entries: related)
                }.frame(maxWidth: 850, alignment: .leading)
                    .padding(.horizontal, ArcLayout.pageInset(regularWidth: regularWidth))
                    .padding(.bottom, 24).frame(maxWidth: .infinity)
            }
        }
        .background(ArcPalette.background)
        .ignoresSafeArea(.container, edges: .top)
        .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { if $0.isFinite && $0 > 0 { viewportHeight = $0 } }
        .onScrollGeometryChange(for: Bool.self) { geometry in
            geometry.contentOffset.y + geometry.contentInsets.top > height * 0.7
        } action: { _, visible in
            withAnimation(.easeOut(duration: 0.2)) { scrolledPastHero = visible }
        }
        .navigationTitle(scrolledPastHero ? item.name : "")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.visible, for: .navigationBar)
        .toolbarBackground(.ultraThinMaterial, for: .navigationBar)
        .toolbarBackground(scrolledPastHero ? .visible : .hidden, for: .navigationBar)
    }

    private var loadedDetailPage: some View {
        detailPage
            .task(id: model.libraryRevision) {
                guard !waitingForAutoplay else { return }
                await reload()
                if !autoplay { await loadSourceOptions() }
            }
            .task(id: initial.id) {
                guard waitingForAutoplay, model.isCurrent(account) else { return }
                if let dialogueAttempt {
                    detail = initial
                    sourceID = dialogueAttempt.sourceID
                    didAutoplay = true
                    beginPlayback(dialogueAttempt)
                    return
                }
                // 已知单文件可以直接请求播放信息。分段和信息不全的条目仍先解析片段续播。
                let immediate = initial.isPlayable && initial.partCount == 1 && partsItemID == nil
                    && (autoplayFromBeginning || initial.userData != nil)
                if !immediate { await reload() }
                guard !Task.isCancelled, model.isCurrent(account) else { return }
                if let targetPartsID = partsItemID {
                    await loadAdditionalParts(for: targetPartsID)
                }
                guard !Task.isCancelled, model.isCurrent(account) else { return }
                didAutoplay = true
                if autoplayFromBeginning { startFromBeginning() }
                else { startFromResume() }
                if immediate { await reload() }
            }
            .task(id: detail?.id) { if detail != nil { await loadSupplemental() } }
            .task(id: partsItemID) {
                guard !waitingForAutoplay else { return }
                await loadAdditionalParts(for: partsItemID)
            }
            .task(id: model.playbackUpdates) {
                guard !waitingForAutoplay, let update = model.playbackUpdates, update.isConfirmed, update.accountID == account.profile.id,
                      update.contains(initial.id) || partEntries.contains(where: { update.contains($0.id) }) else { return }
                async let title: Void = reload(force: true)
                async let parts: Void = loadAdditionalParts(for: partsItemID, force: true)
                _ = await (title, parts)
            }
            .refreshable {
                guard !waitingForAutoplay else { return }
                await reload(force: true)
                async let sources: Void = loadSourceOptions(force: true)
                async let parts: Void = loadAdditionalParts(for: partsItemID, force: true)
                async let extras: Void = loadSupplemental()
                _ = await (sources, parts, extras)
            }
            .onDisappear { playOperation?.cancel() }
            .onChange(of: audioIndex) { _, _ in compatibilityAttempt = nil }
            .onChange(of: subtitleIndex) { _, _ in compatibilityAttempt = nil }
            .onChange(of: vrDetectionKey, initial: true) { _, key in
                guard key.width != nil || key.height != nil || key.video3DFormat != nil || !key.tags.isEmpty else {
                    detectedVRBadge = nil
                    return
                }
                let format = VRSettings.detected(
                    name: key.name,
                    sourceName: key.sourceName,
                    width: key.width,
                    height: key.height,
                    video3DFormat: key.video3DFormat,
                    tags: key.tags
                ).settings
                detectedVRBadge = format.usesMetal ? (format.projection == .flat ? "3D" : format.projection.title) : nil
            }
    }

    var body: some View {
        loadedDetailPage
            .fullScreenCover(item: $playing, onDismiss: retryAfterClosing) { presentation in
                PlayerScreen(model: model, account: account, initialPresentation: presentation, queueItems: queueItems, detail: detail, onRetry: { active, position, tracks in
                    pendingRetryItem = active.item
                    pendingRetryPart = active.partContext
                    pendingRetry = active.attempt.retry(mode: active.input.route.mode, position: position, tracks: tracks)
                }, onCompatibility: { active, position, tracks in
                    compatibilityItem = active.item
                    compatibilityPart = active.partContext
                    compatibilityAttempt = active.attempt.retry(mode: nil, position: position, tracks: tracks)
                })
            }
            .alert("允许本次转码？", isPresented: $shouldConfirmConversion, presenting: compatibilityAttempt) { attempt in
                Button("转码并播放") { beginPlayback(attempt.retry(mode: .transcode), media: compatibilityItem, part: compatibilityPart) }
                Button("取消", role: .cancel) {}
            } message: { _ in
                Text("Jellyfin 会转换视频格式，画质可能降低。")
            }
            .alert("影片", isPresented: .init(get: { notice != nil }, set: { if !$0 { notice = nil } })) {
                Button("好", role: .cancel) { notice = nil }
            } message: { Text(notice ?? "") }
    }

    private var hero: some View {
        let hasLogoTag = !item.images(preferred: [.logo]).isEmpty
        return ArcDetailHero(model: model, account: account, item: item, height: heroHeight, columnWidth: 850) {
            ZStack(alignment: .bottomLeading) {
                if hasLogoTag {
                    MediaArtwork(model: model, account: account, item: item, width: 512, ratio: 4,
                                 preferred: [.logo], fit: true, rounded: false,
                                 onImageAvailability: { hasHeroLogo = $0 })
                        .frame(maxWidth: 224, maxHeight: hasHeroLogo ? 56 : 0)
                }
                if !hasLogoTag || !hasHeroLogo {
                    Text(item.name).font(.title.bold()).lineLimit(2)
                }
            }
            .accessibilityElement(children: .ignore).accessibilityLabel(item.name).accessibilityAddTraits(.isHeader)
        }
    }

    private var metadataHeader: some View {
        let fields = [item.genres.first, item.productionYear.map { String($0) }, item.catalogDuration,
                      item.catalogRating.map { "★ \($0)" }].compactMap { $0 }
        return VStack(alignment: regularWidth ? .leading : .center, spacing: 10) {
            if !fields.isEmpty {
                Text(fields.joined(separator: " · "))
                    .font(.footnote.monospacedDigit()).foregroundStyle(ArcTheme.textSecondary).lineLimit(1)
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 6) { technicalBadges }
                ScrollView(.horizontal) { HStack(spacing: 6) { technicalBadges } }.scrollIndicators(.hidden)
            }
        }
        .frame(maxWidth: .infinity, alignment: regularWidth ? .leading : .center)
        .padding(.top, 2)
    }

    @ViewBuilder private var technicalBadges: some View {
        if let detectedVRBadge { ArcBadge(title: detectedVRBadge, isVR: true, style: .inline) }
        if let width = source?.videoStream?.width ?? item.width, width >= 3840 {
            ArcBadge(title: width >= 7680 ? "8K" : "4K", style: .inline)
        }
        if let video = source?.videoStream {
            if let range = video.videoRangeType, !range.isEmpty, range != "SDR" {
                ArcBadge(title: range.uppercased(), style: .inline)
            }
            if let fps = video.averageFrameRate, fps.isFinite, fps >= 1, fps <= 240 {
                ArcBadge(title: "\(Int(fps.rounded())) FPS", style: .inline)
            }
            if let codec = video.codec { ArcBadge(title: codec.uppercased(), style: .inline) }
        }
        if source?.subtitleStreams.contains(where: { CatalogSearchMatching.isChinese($0.language) }) == true {
            ArcBadge(title: "中字", style: .inline)
        }
        if let rating = item.officialRating { ArcBadge(title: rating, style: .inline) }
    }

    @ViewBuilder private var catalogLinks: some View {
        let genres = Array(Set(item.genres)).sorted()
        let tags = Array(Set(visibleMediaTags(item.tags ?? []))).sorted()
        let studios = Array(Set(item.studios.map(\.name))).sorted()
        if !genres.isEmpty || !tags.isEmpty || !studios.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                ArcSectionHeader(title: "标签与分类")
                ScrollView(.horizontal) {
                    HStack(spacing: 6) {
                        ForEach(genres.prefix(12), id: \.self) { genre in
                            ArcFilterPill(title: genre) { model.openSearch(.genre(genre)) }
                        }
                        ForEach(tags.prefix(12), id: \.self) { tag in
                            ArcFilterPill(title: tag) { model.openSearch(.tag(tag)) }
                        }
                        ForEach(studios.prefix(12), id: \.self) { studio in
                            ArcFilterPill(title: studio) { model.openSearch(.studio(studio)) }
                        }
                    }
                }.scrollIndicators(.hidden).scrollClipDisabled()
            }
        }
    }

    private var playbackActions: some View {
        VStack(spacing: 10) {
            Button(action: startFromResume) {
                if preparingPlayback || waitingForAutoplay {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small).tint(ArcTheme.ctaForeground).accessibilityHidden(true)
                        Text(preparingPlayback ? "正在准备播放" : "正在读取影片信息")
                    }
                    .lineLimit(1).minimumScaleFactor(0.75)
                } else {
                    Label(hasResume ? "继续观看" : "播放", systemImage: "play.fill")
                        .lineLimit(1).minimumScaleFactor(0.75).padding(.horizontal, 16)
                }
            }
            .buttonStyle(ArcPrimaryButtonStyle())
            if hasResume, let ticks = resumeItem.runtimeTicks, ticks > 0 {
                let position = model.userData.positionTicks(for: resumeItem, account: account)
                HStack(spacing: 10) {
                    ArcHairlineProgress(value: resumeSeconds / (Double(ticks) / 1e7))
                    if let remaining = catalogRemainingTime(runtimeTicks: ticks, positionTicks: position) {
                        Text(remaining).font(.caption.monospacedDigit()).foregroundStyle(ArcTheme.textSecondary).fixedSize()
                    }
                }
            }
        }
        .frame(maxWidth: regularWidth ? 360 : .infinity)
        .frame(maxWidth: .infinity, alignment: regularWidth ? .leading : .center)
        .disabled(preparingPlayback || waitingForAutoplay)
    }

    private var secondaryActions: some View {
        HStack(spacing: 0) {
            if hasResume {
                Button(action: startFromBeginning) {
                    CatalogActionTile(title: "从头播放", symbol: "gobackward")
                }.buttonStyle(ArcSpringPressStyle())
            }
            Button { change(.favorite, !favorite) } label: {
                CatalogActionTile(title: favorite ? "已收藏" : "收藏", symbol: favorite ? "heart.fill" : "heart",
                                  tint: favorite ? ArcTheme.favorite : ArcTheme.textPrimary)
                    .symbolEffect(.bounce, value: favorite)
            }
            .buttonStyle(ArcSpringPressStyle())
            .disabled(model.userData.isPending(.favorite, item: item, account: account))
            Button { change(.watched, !watched) } label: {
                CatalogActionTile(title: watched ? "已观看" : "标记已看", symbol: watched ? "checkmark.circle.fill" : "checkmark.circle",
                                  tint: watched ? ArcTheme.watched : ArcTheme.textPrimary)
            }
            .buttonStyle(ArcSpringPressStyle())
            .disabled(model.userData.isPending(.watched, item: item, account: account))
            if !externalLinks.isEmpty {
                Menu {
                    ForEach(externalLinks, id: \.self) { link in
                        if let raw = link.url, let url = URL(string: raw) {
                            Link(link.name ?? "查看外部资料", destination: url)
                        }
                    }
                } label: {
                    CatalogActionTile(title: "资料", symbol: "link")
                }.buttonStyle(ArcSpringPressStyle())
            }
        }
        .frame(maxWidth: regularWidth ? 360 : .infinity)
        .frame(maxWidth: .infinity, alignment: regularWidth ? .leading : .center)
        .disabled(preparingPlayback || waitingForAutoplay)
    }

    @ViewBuilder private var partsShelf: some View {
        let entries = partEntries
        if !entries.isEmpty {
            let resumeID = resumePart?.id
            ArcSectionHeader(title: "分段影片")
            ScrollView(.horizontal) {
                LazyHStack(alignment: .top, spacing: 12) {
                    ForEach(entries) { entry in
                        let seconds = position(for: entry.item)
                        let duration = entry.item.runtimeTicks.flatMap { $0 > 0 ? Double($0) / 10_000_000 : nil }
                        Button {
                            let attempt = entry.id == item.id ? initialAttempt(at: seconds)
                                : PlaybackAttempt(sourceID: entry.sourceID, audioIndex: nil, subtitleIndex: nil, position: seconds, mode: nil)
                            beginPlayback(attempt, media: entry.item, part: entry.partContext)
                        } label: {
                            let shape = RoundedRectangle(cornerRadius: ArcRadius.md, style: .continuous)
                            MediaArtwork(model: model, account: account, item: entry.item, width: 400, ratio: 16 / 9,
                                         preferred: [.thumb, .backdrop, .primary], cornerRadius: ArcRadius.md)
                                .overlay(alignment: .topLeading) {
                                    ArcBadge(title: entry.subtitle ?? entry.title).padding(7)
                                }
                                .overlay(alignment: .bottom) {
                                    VStack(alignment: .trailing, spacing: 5) {
                                        if let duration {
                                            Text(arcTime(duration)).font(ArcTheme.timecode)
                                                .padding(.horizontal, 5).padding(.vertical, 3)
                                                .background(.black.opacity(0.68), in: RoundedRectangle(cornerRadius: ArcRadius.xs, style: .continuous))
                                            if seconds > 0 { ArcHairlineProgress(value: seconds / duration, onDarkMedia: true) }
                                        }
                                    }.frame(maxWidth: .infinity, alignment: .trailing).padding(7)
                                }
                                .foregroundStyle(.white)
                                .overlay { if resumeID == entry.id { shape.strokeBorder(ArcTheme.accent, lineWidth: 1.5) } }
                                .frame(width: 196)
                        }.buttonStyle(ArcCardPressStyle())
                        .accessibilityLabel(entry.subtitle ?? entry.title)
                    }
                }.scrollTargetLayout()
            }.scrollTargetBehavior(.viewAligned(limitBehavior: .never)).scrollIndicators(.hidden).scrollClipDisabled()
        }
    }

    @ViewBuilder private var chaptersShelf: some View {
        if !item.chapters.isEmpty {
            ArcSectionHeader(title: "章节")
            ScrollView(.horizontal) {
                LazyHStack(spacing: 8) {
                    ForEach(Array(item.chapters.enumerated()), id: \.offset) { index, chapter in
                        Button {
                            beginPlayback(initialAttempt(at: Double(chapter.startPositionTicks) / 1e7))
                        } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                ChapterArtwork(model: model, account: account, itemID: item.id, index: index, tag: chapter.imageTag)
                                Text(chapter.name ?? "第 \(index + 1) 章").lineLimit(1).font(.caption).foregroundStyle(ArcTheme.textPrimary)
                                Text(arcTime(Double(chapter.startPositionTicks) / 1e7)).font(ArcTheme.timecode)
                                    .foregroundStyle(ArcTheme.textSecondary)
                            }.frame(width: 120)
                        }
                        .buttonStyle(ArcCardPressStyle())
                    }
                }.scrollTargetLayout()
            }.scrollTargetBehavior(.viewAligned(limitBehavior: .never)).scrollIndicators(.hidden).scrollClipDisabled()
        }
    }

    @ViewBuilder private var streamDetails: some View {
        if let source {
            DisclosureGroup("媒体与流信息") {
                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], alignment: .leading, spacing: 8) {
                    if let container = source.container { specification("容器", value: container.uppercased()) }
                    if let size = source.size, size > 0 { specification("文件大小", value: ByteCountFormatter.string(fromByteCount: size, countStyle: .file)) }
                    if let video = source.videoStream, let width = video.width, let height = video.height { specification("分辨率", value: "\(width) × \(height)") }
                    if let bitrate = source.bitrate { specification("码率", value: String(format: "%.1f Mbps", Double(bitrate) / 1e6)) }
                }.monospacedDigit().font(.subheadline).padding(.vertical, 8)
            }
            .font(.subheadline.weight(.semibold))
        }
    }

    private func specification(_ title: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption).foregroundStyle(ArcTheme.textSecondary)
            Text(value)
        }.accessibilityElement(children: .combine)
    }

    @ViewBuilder private func relatedShelf(_ title: String, entries: [MediaItem]) -> some View {
        if !entries.isEmpty {
            let cardWidth = ArcLayout.posterWidth(regularWidth: regularWidth)
            ArcSectionHeader(title: title)
            ScrollView(.horizontal) {
                LazyHStack(spacing: 12) {
                    ForEach(entries, id: \.id) { entry in
                        NavigationLink(value: entry) {
                            MediaCard(model: model, account: account, item: entry, ratio: 2 / 3, expectedWidth: Int(cardWidth))
                                .frame(width: cardWidth)
                        }.buttonStyle(ArcCardPressStyle())
                    }
                }.scrollTargetLayout()
            }.scrollTargetBehavior(.viewAligned(limitBehavior: .never)).scrollIndicators(.hidden).scrollClipDisabled()
        }
    }

    @ViewBuilder private func compatibilityButtons(_ attempt: PlaybackAttempt) -> some View {
        compatibilityButton("保持原画重试", symbol: "film") {
            beginPlayback(attempt.retry(mode: .remux), media: compatibilityItem, part: compatibilityPart)
        }
        compatibilityButton("兼容播放", symbol: "play.rectangle") { shouldConfirmConversion = true }
    }

    private func compatibilityButton(_ title: String, symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: symbol)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(ArcTheme.textPrimary)
                .padding(.horizontal, 12).frame(minHeight: 44)
                .background(ArcTheme.surfacePill, in: .rect(cornerRadius: ArcRadius.sm))
                .fixedSize(horizontal: true, vertical: false)
        }.buttonStyle(ArcSpringPressStyle())
    }

    @ViewBuilder private func mediaOptions(_ source: MediaSourceInfo, sources: [MediaSourceInfo]) -> some View {
        if sources.count > 1 || source.audioStreams.count > 1 || !source.subtitleStreams.isEmpty {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 22) { trackMenus(source, sources: sources) }
                ScrollView(.horizontal) { HStack(spacing: 22) { trackMenus(source, sources: sources) } }
                    .scrollIndicators(.hidden)
            }
            .frame(maxWidth: .infinity, alignment: regularWidth ? .leading : .center)
        }
    }

    @ViewBuilder private func trackMenus(_ source: MediaSourceInfo, sources: [MediaSourceInfo]) -> some View {
        let selectedSource: String = {
            guard let sourceID, let chosen = sources.first(where: { $0.id == sourceID }) else { return "自动" }
            return PlaybackLaunchCoordinator.versionTitle(chosen, for: item)
        }()
        let selectedAudio: String = {
            guard let audioIndex, let track = source.audioStreams.first(where: { $0.index == audioIndex }) else { return "自动" }
            return track.displayTitle ?? track.language ?? String(track.index)
        }()
        let selectedSubtitle: String = {
            guard let subtitleIndex else { return "自动" }
            if subtitleIndex == -1 { return "关闭" }
            if let track = source.subtitleStreams.first(where: { $0.index == subtitleIndex }) {
                return SubtitleController.label(for: track)
            }
            return String(subtitleIndex)
        }()
        if sources.count > 1 {
            Menu {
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
                    ForEach(Array(sources.enumerated()), id: \.element.id) { index, entry in
                        Text("\(index + 1) · \(PlaybackLaunchCoordinator.versionTitle(entry, for: item))").tag(Optional(entry.id))
                    }
                }
            } label: {
                optionLabel("片源 · \(selectedSource)", symbol: "rectangle.stack", selected: sourceID != nil)
            }.buttonStyle(ArcSpringPressStyle())
        }
        if source.audioStreams.count > 1 {
            Menu {
                Picker("音轨", selection: $audioIndex) {
                    Text("自动").tag(nil as Int?)
                    ForEach(source.audioStreams, id: \.index) { track in
                        Text(track.displayTitle ?? track.language ?? "音轨 \(track.index)").tag(Optional(track.index))
                    }
                }
            } label: {
                optionLabel("音轨 · \(selectedAudio)", symbol: "waveform", selected: audioIndex != nil)
            }.buttonStyle(ArcSpringPressStyle())
        }
        if !source.subtitleStreams.isEmpty {
            Menu {
                Picker("字幕", selection: $subtitleIndex) {
                    Text("自动").tag(nil as Int?)
                    Text("关闭").tag(Optional(-1))
                    ForEach(source.subtitleStreams, id: \.index) { track in
                        Text(SubtitleController.label(for: track)).tag(Optional(track.index))
                    }
                }
            } label: {
                optionLabel("字幕 · \(selectedSubtitle)", symbol: "captions.bubble", selected: subtitleIndex != nil)
            }.buttonStyle(ArcSpringPressStyle())
        }
    }

    private func optionLabel(_ title: String, symbol: String, selected: Bool) -> some View {
        HStack(spacing: 5) {
            Image(systemName: symbol).accessibilityHidden(true)
            Text(title).lineLimit(1)
            Image(systemName: "chevron.up.chevron.down").font(.caption2).accessibilityHidden(true)
        }
        .font(.footnote.weight(selected ? .semibold : .regular))
        .foregroundStyle(selected ? ArcTheme.textPrimary : ArcTheme.textSecondary)
        .frame(minHeight: 44).contentShape(Rectangle())
    }

    private func reload(force: Bool = false) async {
        guard !Task.isCancelled else { return }
        let request = UUID()
        detailRequest = request
        defer { if detailRequest == request { detailRequest = nil } }
        issue = nil
        if let snapshot = model.catalogCache.item(for: account.profile, id: initial.id) {
            detail = snapshot.value
            if !force, snapshot.isFresh { return }
        }
        do {
            let revision = model.userData.revision
            let loaded = try await model.client.item(for: account, id: initial.id)
            try Task.checkCancellation()
            guard model.isCurrent(account), detailRequest == request else { return }
            model.userData.reconcile(loaded, account: account, since: revision)
            model.catalogCache.storeItem(loaded, for: account.profile)
            detail = loaded
            if let sources = loaded.mediaSources, !sources.isEmpty { loadedSourceOptions = sources }
            if let sourceID, !sourceOptions.contains(where: { $0.id == sourceID }) {
                self.sourceID = nil
                audioIndex = nil
                subtitleIndex = nil
            }
        } catch where !Task.isCancelled {
            guard detailRequest == request else { return }
            model.handle(error, account: account)
            issue = arcMessage(error)
        } catch {}
    }

    private func loadSourceOptions(force: Bool = false) async {
        guard !Task.isCancelled, force || sourceOptions.isEmpty, force || sourceOptionsRequest == nil else { return }
        let request = UUID()
        sourceOptionsRequest = request
        defer { if sourceOptionsRequest == request { sourceOptionsRequest = nil } }
        do {
            let info = try await model.client.playbackInfo(for: account, itemID: initial.id)
            try Task.checkCancellation()
            guard model.isCurrent(account), sourceOptionsRequest == request else { return }
            if !info.mediaSources.isEmpty { loadedSourceOptions = info.mediaSources }
            if let sourceID, !sourceOptions.contains(where: { $0.id == sourceID }) {
                self.sourceID = nil
                audioIndex = nil
                subtitleIndex = nil
            }
        } catch where !Task.isCancelled {
            model.handle(error, account: account)
        } catch {}
    }

    private func position(for target: MediaItem) -> Double {
        guard !model.userData.value(.watched, item: target, account: account) else { return 0 }
        let ticks = model.userData.positionTicks(for: target, account: account) ?? 0
        return Double(max(0, ticks)) / 10_000_000
    }

    private func change(_ field: UserDataStore.Field, _ value: Bool) {
        let target = item
        guard !model.userData.isPending(field, item: target, account: account) else { return }
        Task {
            do {
                try await model.updateUserData(field, value: value, item: target, account: account)
                UINotificationFeedbackGenerator().notificationOccurred(.success)
            } catch is CancellationError { return }
            catch { notice = arcMessage(error) }
        }
    }

    private func loadSupplemental() async {
        let subject = item
        async let episodes = supplement {
            guard let series = subject.seriesID else { return [] }
            let list = CatalogSnapshotCache.SeriesList.episodes(seasonID: nil)
            if let cached = model.catalogCache.seriesList(list, for: account.profile, seriesID: series), cached.isFresh {
                return cached.value
            }
            return try await model.catalogCache.refreshSeriesList(list, for: account, seriesID: series, client: model.client)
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
        if !newEpisodes.isEmpty { episodeQueue = PlaybackQueueItem.episodes(newEpisodes) }
        related = neighbors
        specials = extras
    }

    private func loadAdditionalParts(for id: String?, force: Bool = false) async {
        guard let id else { return }
        let revision = model.userData.revision
        do {
            let items = try await model.catalogCache.additionalParts(for: account, itemID: id, client: model.client, force: force)
            guard !Task.isCancelled, model.isCurrent(account), id == partsItemID else { return }
            model.userData.reconcile(items, account: account, since: revision)
            loadedParts = (id, items)
        } catch where !Task.isCancelled {
            model.handle(error, account: account)
        } catch {}
    }

    private func supplement(_ load: @MainActor () async throws -> [MediaItem]) async -> [MediaItem] {
        do { return try await load() }
        catch is CancellationError { return [] }
        catch { model.handle(error, account: account); return [] }
    }

    private func initialAttempt(at position: Double) -> PlaybackAttempt {
        let pinned = audioIndex != nil || (subtitleIndex ?? -1) >= 0
        return PlaybackAttempt(sourceID: sourceID ?? (pinned ? source?.id : nil), audioIndex: audioIndex,
                               subtitleIndex: subtitleIndex, position: position, mode: nil)
    }

    private func retryAfterClosing() {
        guard let pendingRetry else { return }
        self.pendingRetry = nil
        let media = pendingRetryItem
        let part = pendingRetryPart
        pendingRetryItem = nil
        pendingRetryPart = nil
        beginPlayback(pendingRetry, media: media, part: part)
    }

    private func beginPlayback(_ attempt: PlaybackAttempt, media: MediaItem? = nil, part: PlaybackQueueItem.PartContext? = nil) {
        guard playOperation == nil, playing == nil, model.isCurrent(account) else { return }
        let media = media ?? item
        let entries = queueItems
        let part = part ?? entries.first(where: { $0.id == media.id })?.partContext
        let sources = media.id == item.id ? sourceOptions : []
        playOperation = Task {
            defer { playOperation = nil }
            await play(attempt, media: media, part: part, queue: entries, knownSources: sources)
        }
    }

    private func startFromBeginning() {
        beginPlayback(initialAttempt(at: 0))
    }

    private func startFromResume() {
        guard let part = resumePart, part.id != item.id else {
            beginPlayback(initialAttempt(at: resumeSeconds))
            return
        }
        let attempt = PlaybackAttempt(sourceID: part.sourceID, audioIndex: nil, subtitleIndex: nil,
                                      position: resumeSeconds, mode: nil)
        beginPlayback(attempt, media: part.item, part: part.partContext)
    }

    private func play(_ attempt: PlaybackAttempt, media: MediaItem, part: PlaybackQueueItem.PartContext?,
                      queue: [PlaybackQueueItem], knownSources: [MediaSourceInfo]) async {
        let compatibility = attempt.mode == .transcode
        do {
            let prepared = try await PlaybackLaunchCoordinator(model: model, account: account).prepare(
                media, attempt: attempt, queueItems: queue, partContext: part, knownSources: knownSources
            )
            compatibilityAttempt = nil
            compatibilityItem = nil
            compatibilityPart = nil
            playing = prepared
        } catch JellyfinError.transcodingRequired where !compatibility && !Task.isCancelled {
            compatibilityAttempt = attempt
            compatibilityItem = media
            compatibilityPart = part
            if attempt.mode == .remux { notice = "服务器无法保持原画播放此片源。" }
            else { shouldConfirmConversion = true }
        } catch is CancellationError { return }
        catch {
            guard !Task.isCancelled else { return }
            model.handle(error, account: account)
            notice = arcMessage(error)
        }
    }

}

private struct CatalogActionTile: View {
    let title: String
    let symbol: String
    var tint = ArcTheme.textPrimary

    var body: some View {
        VStack(spacing: 6) {
            Image(systemName: symbol).font(.title3).foregroundStyle(tint).frame(height: 24).accessibilityHidden(true)
            Text(title).font(.caption2).foregroundStyle(ArcTheme.textSecondary).lineLimit(1)
        }
        .frame(maxWidth: .infinity, minHeight: 52)
        .contentShape(Rectangle())
    }
}

struct CatalogActionCircle: View {
    let title: String
    let symbol: String
    var favorite = false

    var body: some View {
        Label(title, systemImage: symbol)
            .labelStyle(.iconOnly)
            .font(.system(size: 16, weight: .semibold))
            .foregroundStyle(favorite ? ArcTheme.favorite : ArcTheme.textPrimary)
            .frame(width: 44, height: 44)
            .background(ArcTheme.surfacePill, in: Circle())
            .contentShape(Circle())
    }
}

struct PlaybackAttempt {
    let sourceID: String?
    let audioIndex: Int?
    let subtitleIndex: Int?
    let position: Double
    let mode: PlaybackMode?
    var preciseStart = false

    func retry(mode: PlaybackMode?, position: Double? = nil, tracks: PlaybackTrackSelection? = nil) -> Self {
        Self(sourceID: sourceID, audioIndex: tracks?.audioStreamIndex ?? audioIndex,
             subtitleIndex: tracks?.subtitleStreamIndex ?? subtitleIndex,
             position: position ?? self.position, mode: mode, preciseStart: preciseStart)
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
    var input: PlaybackInput
    let attempt: PlaybackAttempt
    var item: MediaItem
    let queueItems: [PlaybackQueueItem]
    let partContext: PlaybackQueueItem.PartContext?
    let mediaSources: [MediaSourceInfo]
}

struct MediaSynopsis: View {
    let text: String
    @Binding var expanded: Bool
    @State private var fullHeight: CGFloat = 0
    @State private var visibleHeight: CGFloat = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            synopsisText.lineLimit(expanded ? nil : 3).textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { visibleHeight = $0 }
                .background(alignment: .topLeading) {
                    GeometryReader { proxy in
                        synopsisText.fixedSize(horizontal: false, vertical: true)
                            .frame(width: proxy.size.width, alignment: .topLeading)
                            .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { fullHeight = $0 }
                            .hidden().accessibilityHidden(true)
                    }
                }
                .mask {
                    if !expanded && fullHeight > visibleHeight + 1 {
                        LinearGradient(stops: [.init(color: .black, location: 0),
                                               .init(color: .black, location: 0.68),
                                               .init(color: .black.opacity(0.32), location: 1)],
                                       startPoint: .top, endPoint: .bottom)
                    } else {
                        Rectangle()
                    }
                }
            if expanded || fullHeight > visibleHeight + 1 {
                Button(expanded ? "收起简介" : "展开简介") {
                    withAnimation(.easeInOut(duration: 0.2)) { expanded.toggle() }
                }
                .font(.subheadline.weight(.semibold)).foregroundStyle(ArcTheme.textPrimary).frame(minHeight: 44)
            }
        }
    }

    private var synopsisText: some View {
        Text(text).font(.subheadline).foregroundStyle(ArcTheme.textSecondary).lineSpacing(4)
    }
}

struct ChapterArtwork: View {
    let model: AppModel
    let account: JellyfinAccount
    let itemID: String
    let index: Int
    let tag: String?
    var pointWidth: CGFloat = 120
    @Environment(\.displayScale) private var displayScale
    @State private var loaded: (request: Request, image: UIImage)?

    private struct Request: Hashable {
        let accountID: String
        let reference: ImageReference?
        let width: Int
    }

    private var reference: ImageReference? {
        tag.map { ImageReference(itemID: itemID, kind: .chapter, tag: $0, index: index) }
    }

    var body: some View {
        let reference = reference
        let width = Int(pointWidth * displayScale)
        let request = Request(accountID: account.profile.id, reference: reference, width: width)
        let cached = reference.flatMap { model.thumbnails.cachedImage(for: account, reference: $0, width: width) }
        let displayed = cached ?? (loaded?.request == request ? loaded?.image : nil)
        ZStack {
            ArcTheme.surfaceCard
            if let displayed { Image(uiImage: displayed).resizable().scaledToFill() }
            else { Image(systemName: "film").foregroundStyle(ArcTheme.textSecondary) }
        }.frame(width: pointWidth, height: (pointWidth * 9 / 16).rounded(.down))
        .clipShape(.rect(cornerRadius: 8)).accessibilityHidden(true)
        .task(id: request) {
            if let cached { loaded = (request, cached); return }
            if loaded?.request == request { return }
            loaded = nil
            guard let reference else { return }
            do {
                let image = try await model.thumbnails.image(client: model.client, account: account, reference: reference, width: width)
                try Task.checkCancellation()
                guard model.isCurrent(account) else { return }
                loaded = (request, image)
            } catch is CancellationError { return }
            catch { model.handle(error, account: account) }
        }
    }
}
