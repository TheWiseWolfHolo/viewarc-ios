import SwiftUI
import ViewArcCore

@MainActor
struct GlobalSearchView: View {
    let model: AppModel
    let account: JellyfinAccount
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.colorScheme) private var colorScheme
    @State private var text = ""
    @State private var facet: SearchIntent?
    @State private var scope = Scope.all
    @State private var filters = CatalogVideoFilter()
    @State private var sort = MediaSort.serverDefault
    @State private var recentSearches: [String] = []
    @State private var discovered: [MediaItem] = []
    @State private var media: [MediaItem] = []
    @State private var people: [MediaItem] = []
    @State private var hints: [SearchHint] = []
    @State private var destination: MediaItem?
    @State private var storedRequest: Context?
    @State private var generation = UUID()
    @State private var requests: [CatalogPageRequest] = []
    @State private var offsets: [Int?] = []
    @State private var peopleOffset: Int? = nil
    @State private var busy = false
    @State private var mediaIssues: [Int: String] = [:]
    @State private var peopleIssue: String?
    @State private var hintIssue: String?
    @State private var hintRequest: UUID?

    private var regularWidth: Bool { ArcLayout.isRegularWidth(horizontalSizeClass) }
    private var query: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var activeIntent: SearchIntent {
        facet.flatMap { $0.term.trimmingCharacters(in: .whitespacesAndNewlines) == query ? $0 : nil } ?? .keyword(query)
    }
    private var context: Context { Context(intent: activeIntent, scope: scope, filters: filters, sort: sort) }
    private var historyKey: String { "catalog.searchHistory." + AppModel.preferenceID(account.profile.id) }
    private var videos: [MediaItem] { media.filter { CatalogSearchMatching.videoKinds.contains($0.kind) } }
    private var collections: [MediaItem] { media.filter { CatalogSearchMatching.collectionKinds.contains($0.kind) } }
    private var hasContent: Bool { !videos.isEmpty || !collections.isEmpty || !people.isEmpty || !currentHints.isEmpty }
    private var currentHints: [SearchHint] {
        let displayed = Set((media + people).map(\.id))
        return Array(hints.lazy.filter { !displayed.contains($0.id) && scope.accepts($0.kind) }.prefix(10))
    }
    private var hasMore: Bool {
        (peopleOffset != nil && peopleIssue == nil) || offsets.enumerated().contains { index, offset in
            offset != nil && mediaIssues[index] == nil
        }
    }
    private var issue: String? {
        if let index = mediaIssues.keys.min(), let message = mediaIssues[index] { return "影片与合集 · \(message)" }
        return peopleIssue.map { "演员 · \($0)" }
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 16) {
                if query.isEmpty { discovery }
                else { results }
            }
            .padding(16).frame(maxWidth: 1060).frame(maxWidth: .infinity)
        }
        .overlay(alignment: .top) {
            if busy && !query.isEmpty { ProgressView().progressViewStyle(.linear).frame(height: 2) }
        }
        .background(ArcPalette.background)
        .safeAreaInset(edge: .top, spacing: 0) { searchControls }
        .navigationTitle("搜索").navigationBarTitleDisplayMode(.inline)
        .searchable(text: $text, prompt: "搜索影片、演员、标签")
        .onSubmit(of: .search) { remember(query) }
        .navigationDestination(item: $destination) { CatalogDestination(model: model, account: account, item: $0) }
        .onChange(of: model.searchRequest, initial: true) { _, request in
            guard let request else { return }
            destination = nil
            facet = request.intent
            text = request.intent.term
            scope = .all
            filters = CatalogVideoFilter()
            model.consumeSearchRequest(request.id)
        }
        .onChange(of: query) { _, term in
            if term != facet?.term.trimmingCharacters(in: .whitespacesAndNewlines) { facet = nil }
        }
        .task { await loadDiscovery() }
        .task(id: context) { await run(context) }
    }

    private var searchControls: some View {
        VStack(alignment: .leading, spacing: 6) {
            Picker("搜索范围", selection: $scope) {
                ForEach(Scope.allCases, id: \.self) { value in Text(value.rawValue).tag(value) }
            }
            .pickerStyle(.segmented)
            if scope != .people && !query.isEmpty {
                HStack(spacing: 4) {
                    CatalogVideoFilterPills(filters: $filters, showsFavorite: true)
                    CatalogSortMenu(sort: $sort, allowsRelevance: true, iconOnly: true)
                }
            }
        }
        .padding(.horizontal, ArcLayout.pageInset(regularWidth: regularWidth))
        .padding(.top, 6)
        .padding(.bottom, scope != .people && !query.isEmpty ? 4 : 8)
        .background(.ultraThinMaterial)
        .overlay(alignment: .bottom) { Rectangle().fill(ArcTheme.strokeHairline).frame(height: 0.5) }
    }

    @ViewBuilder private var discovery: some View {
        if !recentSearches.isEmpty {
            HStack {
                ArcSectionHeader(title: "最近搜索")
                Spacer()
                Button("清除") {
                    recentSearches = []
                    saveHistory()
                }.frame(minHeight: 44)
            }
            ScrollView(.horizontal) {
                HStack(spacing: 6) {
                    ForEach(recentSearches, id: \.self) { term in
                        ArcFilterPill(title: term, symbol: "clock") { facet = nil; text = term }
                            .contextMenu {
                                Button("删除这条搜索", systemImage: "trash", role: .destructive) {
                                    recentSearches.removeAll { $0 == term }
                                    saveHistory()
                                }
                            }
                    }
                }
            }.scrollIndicators(.hidden)
        }
        if scope != .people, !discovered.isEmpty {
            ArcSectionHeader(title: "最近添加")
            LazyVGrid(columns: [GridItem(.adaptive(minimum: regularWidth ? 152 : 124), spacing: 12)], spacing: 14) {
                ForEach(discovered.filter { scope.accepts($0.kind) }) { item in
                    NavigationLink(value: item) {
                        MediaCard(model: model, account: account, item: item, ratio: 2 / 3)
                    }.buttonStyle(ArcCardPressStyle())
                }
            }
        }
    }

    @ViewBuilder private var results: some View {
        if storedRequest == context {
            group("影片与视频", entries: videos)
            group("剧集与合集", entries: collections)
            group("演员", entries: people)
            if !currentHints.isEmpty {
                ArcSectionHeader(title: "搜索建议")
                ForEach(currentHints) { hint in
                    Button {
                        Task { await open(hint) }
                    } label: {
                        Label(hint.name, systemImage: "magnifyingglass").frame(minHeight: 44)
                    }.buttonStyle(.plain)
                }
            }
            if let hintIssue { Text(hintIssue).font(.caption).foregroundStyle(.secondary) }
            if let issue {
                if hasContent {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(issue).font(.footnote).foregroundStyle(.secondary)
                        Button("重试此页") { Task { await loadMore(retryingFailures: true) } }.frame(minHeight: 44)
                    }.disabled(busy)
                } else {
                    LoadProblem(message: issue) { Task { await loadMore(retryingFailures: true) } }.disabled(busy)
                }
            } else if !busy && !hasContent && !hasMore {
                ContentUnavailableView("没有匹配结果", systemImage: "magnifyingglass")
            }
            if hasMore && !busy {
                Button("载入更多结果") { Task { await loadMore() } }
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .id(PageMarker(media: offsets, people: peopleOffset))
                    .onScrollVisibilityChange(threshold: 0.25) { visible in
                        if visible, issue == nil { Task { await loadMore() } }
                    }
            }
        }
    }

    @ViewBuilder private func group(_ title: String, entries: [MediaItem]) -> some View {
        if !entries.isEmpty {
            ArcSectionHeader(title: title)
            ForEach(entries) { item in
                NavigationLink(value: item) {
                    if item.kind == "Person" {
                        let cardShape = RoundedRectangle(cornerRadius: ArcRadius.md, style: .continuous)
                        HStack(spacing: 12) {
                            PersonPortrait(model: model, account: account, personID: item.id, name: item.name,
                                           tag: item.primaryImageTag, diameter: 52)
                            Text(item.name).font(.body.weight(.medium)).foregroundStyle(ArcTheme.textPrimary).lineLimit(2)
                            Spacer(minLength: 0)
                            Image(systemName: "chevron.forward").font(.caption.weight(.semibold))
                                .foregroundStyle(ArcTheme.textTertiary).accessibilityHidden(true)
                        }
                        .padding(10)
                        .background(ArcTheme.surfaceCard, in: cardShape)
                        .overlay {
                            if colorScheme == .dark {
                                cardShape.strokeBorder(ArcTheme.strokeHairline, lineWidth: 0.5).allowsHitTesting(false)
                            }
                        }
                        .shadow(color: colorScheme == .light ? ArcTheme.cardShadow : .clear, radius: 6, x: 0, y: 2)
                        .contentShape(cardShape)
                    } else {
                        MediaRow(model: model, account: account, item: item)
                    }
                }
                .buttonStyle(ArcCardPressStyle())
                .simultaneousGesture(TapGesture().onEnded { remember(query) })
            }
        }
    }

    private func loadDiscovery() async {
        recentSearches = UserDefaults.standard.stringArray(forKey: historyKey) ?? []
        if let cache = await model.catalogCache.restoreShelf(.recent, for: account.profile)?.value {
            discovered = cache.filter(\.isPlayable)
        }
        do {
            let loaded = try await model.client.recent(for: account, limit: 18)
            guard !Task.isCancelled, model.isCurrent(account) else { return }
            discovered = loaded.filter(\.isPlayable)
        } catch { model.handle(error, account: account) }
    }

    private func run(_ context: Context) async {
        let id = UUID()
        generation = id
        storedRequest = context
        media = []
        people = []
        hints = []
        mediaIssues = [:]
        peopleIssue = nil
        hintIssue = nil
        hintRequest = nil
        requests = []
        offsets = []
        peopleOffset = nil
        busy = !context.intent.term.isEmpty
        guard busy else { return }
        defer { if id == generation { busy = false } }
        if case .keyword = context.intent {
            do { try await Task.sleep(for: .milliseconds(240)) }
            catch { return }
        }
        guard isCurrent(id, context) else { return }

        requests = context.mediaRequests()
        offsets = requests.map { _ in 0 }
        if case .keyword = context.intent, context.scope == .all || context.scope == .people {
            peopleOffset = 0
        }
        async let media: Void = loadMedia(id: id, context: context)
        async let people: Void = loadPeople(id: id, context: context)
        async let suggestions: Void = loadHints(id: id, context: context)
        async let aliases = vocabularyRequests(context)
        _ = await (media, people, suggestions)
        let aliasRequests = await aliases
        guard isCurrent(id, context) else { return }
        var knownRequests = Set(requests)
        let additional = aliasRequests.filter { knownRequests.insert($0).inserted }
        guard !additional.isEmpty else { return }
        let firstAlias = requests.count
        requests += additional
        offsets += additional.map { _ in 0 }
        await loadMedia(id: id, context: context, startAt: firstAlias)
    }

    private func loadMore(retryingFailures: Bool = false) async {
        guard !busy, storedRequest == context, !Task.isCancelled,
              retryingFailures ? issue != nil : hasMore else { return }
        let id = generation
        let context = context
        busy = true
        defer { if id == generation { busy = false } }
        async let media: Void = loadMedia(id: id, context: context, retryingFailures: retryingFailures)
        async let people: Void = loadPeople(id: id, context: context, retryingFailures: retryingFailures)
        _ = await (media, people)
    }

    private func loadMedia(id: UUID, context: Context, startAt: Int = 0, retryingFailures: Bool = false) async {
        guard !requests.isEmpty, isCurrent(id, context) else { return }
        let currentRequests = requests
        let currentOffsets = offsets.enumerated().map { index, offset in
            let failed = mediaIssues[index] != nil
            return index < startAt || failed != retryingFailures ? nil : offset
        }
        let revision = model.userData.revision
        let pages = await fetchCatalogPages(client: model.client, account: account, requests: currentRequests,
                                            offsets: currentOffsets, limit: 36)
        guard isCurrent(id, context) else { return }
        var seen = Set(media.map(\.id))
        for page in pages {
            switch page.result {
            case .success(let value):
                mediaIssues[page.index] = nil
                model.userData.reconcile(value.items, account: account, since: revision)
                media += value.items.filter { item in
                    context.scope.accepts(item.kind) &&
                        (!context.filters.vr || CatalogSearchMatching.isVR(item)) && seen.insert(item.id).inserted
                }
                offsets[page.index] = value.nextOffset
            case .failure(let error):
                if error is CancellationError { continue }
                model.handle(error, account: account)
                mediaIssues[page.index] = arcMessage(error)
            }
        }
        if currentRequests.count > 1 { media = sortedMedia(media, by: context.sort) }
    }

    private func loadPeople(id: UUID, context: Context, retryingFailures: Bool = false) async {
        guard let start = peopleOffset, isCurrent(id, context), retryingFailures == (peopleIssue != nil) else { return }
        do {
            let revision = model.userData.revision
            let paging = try await model.supportsScopedPeople(for: account)
            let page = try await model.client.personPage(for: account, query: context.intent.term, actorsOnly: false,
                                                         offset: start, limit: 24, supportsScopedPaging: paging)
            guard isCurrent(id, context) else { return }
            model.userData.reconcile(page.items, account: account, since: revision)
            var seen = Set(people.map(\.id))
            people += page.items.filter { $0.kind == "Person" && seen.insert($0.id).inserted }
            peopleOffset = page.nextOffset
            peopleIssue = nil
        } catch is CancellationError {
            return
        } catch {
            guard isCurrent(id, context) else { return }
            model.handle(error, account: account)
            peopleIssue = arcMessage(error)
        }
    }

    private func loadHints(id: UUID, context: Context) async {
        guard case .keyword(let term) = context.intent, context.filters == CatalogVideoFilter() else { return }
        do {
            let suggestions = try await model.client.searchHints(for: account, query: term, limit: 24)
            guard isCurrent(id, context) else { return }
            hints = suggestions
        } catch { model.handle(error, account: account) }
    }

    private func vocabularyRequests(_ context: Context) async -> [CatalogPageRequest] {
        guard case .keyword(let term) = context.intent, context.scope != .people else { return [] }
        do {
            let vocabulary = try await model.catalogVocabulary(for: account)
            return await Task.detached(priority: .userInitiated) {
                context.aliasRequests(for: vocabulary, term: term)
            }.value
        } catch {
            model.handle(error, account: account)
            return []
        }
    }

    private func open(_ hint: SearchHint) async {
        let request = generation
        let context = context
        let selection = UUID()
        hintRequest = selection
        hintIssue = nil
        do {
            let item = try await model.client.item(for: account, id: hint.id)
            guard isCurrent(request, context), hintRequest == selection else { return }
            remember(context.intent.term)
            destination = item
        } catch {
            guard isCurrent(request, context), hintRequest == selection else { return }
            model.handle(error, account: account)
            hintIssue = arcMessage(error)
        }
    }

    private func isCurrent(_ id: UUID, _ context: Context) -> Bool {
        generation == id && self.context == context && model.isCurrent(account) && !Task.isCancelled
    }

    private func remember(_ value: String) {
        guard !value.isEmpty else { return }
        let term = String(value.prefix(120))
        recentSearches.removeAll { $0.caseInsensitiveCompare(term) == .orderedSame }
        recentSearches.insert(term, at: 0)
        recentSearches = Array(recentSearches.prefix(12))
        saveHistory()
    }

    private func saveHistory() { UserDefaults.standard.set(recentSearches, forKey: historyKey) }

    private enum Scope: String, CaseIterable, Sendable {
        case all = "全部", videos = "影片", collections = "剧集与合集", people = "演员"
        var kinds: [String] {
            switch self {
            case .all: CatalogSearchMatching.browseKinds
            case .videos: CatalogSearchMatching.videoKinds
            case .collections: CatalogSearchMatching.collectionKinds
            case .people: []
            }
        }
        func accepts(_ kind: String) -> Bool { kinds.contains(kind) || (kind == "Person" && (self == .all || self == .people)) }
    }

    private struct Context: Equatable, Sendable {
        let intent: SearchIntent
        let scope: Scope
        let filters: CatalogVideoFilter
        let sort: MediaSort

        func mediaRequests() -> [CatalogPageRequest] {
            guard scope != .people else { return [] }
            let base = filters.mediaFilter(MediaFilter(includeItemTypes: scope.kinds, recursive: true))
            var filter = base
            let term: String?
            switch intent {
            case .keyword(let value): term = value
            case .tag(let tag): filter.tags = [tag]; term = nil
            case .genre(let genre): filter.genres = [genre]; term = nil
            case .studio(let studio): filter.studios = [studio]; term = nil
            }
            return makeRequests(filter: filter, term: term)
        }

        func aliasRequests(for vocabulary: LibraryFilters, term: String) -> [CatalogPageRequest] {
            let tags = vocabulary.tags.filter { CatalogSearchMatching.matchesTag($0, query: term) }
            let genres = vocabulary.genres.map(\.name).filter { CatalogSearchMatching.matches($0, query: term) }
            let base = filters.mediaFilter(MediaFilter(includeItemTypes: scope.kinds, recursive: true))
            var requests: [CatalogPageRequest] = []
            if !tags.isEmpty {
                var tagged = base
                tagged.tags = Array(tags.prefix(20))
                requests += makeRequests(filter: tagged, term: nil)
            }
            if !genres.isEmpty {
                var categorized = base
                categorized.genres = Array(genres.prefix(12))
                requests += makeRequests(filter: categorized, term: nil)
            }
            return requests
        }

        func makeRequests(filter: MediaFilter, term: String?) -> [CatalogPageRequest] {
            CatalogSearchMatching.vrVariants(filter, enabled: filters.vr).map { CatalogPageRequest(term: term, sort: sort, filter: $0) }
        }
    }

    private struct PageMarker: Hashable {
        let media: [Int?]
        let people: Int?
    }
}
