import SwiftUI
import ViewArcCore

@MainActor
struct SeriesDetailView: View {
    let model: AppModel
    let account: JellyfinAccount
    let item: MediaItem
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.colorScheme) private var colorScheme
    @State private var seasons: [MediaItem] = []
    @State private var seasonID: String?
    @State private var episodes: [MediaItem] = []
    @State private var issue: String?
    @State private var loadingSeasons = true
    @State private var loadingEpisodes = false
    @State private var loadingNextUp = true
    @State private var detail: MediaItem?
    @State private var nextUp: MediaItem?
    @State private var nextUpRequest = UUID()
    @State private var episodeRequest = UUID()
    @State private var seasonRequest = UUID()
    @State private var overviewExpanded = false
    @State private var scrolledPastHero = false
    @State private var viewportHeight: CGFloat = 844

    private var displayedItem: MediaItem { detail ?? item }
    private var loading: Bool { loadingSeasons || loadingEpisodes }
    private var favorite: Bool { model.userData.value(.favorite, item: displayedItem, account: account) }
    private var playbackTarget: MediaItem? {
        if let nextUp, !model.userData.value(.watched, item: nextUp, account: account) { return nextUp }
        guard !loadingNextUp else { return nil }
        return episodes.first { !model.userData.value(.watched, item: $0, account: account) } ?? episodes.first
    }

    var body: some View {
        let regularWidth = ArcLayout.isRegularWidth(horizontalSizeClass)
        let heroHeight = ArcLayout.heroHeight(regularWidth: regularWidth, compactHeight: verticalSizeClass == .compact,
                                              viewportHeight: viewportHeight)
        let inset = ArcLayout.pageInset(regularWidth: regularWidth)
        ScrollView {
            ArcDetailHero(model: model, account: account, item: displayedItem, height: heroHeight,
                          columnWidth: 960 - 2 * inset) {
                Text(displayedItem.name).font(.largeTitle.bold())
                    .lineLimit(2).minimumScaleFactor(0.8).accessibilityAddTraits(.isHeader)
            }
            LazyVStack(alignment: .leading, spacing: 18) {
                Text([displayedItem.genres.first, displayedItem.productionYear.map { String($0) },
                      displayedItem.catalogRating.map { "★ \($0)" }].compactMap { $0 }.joined(separator: " · "))
                    .font(.footnote.monospacedDigit()).foregroundStyle(ArcTheme.textSecondary)
                    .frame(maxWidth: .infinity, alignment: regularWidth ? .leading : .center)
                primaryActions(regularWidth: regularWidth)
                if let overview = displayedItem.overview, !overview.isEmpty {
                    MediaSynopsis(text: overview, expanded: $overviewExpanded)
                }
                CastShelf(model: model, account: account, people: displayedItem.people)
                HStack(alignment: .center) {
                    ArcSectionHeader(title: "剧集")
                    Spacer()
                    if seasons.count > 6 { seasonMenu }
                }
                if !seasons.isEmpty, seasons.count <= 6 {
                    ScrollView(.horizontal) {
                        HStack(spacing: 6) {
                            ForEach(seasons, id: \.id) { season in
                                ArcFilterPill(title: season.name, selected: season.id == seasonID) {
                                    seasonID = season.id
                                }
                            }
                        }
                    }.scrollIndicators(.hidden).scrollClipDisabled()
                }
                if loading, episodes.isEmpty { ArcSkeletonRows(count: 5, artworkWidth: 124, artworkRatio: 16 / 9) }
                if let issue { LoadProblem(message: issue) { Task { await loadSeasons() } } }
                if !loading, episodes.isEmpty, issue == nil { ContentUnavailableView("没有可见剧集", systemImage: "tv") }
                ForEach(episodes, id: \.id) { episode in
                    episodeRow(episode)
                }
            }.padding(.horizontal, inset).padding(.bottom, 20)
                .frame(maxWidth: 960).frame(maxWidth: .infinity)
        }
        .background(ArcPalette.background)
        .ignoresSafeArea(.container, edges: .top)
        .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { if $0.isFinite && $0 > 0 { viewportHeight = $0 } }
        .onScrollGeometryChange(for: Bool.self) { geometry in
            geometry.contentOffset.y + geometry.contentInsets.top > heroHeight * 0.7
        } action: { _, visible in
            withAnimation(.easeOut(duration: 0.2)) { scrolledPastHero = visible }
        }
        .navigationTitle(scrolledPastHero ? displayedItem.name : "").navigationBarTitleDisplayMode(.inline)
        .toolbar(.visible, for: .navigationBar)
        .toolbarBackground(.ultraThinMaterial, for: .navigationBar)
        .toolbarBackground(scrolledPastHero ? .visible : .hidden, for: .navigationBar)
        .task(id: item.id) { await loadSeasons() }
        .task(id: item.id) { await loadDetail() }
        .task(id: item.id) { await loadNextUp() }
        .task(id: seasonID) {
            guard !seasons.isEmpty else { return }
            episodes = []
            await loadEpisodes(seasonID)
        }
        .task(id: model.playbackUpdates?.id) {
            guard let update = model.playbackUpdates, update.isConfirmed, update.accountID == account.profile.id,
                  update.contains(item.id) || nextUp.map({ update.contains($0.id) }) == true
                    || episodes.contains(where: { update.contains($0.id) }) else { return }
            async let reloadedEpisodes: Void = loadEpisodes(seasonID)
            async let next: Void = loadNextUp()
            _ = await (reloadedEpisodes, next)
        }
        .refreshable {
            async let detail: Void = loadDetail(force: true)
            async let seasons: Void = loadSeasons(force: true)
            async let next: Void = loadNextUp(force: true)
            _ = await (detail, seasons, next)
        }
    }

    private func primaryActions(regularWidth: Bool) -> some View {
        HStack(spacing: 8) {
            if let next = playbackTarget {
                let siblings = episodes.contains { $0.id == next.id } ? episodes : []
                NavigationLink(value: CatalogRoute.play(item: next, siblings: siblings)) {
                    Label(playbackTitle(for: next), systemImage: "play.fill")
                        .lineLimit(2).multilineTextAlignment(.center).padding(.horizontal, 12).padding(.vertical, 6)
                }.buttonStyle(ArcPrimaryButtonStyle(width: regularWidth ? 260 : nil))
            }
            Button {
                let target = displayedItem
                let value = !favorite
                Task {
                    do { try await model.updateUserData(.favorite, value: value, item: target, account: account) }
                    catch is CancellationError { return }
                    catch { model.accountIssue = arcMessage(error) }
                }
            } label: {
                CatalogActionCircle(title: favorite ? "取消收藏" : "收藏",
                                    symbol: favorite ? "heart.fill" : "heart", favorite: favorite)
                    .symbolEffect(.bounce, value: favorite)
            }
            .buttonStyle(ArcSpringPressStyle())
            .disabled(model.userData.isPending(.favorite, item: displayedItem, account: account))
        }
    }

    private func playbackTitle(for episode: MediaItem) -> String {
        let action = (model.userData.positionTicks(for: episode, account: account) ?? 0) > 0 ? "继续" : "播放"
        let season = episode.parentIndexNumber.map { "第 \($0) 季" }
        let number = episode.indexNumber.map { "第 \($0) 集" } ?? episode.name
        return [action, season, number].compactMap { $0 }.joined(separator: " ")
    }

    private var seasonMenu: some View {
        let currentSeasonName = seasons.first(where: { $0.id == seasonID })?.name ?? "选择季"
        return Menu {
            Picker("季", selection: $seasonID) {
                ForEach(seasons, id: \.id) { Text($0.name).tag(Optional($0.id)) }
            }
        } label: {
            Label(currentSeasonName, systemImage: "chevron.up.chevron.down")
                .font(.subheadline.weight(.semibold)).lineLimit(1)
                .foregroundStyle(ArcTheme.textPrimary)
                .padding(.horizontal, 12).frame(minHeight: 34)
                .background(ArcTheme.surfacePill, in: Capsule())
                .frame(minHeight: 44).contentShape(Rectangle())
        }
    }

    private func episodeRow(_ episode: MediaItem) -> some View {
        let shape = RoundedRectangle(cornerRadius: ArcRadius.md, style: .continuous)
        let watched = model.userData.value(.watched, item: episode, account: account)
        let index = episode.indexNumber.map { "第 \($0) 集" }
        let metadata = [index, episode.catalogDuration].compactMap { $0 }.joined(separator: " · ")
        return NavigationLink(value: CatalogRoute.episode(item: episode, siblings: episodes)) {
            HStack(spacing: 12) {
                MediaArtwork(model: model, account: account, item: episode, width: 300, ratio: 16 / 9,
                             preferred: [.thumb, .backdrop, .primary], cornerRadius: ArcRadius.sm)
                    .frame(width: 124)
                    .overlay(alignment: .topTrailing) {
                        if watched {
                            Label("已观看", systemImage: "checkmark").labelStyle(.iconOnly)
                                .font(.caption2.bold()).foregroundStyle(.white)
                                .padding(5).background(.black.opacity(0.72), in: Circle()).padding(4)
                        }
                    }
                    .overlay(alignment: .bottom) {
                        if !watched, let position = model.userData.positionTicks(for: episode, account: account),
                           let duration = episode.runtimeTicks, position > 0, duration > 0 {
                            ArcHairlineProgress(value: Double(position) / Double(duration), onDarkMedia: true)
                                .padding(6)
                        }
                    }
                VStack(alignment: .leading, spacing: 5) {
                    Text(episode.name).font(.subheadline.weight(.semibold)).foregroundStyle(ArcTheme.textPrimary).lineLimit(2)
                    if !metadata.isEmpty {
                        Text(metadata).font(.caption.monospacedDigit()).foregroundStyle(ArcTheme.textSecondary).lineLimit(1)
                    }
                    if let overview = episode.overview, !overview.isEmpty {
                        Text(overview).font(.caption).foregroundStyle(ArcTheme.textSecondary).lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(10)
            .background(ArcTheme.surfaceCard, in: shape)
            .overlay {
                if colorScheme == .dark {
                    shape.strokeBorder(ArcTheme.strokeHairline, lineWidth: 0.5).allowsHitTesting(false)
                }
            }
            .shadow(color: colorScheme == .light ? ArcTheme.cardShadow : .clear, radius: 6, x: 0, y: 2)
            .contentShape(shape)
        }
        .buttonStyle(ArcCardPressStyle())
        .contextMenu { CatalogItemActions(model: model, account: account, item: episode) }
    }

    private func loadNextUp(force: Bool = false) async {
        let request = UUID()
        nextUpRequest = request
        loadingNextUp = true
        let revision = model.userData.revision
        defer { if nextUpRequest == request { loadingNextUp = false } }
        if let cached = model.catalogCache.seriesList(.nextUp, for: account.profile, seriesID: item.id) {
            nextUp = cached.value.first
            if cached.isFresh, !force { return }
        }
        do {
            let entries = try await model.catalogCache.refreshSeriesList(.nextUp, for: account, seriesID: item.id, client: model.client)
            guard nextUpRequest == request, !Task.isCancelled, model.isCurrent(account) else { return }
            model.userData.reconcile(entries, account: account, since: revision)
            nextUp = entries.first
        } catch is CancellationError { return }
        catch {
            guard nextUpRequest == request, !Task.isCancelled, model.isCurrent(account) else { return }
            model.handle(error, account: account)
        }
    }

    private func loadDetail(force: Bool = false) async {
        let snapshot = model.catalogCache.item(for: account.profile, id: item.id)
        if let snapshot {
            detail = snapshot.value
            if snapshot.isFresh, !force { return }
        }
        let revision = model.userData.revision
        do {
            let entry = try await model.client.item(for: account, id: item.id)
            guard !Task.isCancelled, model.isCurrent(account) else { return }
            model.userData.reconcile(entry, account: account, since: revision)
            detail = entry
            model.catalogCache.storeItem(entry, for: account.profile)
        } catch { model.handle(error, account: account) }
    }

    private func loadSeasons(force: Bool = false) async {
        let request = UUID()
        seasonRequest = request
        issue = nil
        loadingSeasons = true
        defer { if seasonRequest == request { loadingSeasons = false } }
        if let cached = model.catalogCache.seriesList(.seasons, for: account.profile, seriesID: item.id) {
            // The forced episode reload belongs to the network result below.
            await showSeasons(cached.value, force: false)
            if cached.isFresh, !force { return }
            guard !Task.isCancelled, seasonRequest == request else { return }
        }
        do {
            let entries = try await model.catalogCache.refreshSeriesList(.seasons, for: account, seriesID: item.id, client: model.client)
            guard !Task.isCancelled, model.isCurrent(account), seasonRequest == request else { return }
            await showSeasons(entries, force: force)
        } catch is CancellationError { return }
        catch {
            guard !Task.isCancelled, model.isCurrent(account), seasonRequest == request else { return }
            model.handle(error, account: account)
            issue = arcMessage(error)
        }
    }

    private func showSeasons(_ entries: [MediaItem], force: Bool) async {
        seasons = ordered(entries)
        if let season = seasonID, seasons.contains(where: { $0.id == season }) {
            await loadEpisodes(season, force: force)
        } else if let first = seasons.first(where: { ($0.indexNumber ?? 0) > 0 }) ?? seasons.first {
            seasonID = first.id
        } else {
            if seasonID != nil {
                seasonID = nil
                episodes = []
            }
            await loadEpisodes(nil, force: force)
        }
    }

    private func loadEpisodes(_ requested: String?, force: Bool = false) async {
        let id = UUID()
        episodeRequest = id
        let revision = model.userData.revision
        loadingEpisodes = true
        issue = nil
        defer { if episodeRequest == id { loadingEpisodes = false } }
        let list = CatalogSnapshotCache.SeriesList.episodes(seasonID: requested)
        if requested == seasonID, let cached = model.catalogCache.seriesList(list, for: account.profile, seriesID: item.id) {
            episodes = ordered(cached.value, bySeason: requested == nil)
            if cached.isFresh, !force { return }
        }
        do {
            let entries = try await model.catalogCache.refreshSeriesList(list, for: account, seriesID: item.id, client: model.client)
            guard !Task.isCancelled, model.isCurrent(account), requested == seasonID, episodeRequest == id else { return }
            model.userData.reconcile(entries, account: account, since: revision)
            episodes = ordered(entries, bySeason: requested == nil)
        } catch is CancellationError { return }
        catch {
            guard !Task.isCancelled, model.isCurrent(account), requested == seasonID, episodeRequest == id else { return }
            model.handle(error, account: account); issue = arcMessage(error)
        }
    }

    private func ordered(_ entries: [MediaItem], bySeason: Bool = false) -> [MediaItem] {
        entries.enumerated().sorted {
            if bySeason {
                let leftSeason = $0.element.parentIndexNumber ?? Int.max
                let rightSeason = $1.element.parentIndexNumber ?? Int.max
                if leftSeason != rightSeason { return leftSeason < rightSeason }
            }
            let left = $0.element.indexNumber ?? Int.max
            let right = $1.element.indexNumber ?? Int.max
            return left == right ? $0.offset < $1.offset : left < right
        }.map(\.element)
    }
}
