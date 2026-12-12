import SwiftUI
import ViewArcCore

@MainActor
struct GlobalSearchView: View {
    let model: AppModel
    let account: JellyfinAccount
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @State private var text = ""
    @State private var facet: SearchIntent?
    @State private var scope = Scope.all
    @State private var filters = CatalogVideoFilter()
    @State private var sort = MediaSort.serverDefault
    @State private var recentSearches: [String] = []
    @State private var vocabulary: LibraryFilters?
    @State private var media: [MediaItem] = []
    @State private var mediaIDs = CatalogPageIDs()
    @State private var personIDs = CatalogPageIDs()
    @State private var suggestions: [MediaItem] = []
    @State private var people: [MediaItem] = []
    @State private var storedRequest: Context?
    @State private var generation = UUID()
    @State private var requests: [CatalogPageRequest] = []
    @State private var offsets: [Int?] = []
    @State private var peopleOffset: Int? = nil
    @State private var busy = false
    @State private var mediaIssues: [Int: String] = [:]
    @State private var peopleIssue: String?

    private var regularWidth: Bool { ArcLayout.isRegularWidth(horizontalSizeClass) }
    private var query: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var activeIntent: SearchIntent {
        facet.flatMap { $0.term.trimmingCharacters(in: .whitespacesAndNewlines) == query ? $0 : nil } ?? .keyword(query)
    }
    private var context: Context { Context(intent: activeIntent, scope: scope, filters: filters, sort: sort) }
    private var historyKey: String { "catalog.searchHistory." + AppModel.preferenceID(account.profile.id) }
    private var videos: [MediaItem] { media.filter { CatalogSearchMatching.videoKinds.contains($0.kind) } }
    private var collections: [MediaItem] { media.filter { CatalogSearchMatching.collectionKinds.contains($0.kind) } }
    private var hasContent: Bool { !media.isEmpty || !people.isEmpty }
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
        .background(ArcPalette.background)
        .safeAreaInset(edge: .top, spacing: 0) { if !query.isEmpty { searchControls } }
        .navigationTitle("搜索").navigationBarTitleDisplayMode(.inline)
        .searchable(text: $text, prompt: "搜索影片、演员、标签")
        .onSubmit(of: .search) { remember(query) }
        .onChange(of: model.searchRequest, initial: true) { _, request in
            guard let request else { return }
            selectFacet(request.intent)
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
            if scope != .people {
                HStack(spacing: 4) {
                    CatalogVideoFilterPills(filters: $filters, showsFavorite: true)
                    CatalogSortMenu(sort: $sort, allowsRelevance: true, iconOnly: true)
                }
            }
        }
        .padding(.horizontal, ArcLayout.pageInset(regularWidth: regularWidth))
        .padding(.top, 6)
        .padding(.bottom, scope != .people ? 4 : 8)
        .background(ArcPalette.background.opacity(0.92))
        .overlay(alignment: .bottom) { Rectangle().fill(ArcTheme.strokeHairline).frame(height: 0.5) }
    }

    @ViewBuilder private var discovery: some View {
        NavigationLink {
            DialogueSearchView(model: model, account: account)
        } label: {
            Label("搜索本机对白库", systemImage: "text.quote").frame(minHeight: 44)
        }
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
        if let vocabulary {
            discoveryShelf("流派", entries: Array(Set(vocabulary.genres.map(\.name))).sorted(), intent: SearchIntent.genre)
            discoveryShelf("标签", entries: Array(Set(visibleMediaTags(vocabulary.tags))).sorted(), intent: SearchIntent.tag)
        }
    }

    @ViewBuilder private func discoveryShelf(_ title: String, entries: [String], intent: @escaping (String) -> SearchIntent) -> some View {
        if !entries.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                ArcSectionHeader(title: title)
                ScrollView(.horizontal) {
                    LazyHStack(spacing: 6) {
                        ForEach(entries, id: \.self) { entry in
                            ArcFilterPill(title: entry) {
                                selectFacet(intent(entry))
                                remember(entry)
                            }
                        }
                    }
                }.scrollIndicators(.hidden)
            }
        }
    }

    @ViewBuilder private var results: some View {
        if storedRequest == context, !hasContent, !suggestions.isEmpty {
            posterGrid("这台设备上最近浏览的内容", entries: suggestions)
            if busy { ProgressView("正在搜索服务器…") }
            if let issue {
                Text(issue).font(.footnote).foregroundStyle(.secondary)
                Button("重试此页") { Task { await loadMore(retryingFailures: true) } }.disabled(busy)
            } else if !busy, hasMore {
                Button("载入更多结果") { Task { await loadMore() } }
            }
        } else if storedRequest != context || (busy && !hasContent) {
            ArcSkeletonGrid(regularWidth: regularWidth)
        } else {
            posterGrid("影片与视频", entries: videos)
            posterGrid("剧集与合集", entries: collections)
            CatalogPeopleShelf(model: model, account: account, people: people) {
                remember(query)
            }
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
            if busy {
                ProgressView().progressViewStyle(.linear)
            } else if hasMore {
                Button("载入更多结果") { Task { await loadMore() } }
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .id(PageMarker(media: offsets, people: peopleOffset))
                    .onScrollVisibilityChange(threshold: 0.25) { visible in
                        if visible, issue == nil { Task { await loadMore() } }
                    }
            }
        }
    }

    @ViewBuilder private func posterGrid(_ title: String, entries: [MediaItem]) -> some View {
        if !entries.isEmpty {
            ArcSectionHeader(title: title)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: regularWidth ? 152 : 124), spacing: 12)], spacing: 14) {
                ForEach(entries) { item in
                    NavigationLink(value: item) {
                        MediaCard(model: model, account: account, item: item, ratio: 2 / 3)
                    }
                    .buttonStyle(ArcCardPressStyle())
                    .simultaneousGesture(TapGesture().onEnded { remember(query) })
                }
            }
        }
    }

    private func selectFacet(_ intent: SearchIntent) {
        facet = intent
        text = intent.term
        scope = .all
        filters = CatalogVideoFilter()
    }

    private func loadDiscovery() async {
        recentSearches = UserDefaults.standard.stringArray(forKey: historyKey) ?? []
        do {
            let loaded = try await model.catalogVocabulary(for: account)
            guard !Task.isCancelled, model.isCurrent(account) else { return }
            vocabulary = loaded
        } catch is CancellationError {
            return
        } catch { model.handle(error, account: account) }
    }

    private func run(_ context: Context) async {
        let id = UUID()
        generation = id
        storedRequest = context
        let previous = self.media
        media = []
        people = []
        mediaIDs.reset()
        personIDs.reset()
        suggestions = []
        mediaIssues = [:]
        peopleIssue = nil
        requests = []
        offsets = []
        peopleOffset = nil
        busy = !context.intent.term.isEmpty
        guard busy else { return }
        defer { if id == generation { busy = false } }
        if case .keyword(let term) = context.intent {
            let clock = ContinuousClock()
            let deadline = clock.now.advanced(by: .milliseconds(240))
            if context.scope != .people, context.filters == CatalogVideoFilter(), context.sort == .serverDefault {
                let groups = [previous] + model.catalogCache.searchCandidates(for: account.profile)
                let kinds = context.scope.kinds
                let search = Task.detached(priority: .userInitiated) {
                    var found: [MediaItem] = []
                    var seen = Set<String>()
                    for item in groups.joined() {
                        if Task.isCancelled || found.count == 16 { break }
                        if kinds.contains(item.kind), seen.insert(item.id).inserted,
                           item.name.localizedCaseInsensitiveContains(term) { found.append(item) }
                    }
                    return found
                }
                let found = await withTaskCancellationHandler { await search.value } onCancel: { search.cancel() }
                guard isCurrent(id, context) else { return }
                suggestions = found
            }
            do { try await clock.sleep(until: deadline) }
            catch { return }
        }
        guard isCurrent(id, context) else { return }

        requests = context.mediaRequests()
        offsets = requests.map { _ in 0 }
        if case .keyword = context.intent, context.scope == .all || context.scope == .people {
            peopleOffset = 0
        }
        async let mediaPage: Void = loadMedia(id: id, context: context)
        async let peoplePage: Void = loadPeople(id: id, context: context)
        async let aliases = vocabularyRequests(context)
        _ = await (mediaPage, peoplePage)
        let aliasRequests = await aliases
        guard isCurrent(id, context) else { return }
        var knownRequests = Set(requests)
        let additional = aliasRequests.filter { knownRequests.insert($0).inserted }
        guard !additional.isEmpty else { return }
        let firstAlias = requests.count
        if firstAlias == 1 { media = sortedMedia(media, by: context.sort) }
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
        var additions: [MediaItem] = []
        for page in pages {
            switch page.result {
            case .success(let value):
                mediaIssues[page.index] = nil
                model.userData.reconcile(value.items, account: account, since: revision)
                additions += value.items.filter { item in
                    context.scope.accepts(item.kind) &&
                        (!context.filters.vr || CatalogSearchMatching.isVR(item)) && mediaIDs.insert(item.id)
                }
                offsets[page.index] = value.nextOffset
            case .failure(let error):
                if error is CancellationError { continue }
                model.handle(error, account: account)
                mediaIssues[page.index] = arcMessage(error)
            }
        }
        appendMedia(additions, to: &media, by: currentRequests.count > 1 ? context.sort : .serverDefault)
        if !media.isEmpty || mediaIssues.isEmpty { suggestions = [] }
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
            people.append(contentsOf: page.items.filter { $0.kind == "Person" && personIDs.insert($0.id) })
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
