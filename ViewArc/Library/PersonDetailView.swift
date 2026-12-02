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
    @State private var person: MediaItem?
    @State private var works: [MediaItem] = []
    @State private var profileIssue: String?
    @State private var worksIssue: String?
    @State private var filters = CatalogVideoFilter()
    @State private var sort = MediaSort.releaseDateDescending
    @State private var loadedContext: Context?
    @State private var offsets: [Int?] = []
    @State private var total: Int?
    @State private var loading = false
    @State private var generation = UUID()
    @State private var expanded = false

    private var context: Context { Context(sort: sort, filters: filters) }
    private var profile: MediaItem? { person ?? initial }
    private var visibleWorks: [MediaItem] { loadedContext == context ? works : [] }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                personHeader
                if let profileIssue {
                    Text(profileIssue).font(.caption).foregroundStyle(ArcTheme.warning)
                    Button("重新载入人物资料") { Task { await loadProfile() } }.font(.caption)
                }
                if let overview = profile?.overview?.trimmingCharacters(in: .whitespacesAndNewlines), !overview.isEmpty {
                    Text(overview).foregroundStyle(ArcTheme.textSecondary).lineSpacing(4).lineLimit(expanded ? nil : 3)
                    if overview.count > 100 {
                        Button(expanded ? "收起简介" : "展开简介") { expanded.toggle() }.font(.subheadline)
                    }
                }
                HStack {
                    ArcSectionHeader(title: total.map { "参演作品 · \($0)" } ?? "参演作品")
                    CatalogSortMenu(sort: $sort)
                }
                CatalogVideoFilterPills(filters: $filters)
                worksGrid
            }
            .padding(16).frame(maxWidth: 1060).frame(maxWidth: .infinity)
        }
        .background(ArcPalette.background)
        .navigationTitle(profile?.name ?? name).navigationBarTitleDisplayMode(.inline)
        .navigationDestination(for: MediaItem.self) { CatalogDestination(model: model, account: account, item: $0) }
        .task(id: personID) { await loadProfile() }
        .task(id: context) { await reloadWorks() }
        .refreshable {
            async let profile: Void = loadProfile()
            async let works: Void = reloadWorks()
            _ = await (profile, works)
        }
    }

    private var personHeader: some View {
        HStack(spacing: 16) {
            PersonPortrait(model: model, account: account, personID: personID, name: profile?.name ?? name,
                           tag: profile?.primaryImageTag ?? initialTag, diameter: 100)
            VStack(alignment: .leading, spacing: 5) {
                Text(profile?.name ?? name).font(.system(size: 27, weight: .bold)).accessibilityAddTraits(.isHeader)
                if let date = profile?.birthDate, !date.isEmpty {
                    let value = date.split(separator: "T", maxSplits: 1).first.map(String.init) ?? date
                    Text(value).font(.subheadline).foregroundStyle(ArcTheme.textSecondary)
                }
                if let place = profile?.birthPlace, !place.isEmpty {
                    Text(place).font(.subheadline).foregroundStyle(ArcTheme.textSecondary)
                }
            }
            Spacer(minLength: 6)
            if let profile {
                let favorite = model.userData.value(.favorite, item: profile, account: account)
                ArcGlassCircleButton(title: favorite ? "取消收藏演员" : "收藏演员", symbol: favorite ? "heart.fill" : "heart") {
                    Task { await setFavorite(profile, favorite: !favorite) }
                }
                .foregroundStyle(favorite ? ArcTheme.favorite : ArcTheme.textPrimary)
                .disabled(model.userData.isPending(.favorite, item: profile, account: account))
            }
        }
    }

    @ViewBuilder private var worksGrid: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 108), spacing: 12)], spacing: 16) {
            ForEach(visibleWorks) { item in
                NavigationLink(value: item) { MediaCard(model: model, account: account, item: item, ratio: 2 / 3) }
                    .buttonStyle(.plain)
            }
        }
        if let worksIssue {
            LoadProblem(message: worksIssue) { Task { await loadWorksPage() } }
        } else if loading || loadedContext != context {
            ProgressView().frame(maxWidth: .infinity)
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
        loadedContext = context
        works = []
        worksIssue = nil
        total = nil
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
        var seen = Set(works.map(\.id))
        for response in results {
            switch response.result {
            case .success(let page):
                model.userData.reconcile(page.items, account: account, since: revision)
                works += page.items.filter { seen.insert($0.id).inserted }
                offsets[response.index] = page.nextOffset
                if requests.count == 1 { total = page.totalCount }
            case .failure(let error):
                if error is CancellationError { continue }
                model.handle(error, account: account)
                worksIssue = arcMessage(error)
            }
        }
        if requests.count > 1 {
            works = sortedMedia(works, by: context.sort)
            if !offsets.contains(where: { $0 != nil }) { total = works.count }
        }
    }

    private struct Context: Equatable {
        let sort: MediaSort
        let filters: CatalogVideoFilter
    }
}

@MainActor
struct FavoritesView: View {
    let model: AppModel
    let account: JellyfinAccount
    @State private var entries: [MediaItem] = []
    @State private var scope = Scope.all
    @State private var offset: Int? = 0
    @State private var loading = false
    @State private var issue: String?
    @State private var generation = UUID()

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
                }.scrollIndicators(.hidden)
                if let issue { LoadProblem(message: issue) { Task { await load() } } }
                if visible.isEmpty, !loading, offset == nil, issue == nil {
                    ContentUnavailableView("没有收藏", systemImage: "heart")
                }
                grid
                if loading {
                    ProgressView().frame(maxWidth: .infinity)
                } else if let offset, issue == nil {
                    Button("载入更多收藏") { Task { await load() } }
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .id(offset)
                        .onScrollVisibilityChange(threshold: 0.25) { visible in
                            if visible { Task { await load() } }
                        }
                }
            }
            .padding(16).frame(maxWidth: 1060).frame(maxWidth: .infinity)
        }
        .background(ArcPalette.background).navigationTitle("收藏").navigationBarTitleDisplayMode(.inline)
        .navigationDestination(for: MediaItem.self) { CatalogDestination(model: model, account: account, item: $0) }
        .task(id: scope) { await reload(clear: true) }
        .onChange(of: model.favoritesRevision) { _, _ in
            Task { await reload(clear: false) }
        }
        .refreshable { await reload(clear: false) }
    }

    private var grid: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 108), spacing: 12)], spacing: 16) {
            ForEach(visible) { item in
                NavigationLink(value: item) {
                    if item.kind == "Person" {
                        VStack(spacing: 6) {
                            PersonPortrait(model: model, account: account, personID: item.id, name: item.name, tag: item.primaryImageTag)
                                .overlay(alignment: .bottomTrailing) {
                                    Image(systemName: "heart.fill").font(.caption).foregroundStyle(ArcTheme.favorite)
                                        .padding(5).background(.regularMaterial, in: Circle())
                                }
                            Text(item.name).font(.subheadline).lineLimit(2).multilineTextAlignment(.center)
                        }
                        .frame(maxWidth: .infinity)
                        .contextMenu { CatalogItemActions(model: model, account: account, item: item) }
                    } else {
                        MediaCard(model: model, account: account, item: item, ratio: 2 / 3)
                    }
                }.buttonStyle(.plain)
            }
        }
    }

    private func reload(clear: Bool) async {
        generation = UUID()
        if clear { entries = [] }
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
            if offset == 0 { entries = [] }
            var seen = Set(entries.map(\.id))
            entries += page.items.filter { seen.insert($0.id).inserted }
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
            case .all: ["Movie", "Video", "Episode", "Series", "Person"]
            case .movies: ["Movie", "Video"]
            case .series: ["Episode", "Series"]
            case .people: ["Person"]
            }
        }
        func accepts(_ item: MediaItem) -> Bool { kinds.contains(item.kind) }
    }
}
