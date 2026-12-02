import SwiftUI
import ViewArcCore

@MainActor
struct SeriesDetailView: View {
    let model: AppModel
    let account: JellyfinAccount
    let item: MediaItem
    @State private var seasons: [MediaItem] = []
    @State private var seasonID: String?
    @State private var episodes: [MediaItem] = []
    @State private var issue: String?
    @State private var loading = true
    @State private var detail: MediaItem?
    @State private var episodeRequest = UUID()
    @State private var overviewExpanded = false

    private var displayedItem: MediaItem { detail ?? item }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 18) {
                MediaArtwork(model: model, account: account, item: displayedItem, width: 1200, ratio: 16 / 9,
                             preferred: [.backdrop, .thumb, .primary])
                    .overlay(ArcTheme.heroBackdropScrim.allowsHitTesting(false))
                Text(displayedItem.name).font(.system(size: 32, weight: .bold)).accessibilityAddTraits(.isHeader)
                if let next = episodes.first(where: { !model.userData.value(.watched, item: $0, account: account) }) ?? episodes.first {
                    NavigationLink {
                        MediaDetailsView(model: model, account: account, initial: next, siblingEpisodes: episodes, autoplay: true)
                    } label: { Label("观看下一集", systemImage: "play.fill") }.buttonStyle(ArcPrimaryButtonStyle())
                }
                if let overview = displayedItem.overview, !overview.isEmpty {
                    Text(overview).foregroundStyle(ArcTheme.textSecondary).lineSpacing(4).lineLimit(overviewExpanded ? nil : 3)
                    if overview.count > 100 { Button(overviewExpanded ? "收起简介" : "展开简介") { overviewExpanded.toggle() } }
                }
                CastShelf(model: model, account: account, people: displayedItem.people)
                HStack {
                    ArcSectionHeader(title: "剧集")
                    if !seasons.isEmpty {
                        LabeledContent("季") {
                            Picker("季", selection: $seasonID) {
                                ForEach(seasons, id: \.id) { Text($0.name).tag(Optional($0.id)) }
                            }.pickerStyle(.menu)
                        }
                    }
                }
                if loading { ProgressView().accessibilityLabel("正在载入剧集") }
                if let issue { LoadProblem(message: issue) { Task { await loadSeasons() } } }
                if !loading, episodes.isEmpty, issue == nil { ContentUnavailableView("没有可见剧集", systemImage: "tv") }
                ForEach(episodes, id: \.id) { episode in
                    NavigationLink {
                        MediaDetailsView(model: model, account: account, initial: episode, siblingEpisodes: episodes)
                    } label: {
                        HStack(spacing: 12) {
                            MediaArtwork(model: model, account: account, item: episode, width: 300, ratio: 16 / 9,
                                         preferred: [.thumb, .backdrop, .primary]).frame(width: 120)
                            VStack(alignment: .leading, spacing: 5) {
                                Text(episode.name).font(.headline)
                                if let index = episode.indexNumber { Text("第 \(index) 集").font(.caption).monospacedDigit().foregroundStyle(ArcTheme.textSecondary) }
                                if model.userData.value(.watched, item: episode, account: account) {
                                    Label("已观看", systemImage: "checkmark.circle.fill").font(.caption2).foregroundStyle(ArcTheme.watched)
                                }
                            }
                            Spacer(minLength: 0)
                        }
                    }.buttonStyle(.plain)
                    .contextMenu { CatalogItemActions(model: model, account: account, item: episode) }
                }
            }.padding(16).frame(maxWidth: 960).frame(maxWidth: .infinity)
        }
        .background(ArcPalette.background)
        .navigationTitle(item.name).navigationBarTitleDisplayMode(.inline)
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
        issue = nil
        loading = true
        do {
            let entries = try await model.client.seasons(for: account, seriesID: item.id)
            guard !Task.isCancelled, model.isCurrent(account) else { return }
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
            guard !Task.isCancelled, model.isCurrent(account) else { return }
            model.handle(error, account: account); issue = arcMessage(error); loading = false
        }
    }

    private func loadEpisodes(_ requested: String?) async {
        let id = UUID()
        episodeRequest = id
        let revision = model.userData.revision
        loading = true
        issue = nil
        defer { if episodeRequest == id { loading = false } }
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
