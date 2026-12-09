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
    @State private var detail: MediaItem?
    @State private var episodeRequest = UUID()
    @State private var seasonRequest = UUID()
    @State private var overviewExpanded = false
    @State private var scrolledPastHero = false

    private var displayedItem: MediaItem { detail ?? item }
    private var loading: Bool { loadingSeasons || loadingEpisodes }

    var body: some View {
        let regularWidth = ArcLayout.isRegularWidth(horizontalSizeClass)
        let heroHeight = ArcLayout.heroHeight(regularWidth: regularWidth, compactHeight: verticalSizeClass == .compact)
        let inset = ArcLayout.pageInset(regularWidth: regularWidth)
        ScrollView {
            ArcDetailHero(model: model, account: account, item: displayedItem, height: heroHeight) {
                Text(displayedItem.name).font(.title.bold())
                    .lineLimit(2).accessibilityAddTraits(.isHeader)
            }
            LazyVStack(alignment: .leading, spacing: 18) {
                HStack(spacing: 7) {
                    if let year = displayedItem.productionYear { Text(String(year)).foregroundStyle(ArcTheme.textSecondary) }
                    if let score = displayedItem.catalogRating {
                        Label(score, systemImage: "star.fill").foregroundStyle(ArcTheme.ratingGold)
                    }
                }.font(.subheadline.monospacedDigit())
                if let next = episodes.first(where: { !model.userData.value(.watched, item: $0, account: account) }) ?? episodes.first {
                    NavigationLink(value: CatalogRoute.play(item: next, siblings: episodes)) {
                        Label("观看下一集", systemImage: "play.fill")
                    }.buttonStyle(ArcPrimaryButtonStyle(width: regularWidth ? 260 : nil))
                }
                if let overview = displayedItem.overview, !overview.isEmpty {
                    MediaSynopsis(text: overview, expanded: $overviewExpanded)
                }
                CastShelf(model: model, account: account, people: displayedItem.people)
                HStack(alignment: .center) {
                    ArcSectionHeader(title: "剧集")
                    Spacer()
                    if !seasons.isEmpty {
                        let currentSeasonName = seasons.first(where: { $0.id == seasonID })?.name ?? "选择季"
                        Menu {
                            Picker("季", selection: $seasonID) {
                                ForEach(seasons, id: \.id) { Text($0.name).tag(Optional($0.id)) }
                            }
                        } label: {
                            HStack(spacing: 5) {
                                Text(currentSeasonName).lineLimit(1)
                                Image(systemName: "chevron.up.chevron.down").font(.caption2.weight(.semibold))
                            }
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(ArcTheme.accent)
                            .padding(.horizontal, 12).frame(minHeight: 34)
                            .background(ArcTheme.surfacePillSelected, in: Capsule())
                            .overlay { Capsule().strokeBorder(ArcTheme.accent.opacity(0.45), lineWidth: 0.5) }
                            .frame(minHeight: 44).contentShape(Rectangle())
                        }
                    }
                }
                if loading { ProgressView().accessibilityLabel("正在载入剧集") }
                if let issue { LoadProblem(message: issue) { Task { await loadSeasons() } } }
                if !loading, episodes.isEmpty, issue == nil { ContentUnavailableView("没有可见剧集", systemImage: "tv") }
                ForEach(episodes, id: \.id) { episode in
                    let rowShape = RoundedRectangle(cornerRadius: ArcRadius.md, style: .continuous)
                    NavigationLink(value: CatalogRoute.episode(item: episode, siblings: episodes)) {
                        HStack(spacing: 12) {
                            MediaArtwork(model: model, account: account, item: episode, width: 300, ratio: 16 / 9,
                                         preferred: [.thumb, .backdrop, .primary], cornerRadius: ArcRadius.sm)
                                .frame(width: 124)
                            VStack(alignment: .leading, spacing: 5) {
                                Text(episode.name).font(.subheadline.weight(.semibold)).foregroundStyle(ArcTheme.textPrimary).lineLimit(2)
                                if let index = episode.indexNumber {
                                    Text("第 \(index) 集").font(.caption).monospacedDigit().foregroundStyle(ArcTheme.textSecondary)
                                }
                                if model.userData.value(.watched, item: episode, account: account) {
                                    Label("已观看", systemImage: "checkmark.circle.fill").font(.caption2).foregroundStyle(ArcTheme.watched)
                                }
                            }
                            Spacer(minLength: 0)
                        }
                        .padding(10)
                        .background(ArcTheme.surfaceCard, in: rowShape)
                        .overlay {
                            if colorScheme == .dark {
                                rowShape.strokeBorder(ArcTheme.strokeHairline, lineWidth: 0.5).allowsHitTesting(false)
                            }
                        }
                        .shadow(color: colorScheme == .light ? ArcTheme.cardShadow : .clear, radius: 6, x: 0, y: 2)
                        .contentShape(rowShape)
                    }.buttonStyle(ArcCardPressStyle())
                    .contextMenu { CatalogItemActions(model: model, account: account, item: episode) }
                }
            }.padding(.horizontal, inset).padding(.bottom, 20)
                .frame(maxWidth: 960).frame(maxWidth: .infinity)
        }
        .background(ArcPalette.background)
        .ignoresSafeArea(.container, edges: .top)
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
        .task(id: seasonID) {
            guard !seasons.isEmpty else { return }
            episodes = []
            await loadEpisodes(seasonID)
        }
        .task(id: model.playbackUpdates?.id) {
            guard let update = model.playbackUpdates, update.isConfirmed, update.accountID == account.profile.id,
                  update.contains(item.id) || episodes.contains(where: { update.contains($0.id) }) else { return }
            await loadEpisodes(seasonID)
        }
        .refreshable {
            async let detail: Void = loadDetail(force: true)
            async let seasons: Void = loadSeasons()
            _ = await (detail, seasons)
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

    private func loadSeasons() async {
        let request = UUID()
        seasonRequest = request
        issue = nil
        loadingSeasons = true
        defer { if seasonRequest == request { loadingSeasons = false } }
        do {
            let entries = try await model.client.seasons(for: account, seriesID: item.id)
            guard !Task.isCancelled, model.isCurrent(account), seasonRequest == request else { return }
            seasons = ordered(entries)
            if let season = seasonID, seasons.contains(where: { $0.id == season }) {
                await loadEpisodes(season)
            } else if let first = seasons.first(where: { ($0.indexNumber ?? 0) > 0 }) ?? seasons.first {
                seasonID = first.id
            } else {
                if seasonID != nil {
                    seasonID = nil
                    episodes = []
                }
                await loadEpisodes(nil)
            }
        } catch is CancellationError { return }
        catch {
            guard !Task.isCancelled, model.isCurrent(account), seasonRequest == request else { return }
            model.handle(error, account: account)
            issue = arcMessage(error)
        }
    }

    private func loadEpisodes(_ requested: String?) async {
        let id = UUID()
        episodeRequest = id
        let revision = model.userData.revision
        loadingEpisodes = true
        issue = nil
        defer { if episodeRequest == id { loadingEpisodes = false } }
        do {
            let entries = try await model.client.episodes(for: account, seriesID: item.id, seasonID: requested)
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
