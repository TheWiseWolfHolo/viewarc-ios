import SwiftUI
import ViewArcCore

@MainActor
struct PersonDetailView: View {
    let model: AppModel
    let account: JellyfinAccount
    let personID: String
    let name: String
    var initial: MediaItem?
    var initialTag: String?
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @State private var person: MediaItem?
    @State private var works: [MediaItem] = []
    @State private var workIDs = CatalogPageIDs()
    @State private var profileIssue: String?
    @State private var worksIssue: String?
    @State private var filters = CatalogVideoFilter()
    @State private var sort = MediaSort.releaseDateDescending
    @State private var loadedContext: Context?
    @State private var offsets: [Int?] = []
    @State private var loading = false
    @State private var generation = UUID()
    @State private var expanded = false
    @State private var replaceWorksOnSuccess = false
    @State private var scrolledPastHero = false

    private var regularWidth: Bool { ArcLayout.isRegularWidth(horizontalSizeClass) }
    private var headerHeight: CGFloat { verticalSizeClass == .compact ? 210 : 272 }
    private var context: Context { Context(personID: personID, sort: sort, filters: filters) }
    private var profile: MediaItem? { person?.id == personID ? person : initial }
    private var visibleWorks: [MediaItem] { loadedContext == context ? works : [] }

    var body: some View {
        let height = headerHeight
        ScrollView {
            personHeader
            VStack(alignment: .leading, spacing: 18) {
                if let profileIssue {
                    Text(profileIssue).font(.caption).foregroundStyle(ArcTheme.warning)
                    Button("重新载入人物资料") { Task { await loadProfile() } }.font(.caption)
                }
                if let overview = profile?.overview?.trimmingCharacters(in: .whitespacesAndNewlines), !overview.isEmpty {
                    MediaSynopsis(text: overview, expanded: $expanded)
                }
                HStack {
                    ArcSectionHeader(title: "参演作品")
                    Spacer()
                    CatalogSortMenu(sort: $sort)
                }
                CatalogVideoFilterPills(filters: $filters)
                worksGrid
            }
            .padding(ArcLayout.pageInset(regularWidth: regularWidth)).frame(maxWidth: 1060).frame(maxWidth: .infinity)
        }
        .background(ArcPalette.background)
        .ignoresSafeArea(.container, edges: .top)
        .onScrollGeometryChange(for: Bool.self) { geometry in
            geometry.contentOffset.y + geometry.contentInsets.top > height * 0.65
        } action: { _, visible in
            withAnimation(.easeOut(duration: 0.2)) { scrolledPastHero = visible }
        }
        .navigationTitle(scrolledPastHero ? (profile?.name ?? name) : "").navigationBarTitleDisplayMode(.inline)
        .toolbar(.visible, for: .navigationBar)
        .toolbarBackground(.ultraThinMaterial, for: .navigationBar)
        .toolbarBackground(scrolledPastHero ? .visible : .hidden, for: .navigationBar)
        .toolbar {
            if let profile {
                ToolbarItem(placement: .topBarTrailing) {
                    let favorite = model.userData.value(.favorite, item: profile, account: account)
                    Button {
                        Task { await setFavorite(profile, favorite: !favorite) }
                    } label: {
                        Image(systemName: favorite ? "heart.fill" : "heart")
                            .foregroundStyle(favorite ? ArcTheme.favorite : ArcTheme.textPrimary)
                            .symbolEffect(.bounce, value: favorite)
                    }
                    .accessibilityLabel(favorite ? "取消收藏演员" : "收藏演员")
                    .disabled(model.userData.isPending(.favorite, item: profile, account: account))
                }
            }
        }
        .task(id: personID) { await loadProfile() }
        .task(id: context) { await reloadWorks() }
        .refreshable {
            async let profile: Void = loadProfile()
            async let works: Void = reloadWorks()
            _ = await (profile, works)
        }
    }

    private var personHeader: some View {
        GeometryReader { proxy in
            let name = profile?.name ?? self.name
            let tag = profile?.primaryImageTag ?? initialTag
            ZStack(alignment: .bottom) {
                PersonPortrait(model: model, account: account, personID: personID, name: name, tag: tag, diameter: 280)
                    .scaleEffect(max(1, proxy.size.width / 224))
                    .blur(radius: 48).opacity(0.32)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .overlay { LinearGradient(colors: [.clear, ArcPalette.background], startPoint: .top, endPoint: .bottom) }
                    .clipped()
                HStack(alignment: .bottom, spacing: 14) {
                    PersonPortrait(model: model, account: account, personID: personID, name: name, tag: tag, diameter: 112)
                        .overlay { Circle().strokeBorder(ArcTheme.glassSpecularBorder, lineWidth: 1) }
                        .shadow(color: .black.opacity(0.28), radius: 16, x: 0, y: 6)
                    VStack(alignment: .leading, spacing: 5) {
                        Text(name).font(.title.bold()).accessibilityAddTraits(.isHeader)
                        if let date = profile?.birthDate, !date.isEmpty {
                            Text(date.split(separator: "T", maxSplits: 1).first.map(String.init) ?? date)
                                .font(.subheadline).foregroundStyle(ArcTheme.textSecondary)
                        }
                        if let place = profile?.birthPlace, !place.isEmpty {
                            Text(place).font(.subheadline).foregroundStyle(ArcTheme.textSecondary)
                        }
                    }
                    Spacer(minLength: 0)
                }.padding(.horizontal, ArcLayout.pageInset(regularWidth: regularWidth)).padding(.bottom, 16)
            }
        }
        .frame(height: headerHeight)
    }

    @ViewBuilder private var worksGrid: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: regularWidth ? 152 : 124), spacing: 12)], spacing: 16) {
            ForEach(visibleWorks) { item in
                NavigationLink(value: item) { MediaCard(model: model, account: account, item: item, ratio: 2 / 3) }
                    .buttonStyle(ArcCardPressStyle())
            }
        }
        if let worksIssue {
            LoadProblem(message: worksIssue) { Task { await loadWorksPage() } }
        } else if loading || loadedContext != context {
            if visibleWorks.isEmpty { ArcSkeletonGrid(regularWidth: regularWidth) }
            else { ProgressView().frame(maxWidth: .infinity) }
        } else if offsets.contains(where: { $0 != nil }) {
            Button("载入更多作品") { Task { await loadWorksPage() } }
                .frame(maxWidth: .infinity, minHeight: 44)
                .id(offsets)
                .onScrollVisibilityChange(threshold: 0.25) { visible in
                    if visible { Task { await loadWorksPage() } }
                }
        } else if visibleWorks.isEmpty {
            ContentUnavailableView("没有匹配作品", systemImage: "film")
        }
    }

    private func loadProfile() async {
        let revision = model.userData.revision
        do {
            let loaded = try await model.client.item(for: account, id: personID)
            guard !Task.isCancelled, model.isCurrent(account) else { return }
            model.userData.reconcile(loaded, account: account, since: revision)
            person = loaded
            profileIssue = nil
        } catch is CancellationError {
            return
        } catch {
            guard model.isCurrent(account) else { return }
            model.handle(error, account: account)
            profileIssue = arcMessage(error)
        }
    }

    private func setFavorite(_ item: MediaItem, favorite: Bool) async {
        do { try await model.updateUserData(.favorite, value: favorite, item: item, account: account) }
        catch is CancellationError { return }
        catch { model.accountIssue = arcMessage(error) }
    }

    private func reloadWorks() async {
        generation = UUID()
        replaceWorksOnSuccess = loadedContext == context && !works.isEmpty
        if !replaceWorksOnSuccess { works = []; workIDs.reset() }
        loadedContext = context
        worksIssue = nil
        let base = MediaFilter(includeItemTypes: CatalogSearchMatching.browseKinds, personIDs: [personID], recursive: true)
        offsets = CatalogSearchMatching.vrVariants(filters.mediaFilter(base), enabled: filters.vr).map { _ in 0 }
        loading = false
        await loadWorksPage()
    }

    private func loadWorksPage() async {
        guard !loading, !Task.isCancelled, loadedContext == context, offsets.contains(where: { $0 != nil }) else { return }
        let request = generation
        let context = context
        let revision = model.userData.revision
        let base = MediaFilter(includeItemTypes: CatalogSearchMatching.browseKinds, personIDs: [personID], recursive: true)
        let variants = CatalogSearchMatching.vrVariants(context.filters.mediaFilter(base), enabled: context.filters.vr)
        let requests = variants.map { CatalogPageRequest(sort: context.sort, filter: $0) }
        loading = true
        worksIssue = nil
        defer { if request == generation { loading = false } }
        let results = await fetchCatalogPages(client: model.client, account: account, requests: requests, offsets: offsets, limit: 48)
        guard request == generation, !Task.isCancelled, model.isCurrent(account), context == self.context else { return }
        if replaceWorksOnSuccess, results.contains(where: {
            if case .success = $0.result { return true }
            return false
        }) {
            works = []
            workIDs.reset()
            replaceWorksOnSuccess = false
        }
        var additions: [MediaItem] = []
        for response in results {
            switch response.result {
            case .success(let page):
                model.userData.reconcile(page.items, account: account, since: revision)
                additions += page.items.filter {
                    (!context.filters.vr || CatalogSearchMatching.isVR($0)) && workIDs.insert($0.id)
                }
                offsets[response.index] = page.nextOffset
            case .failure(let error):
                if error is CancellationError { continue }
                model.handle(error, account: account)
                worksIssue = arcMessage(error)
            }
        }
        appendMedia(additions, to: &works, by: requests.count > 1 ? context.sort : .serverDefault)
    }

    private struct Context: Equatable {
        let personID: String
        let sort: MediaSort
        let filters: CatalogVideoFilter
    }
}

@MainActor
struct FavoritesView: View {
    let model: AppModel
    let account: JellyfinAccount
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @State private var entries: [MediaItem] = []
    @State private var entryIDs = CatalogPageIDs()
    @State private var scope = Scope.all
    @State private var offset: Int? = 0
    @State private var loading = false
    @State private var issue: String?
    @State private var generation = UUID()

    private var regularWidth: Bool { ArcLayout.isRegularWidth(horizontalSizeClass) }
    private var visible: [MediaItem] {
        entries.filter { scope.accepts($0) && model.userData.value(.favorite, item: $0, account: account) }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                ScrollView(.horizontal) {
                    HStack(spacing: 7) {
                        ForEach(Scope.allCases, id: \.self) { item in
                            ArcFilterPill(title: item.rawValue, selected: scope == item) { scope = item }
                        }
                    }
                }.scrollIndicators(.hidden).scrollClipDisabled()
                let visible = visible
                if visible.isEmpty, !loading, offset == nil, issue == nil {
                    ContentUnavailableView("没有收藏", systemImage: "heart")
                }
                CatalogPeopleShelf(model: model, account: account, people: visible.filter { $0.kind == "Person" })
                grid(visible.filter { $0.kind != "Person" })
                if visible.isEmpty, issue == nil, loading || offset == 0 {
                    ArcSkeletonGrid(regularWidth: regularWidth)
                } else if loading {
                    ProgressView().frame(maxWidth: .infinity)
                } else if let offset, issue == nil {
                    Button("载入更多收藏") { Task { await load() } }
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .id(offset)
                        .onScrollVisibilityChange(threshold: 0.25) { visible in
                            if visible { Task { await load() } }
                        }
                }
                if let issue { LoadProblem(message: issue) { Task { await load() } } }
            }
            .padding(16).frame(maxWidth: 1060).frame(maxWidth: .infinity)
        }
        .background(ArcPalette.background).navigationTitle("收藏").navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if !regularWidth {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("设置", systemImage: "gearshape") { model.requestedTab = "settings" }
                }
            }
        }
        .task(id: scope) { await reload(clear: true) }
        .onChange(of: model.favoritesRevision) { _, _ in
            guard let change = model.latestFavoriteChange, scope.accepts(change.item) else { return }
            let hasEntry = entries.contains { $0.id == change.item.id }
            if change.value, !hasEntry { _ = entryIDs.insert(change.item.id); entries.insert(change.item, at: 0) }
            if !change.value, hasEntry, let offset, offset > 0 {
                generation = UUID()
                loading = false
                self.offset = offset - 1
            }
        }
        .refreshable { await reload(clear: false) }
    }

    private func grid(_ entries: [MediaItem]) -> some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: regularWidth ? 152 : 124), spacing: 12)], spacing: 16) {
            ForEach(entries) { item in
                NavigationLink(value: item) {
                    MediaCard(model: model, account: account, item: item, ratio: 2 / 3)
                }.buttonStyle(ArcCardPressStyle())
            }
        }
    }

    private func reload(clear: Bool) async {
        generation = UUID()
        if clear { entries = []; entryIDs.reset() }
        offset = 0
        loading = false
        await load()
    }

    private func load() async {
        guard let offset, !loading, !Task.isCancelled else { return }
        loading = true
        issue = nil
        let request = generation
        let scope = scope
        let revision = model.userData.revision
        defer { if request == generation { loading = false } }
        do {
            let filter = MediaFilter(isFavorite: true, includeItemTypes: scope.kinds, recursive: true)
            let page = try await model.client.items(for: account, filter: filter, offset: offset, limit: 72)
            guard request == generation, !Task.isCancelled, model.isCurrent(account), self.scope == scope else { return }
            model.userData.reconcile(page.items, account: account, since: revision)
            if offset == 0 { entries = []; entryIDs.reset() }
            entries.append(contentsOf: page.items.filter { entryIDs.insert($0.id) })
            self.offset = page.nextOffset
        } catch is CancellationError {
            return
        } catch {
            guard request == generation, model.isCurrent(account) else { return }
            model.handle(error, account: account)
            issue = arcMessage(error)
        }
    }

    private enum Scope: String, CaseIterable {
        case all = "全部", movies = "影片", series = "剧集", people = "演员"
        var kinds: [String] {
            switch self {
            case .all: []
            case .movies: ["Movie", "Video"]
            case .series: ["Episode", "Series"]
            case .people: ["Person"]
            }
        }
        func accepts(_ item: MediaItem) -> Bool { self == .all || kinds.contains(item.kind) }
    }
}

@MainActor
struct CatalogPeopleShelf: View {
    let model: AppModel
    let account: JellyfinAccount
    let people: [MediaItem]
    var onSelect: (() -> Void)? = nil

    var body: some View {
        if !people.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                ArcSectionHeader(title: "演员")
                ScrollView(.horizontal) {
                    LazyHStack(alignment: .top, spacing: 12) {
                        ForEach(people) { person in
                            Button {
                                onSelect?()
                                model.open(person)
                            } label: {
                                VStack(spacing: 6) {
                                    PersonPortrait(model: model, account: account, personID: person.id,
                                                   name: person.name, tag: person.primaryImageTag)
                                        .overlay(alignment: .bottomTrailing) {
                                            if model.userData.value(.favorite, item: person, account: account) {
                                                Image(systemName: "heart.fill").font(.caption).foregroundStyle(ArcTheme.favorite)
                                                    .padding(5).background(.regularMaterial, in: Circle())
                                                    .accessibilityLabel("已收藏")
                                            }
                                        }
                                    Text(person.name).font(.subheadline).foregroundStyle(ArcTheme.textPrimary)
                                        .lineLimit(2).multilineTextAlignment(.center)
                                }.frame(width: 94)
                            }
                            .buttonStyle(ArcCardPressStyle())
                            .contextMenu { CatalogItemActions(model: model, account: account, item: person) }
                        }
                    }.scrollTargetLayout()
                }
                .scrollTargetBehavior(.viewAligned(limitBehavior: .never)).scrollIndicators(.hidden).scrollClipDisabled()
            }
        }
    }
}
