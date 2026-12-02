import SwiftUI
import ViewArcCore

@MainActor
struct PersonDetailView: View {
    let model: AppModel
    let account: JellyfinAccount
    let personID: String
    let name: String
    var initial: MediaItem? = nil
    @State private var person: MediaItem?
    @State private var works: [MediaItem] = []
    @State private var issue: String?
    @State private var loading = true

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                HStack(spacing: 16) {
                    if let image = person ?? initial {
                        MediaArtwork(model: model, account: account, item: image, width: 360, ratio: 1)
                            .frame(width: 102).clipShape(Circle())
                    }
                    Text(person?.name ?? name).font(.system(size: 27, weight: .bold)).accessibilityAddTraits(.isHeader)
                }
                if let overview = (person ?? initial)?.overview, !overview.isEmpty { Text(overview).foregroundStyle(ArcTheme.textSecondary).lineSpacing(4) }
                ArcSectionHeader(title: "参演作品")
                if loading { ProgressView() }
                if let issue { LoadProblem(message: issue) { Task { await load() } } }
                if works.isEmpty, !loading, issue == nil { ContentUnavailableView("没有可见作品", systemImage: "film") }
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 108), spacing: 12)], spacing: 16) {
                    ForEach(works, id: \.id) { item in
                        NavigationLink(value: item) { MediaCard(model: model, account: account, item: item, ratio: 2 / 3) }.buttonStyle(.plain)
                    }
                }
            }.padding(16).frame(maxWidth: 1060).frame(maxWidth: .infinity)
        }
        .background(ArcPalette.background).navigationTitle(name).navigationBarTitleDisplayMode(.inline)
        .navigationDestination(for: MediaItem.self) { CatalogDestination(model: model, account: account, item: $0) }
        .task(id: personID) { await load() }
        .refreshable { await load() }
    }

    private func load() async {
        loading = true; issue = nil
        defer { loading = false }
        let filter = MediaFilter(includeItemTypes: ["Movie", "Series", "Video"], personIDs: [personID], recursive: true)
        do {
            async let profile = model.client.item(for: account, id: personID)
            async let page = model.client.items(for: account, filter: filter, offset: 0, limit: 150)
            let (details, result) = try await (profile, page)
            guard !Task.isCancelled, model.isCurrent(account) else { return }
            person = details; works = result.items
        } catch is CancellationError { return }
        catch {
            guard !Task.isCancelled, model.isCurrent(account) else { return }
            model.handle(error, account: account); issue = arcMessage(error)
        }
    }
}

@MainActor
struct FavoritesView: View {
    let model: AppModel
    let account: JellyfinAccount
    @State private var favorites: [MediaItem] = []
    @State private var offset: Int? = 0
    @State private var loading = false
    @State private var issue: String?
    @State private var revision = UUID()

    var body: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 108), spacing: 12)], spacing: 16) {
                ForEach(favorites.filter { model.userData.value(.favorite, item: $0, account: account) }, id: \.id) { item in
                    NavigationLink(value: item) { MediaCard(model: model, account: account, item: item, ratio: 2 / 3) }.buttonStyle(.plain)
                }
            }.padding(16)
            if let issue { LoadProblem(message: issue) { Task { await load(replace: false) } } }
            else if loading { ProgressView() }
            else if offset != nil { Button("载入更多") { Task { await load(replace: false) } }.frame(minHeight: 44) }
            else if favorites.isEmpty { ContentUnavailableView("暂无收藏", systemImage: "heart") }
        }
        .background(ArcPalette.background).navigationTitle("收藏")
        .navigationDestination(for: MediaItem.self) { CatalogDestination(model: model, account: account, item: $0) }
        .task(id: model.libraryRevision) { await load(replace: true) }
        .refreshable { await load(replace: true) }
    }

    private func load(replace: Bool) async {
        guard replace || !loading else { return }
        guard let start = replace ? 0 : offset else { return }
        let ticket = UUID()
        revision = ticket
        loading = true; issue = nil
        defer { if revision == ticket { loading = false } }
        do {
            let page = try await model.client.items(for: account, filter: MediaFilter(isFavorite: true, recursive: true), offset: start, limit: 72)
            guard !Task.isCancelled, revision == ticket, model.isCurrent(account) else { return }
            var seen: Set<String> = replace ? [] : Set(favorites.map(\.id))
            let incoming = page.items.filter { seen.insert($0.id).inserted }
            if replace { favorites = incoming } else { favorites.append(contentsOf: incoming) }
            offset = page.nextOffset
        } catch is CancellationError { return }
        catch {
            guard !Task.isCancelled, revision == ticket, model.isCurrent(account) else { return }
            model.handle(error, account: account); issue = arcMessage(error)
        }
    }
}
