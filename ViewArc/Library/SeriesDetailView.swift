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

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                MediaArtwork(model: model, account: account, item: item, width: 1200, ratio: 16 / 9,
                             preferred: [.backdrop, .thumb, .primary])
                    .overlay(ArcTheme.heroBackdropScrim.allowsHitTesting(false))
                Text(item.name).font(.system(size: 32, weight: .bold)).accessibilityAddTraits(.isHeader)
                if let next = episodes.first(where: { !model.userData.value(.watched, item: $0, account: account) }) ?? episodes.first {
                    NavigationLink {
                        MediaDetailsView(model: model, account: account, initial: next, siblingEpisodes: episodes, autoplay: true)
                    } label: { Label("观看下一集", systemImage: "play.fill") }.buttonStyle(ArcPrimaryButtonStyle())
                }
                if let overview = item.overview, !overview.isEmpty { Text(overview).foregroundStyle(ArcTheme.textSecondary).lineSpacing(4) }
                HStack {
                    ArcSectionHeader(title: "剧集")
                    if !seasons.isEmpty {
                        Picker("季", selection: $seasonID) {
                            ForEach(seasons, id: \.id) { Text($0.name).tag(Optional($0.id)) }
                        }.pickerStyle(.menu)
                    }
                }
                if loading { ProgressView().accessibilityLabel("正在载入剧集") }
                if let issue { LoadProblem(message: issue) { Task { await loadSeasons() } } }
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
        .task(id: seasonID) { if !seasons.isEmpty { await loadEpisodes(seasonID) } }
        .refreshable { await loadSeasons() }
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
                await loadEpisodes(nil)
            }
        } catch is CancellationError { return }
        catch {
            guard !Task.isCancelled, model.isCurrent(account) else { return }
            model.handle(error, account: account); issue = arcMessage(error); loading = false
        }
    }

    private func loadEpisodes(_ requested: String?) async {
        loading = true
        defer { if requested == seasonID { loading = false } }
        do {
            let entries = try await model.client.episodes(for: account, seriesID: item.id, seasonID: requested)
            guard !Task.isCancelled, model.isCurrent(account), requested == seasonID else { return }
            episodes = ordered(entries)
        } catch is CancellationError { return }
        catch {
            guard !Task.isCancelled, model.isCurrent(account), requested == seasonID else { return }
            model.handle(error, account: account); issue = arcMessage(error)
        }
    }

    private func ordered(_ entries: [MediaItem]) -> [MediaItem] {
        entries.enumerated().sorted {
            let left = $0.element.indexNumber ?? Int.max
            let right = $1.element.indexNumber ?? Int.max
            return left == right ? $0.offset < $1.offset : left < right
        }.map(\.element)
    }
}
