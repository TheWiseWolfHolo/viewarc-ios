import SwiftUI
import ViewArcCore

@MainActor
struct GlobalSearchView: View {
    private enum Scope: String, CaseIterable, Identifiable {
        case all = "全部", video = "影片", series = "剧集", people = "演职员"
        var id: Self { self }
    }
    let model: AppModel
    let account: JellyfinAccount
    @State private var text = ""
    @State private var scope = Scope.all
    @State private var recentSearches: [String] = []
    @State private var discovered: [MediaItem] = []
    @State private var items: [MediaItem] = []
    @State private var people: [MediaItem] = []
    @State private var loading = false
    @State private var errorMessage: String?

    private var historyKey: String { "search.history." + AppModel.preferenceID(account.profile.id) }
    private var query: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var videos: [MediaItem] { items.filter { $0.isPlayable } }
    private var collections: [MediaItem] { items.filter { $0.kind == "Series" || $0.kind == "BoxSet" } }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                scopes
                if query.isEmpty {
                    if !recentSearches.isEmpty { history }
                    if !discovered.isEmpty {
                        ArcSectionHeader(title: "发现")
                        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 3), spacing: 16) {
                            ForEach(discovered, id: \.id) { item in
                                NavigationLink(value: item) { MediaCard(model: model, account: account, item: item, ratio: 2 / 3) }
                                    .buttonStyle(.plain)
                            }
                        }
                    }
                } else {
                    if let errorMessage { Label(errorMessage, systemImage: "exclamationmark.circle").foregroundStyle(ArcTheme.warning) }
                    if scope == .all || scope == .video { group("影片与视频", entries: videos, ratio: 2 / 3) }
                    if scope == .all || scope == .series { group("合集与剧集", entries: collections, ratio: 16 / 9) }
                    if scope == .all || scope == .people { group("演职员", entries: people, ratio: 1) }
                    if scope == .all, !matchingLabels.isEmpty {
                        ArcSectionHeader(title: "匹配标签")
                        ScrollView(.horizontal) {
                            HStack(spacing: 7) {
                                ForEach(matchingLabels, id: \.self) { label in ArcFilterPill(title: label) { text = label; remember(label) } }
                            }
                        }.scrollIndicators(.hidden)
                    }
                    if !loading, errorMessage == nil, displayedItems.isEmpty {
                        ContentUnavailableView.search(text: query)
                    }
                }
            }
            .padding(16)
        }
        .overlay(alignment: .top) {
            if loading { ProgressView().progressViewStyle(.linear).tint(ArcTheme.accent).frame(height: 2) }
        }
        .background(ArcPalette.background)
        .navigationTitle("搜索")
        .searchable(text: $text, prompt: "片名、剧集或演职员")
        .onSubmit(of: .search) { remember(query) }
        .onChange(of: model.requestedSearch, initial: true) { _, term in
            if let term { text = term; model.requestedSearch = nil }
        }
        .navigationDestination(for: MediaItem.self) { CatalogDestination(model: model, account: account, item: $0) }
        .task(id: account.profile.id) { await loadDiscovery() }
        .task(id: query) { await search(query) }
    }

    private var matchingLabels: [String] {
        let names = items.flatMap { visibleMediaTags($0.tags ?? []) + $0.genres }
        return Array(Set(names.filter { $0.localizedCaseInsensitiveContains(query) }).sorted().prefix(12))
    }

    private var displayedItems: [MediaItem] {
        switch scope {
        case .all: items + people
        case .video: videos
        case .series: collections
        case .people: people
        }
    }

    private var scopes: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 7) {
                ForEach(Scope.allCases) { candidate in
                    ArcFilterPill(title: candidate.rawValue, selected: scope == candidate) { scope = candidate }
                }
            }
        }.scrollIndicators(.hidden)
    }

    private var history: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                ArcSectionHeader(title: "最近搜索")
                Button("清除") { recentSearches = []; UserDefaults.standard.removeObject(forKey: historyKey) }
                    .frame(minHeight: 44)
            }
            ScrollView(.horizontal) {
                HStack(spacing: 6) {
                    ForEach(recentSearches, id: \.self) { term in
                        ArcFilterPill(title: term, symbol: "clock") { text = term }
                    }
                }
            }.scrollIndicators(.hidden)
        }
    }

    @ViewBuilder private func group(_ title: String, entries: [MediaItem], ratio: CGFloat) -> some View {
        if !entries.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                ArcSectionHeader(title: title)
                ForEach(entries, id: \.id) { item in
                    NavigationLink(value: item) {
                        HStack(spacing: 12) {
                            MediaArtwork(model: model, account: account, item: item, width: 240, ratio: ratio)
                                .frame(width: ratio > 1 ? 96 : ratio == 1 ? 64 : 48)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(item.name).font(.subheadline.weight(.semibold)).lineLimit(2)
                                if let year = item.productionYear { Text(String(year)).font(.caption).monospacedDigit().foregroundStyle(ArcTheme.textSecondary) }
                            }
                            Spacer()
                            Image(systemName: "chevron.right").font(.caption).foregroundStyle(ArcTheme.textTertiary)
                        }.contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .simultaneousGesture(TapGesture().onEnded { remember(query) })
                }
            }
        }
    }

    private func remember(_ value: String) {
        guard !value.isEmpty else { return }
        recentSearches.removeAll { $0.caseInsensitiveCompare(value) == .orderedSame }
        recentSearches.insert(String(value.prefix(120)), at: 0)
        recentSearches = Array(recentSearches.prefix(12))
        UserDefaults.standard.set(recentSearches, forKey: historyKey)
    }

    private func loadDiscovery() async {
        recentSearches = UserDefaults.standard.stringArray(forKey: historyKey) ?? []
        if let cached = model.catalogCache.shelf(.recent, for: account.profile) { discovered = Array(cached.value.prefix(18)) }
        do {
            let entries = try await model.client.recent(for: account, limit: 18)
            guard !Task.isCancelled, model.isCurrent(account) else { return }
            discovered = entries.filter(\.isPlayable)
        } catch { model.handle(error, account: account) }
    }

    private func search(_ term: String) async {
        guard !term.isEmpty else { loading = false; errorMessage = nil; return }
        loading = true
        errorMessage = nil
        defer { if term == query { loading = false } }
        do {
            try await Task.sleep(for: .milliseconds(260))
            async let page = model.client.items(for: account, query: term, offset: 0, limit: 36)
            async let cast = model.client.persons(for: account, query: term, limit: 12)
            async let hints = model.client.searchHints(for: account, query: term, limit: 12)
            let (matches, talent, suggested) = try await (page, cast, hints)
            guard !Task.isCancelled, model.isCurrent(account), term == query else { return }
            let hintedNames = Set(suggested.map(\.name))
            let folded = term.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current)
            let cached = discovered.filter { item in
                let corpus = [item.name] + (item.tags ?? []) + item.genres
                return hintedNames.contains(item.name) || corpus.contains { word in
                    word.localizedCaseInsensitiveContains(term) ||
                        word.applyingTransform(.toLatin, reverse: false)?.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current)
                            .replacingOccurrences(of: " ", with: "").contains(folded) == true
                }
            }
            var seen = Set<String>()
            items = (matches.items + cached).filter { seen.insert($0.id).inserted }
            people = talent
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled, model.isCurrent(account), term == query else { return }
            model.handle(error, account: account)
            errorMessage = arcMessage(error)
        }
    }
}
