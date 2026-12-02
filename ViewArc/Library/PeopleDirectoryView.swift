import SwiftUI
import ViewArcCore

@MainActor
struct PeopleDirectoryView: View {
    let model: AppModel
    let account: JellyfinAccount
    var initialLibrary: MediaItem?
    @State private var libraries: [MediaItem] = []
    @State private var selectedLibrary: MediaItem?
    @State private var text = ""
    @State private var mode: Mode = .actors
    @State private var sort: MediaSort = .nameAscending
    @State private var fromLetter: String?
    @State private var entries: [PersonEntry] = []
    @State private var knownEntries: [KnownScope: [PersonEntry]] = [:]
    @State private var knownFavorites: [String: MediaItem] = [:]
    @State private var loadedContext: Context?
    @State private var generation = UUID()
    @State private var offset: Int? = 0
    @State private var total: Int?
    @State private var loading = false
    @State private var error: String?
    @State private var pagingSupport: Bool?

    init(model: AppModel, account: JellyfinAccount, initialLibrary: MediaItem? = nil) {
        self.model = model
        self.account = account
        self.initialLibrary = initialLibrary
        _selectedLibrary = State(initialValue: initialLibrary)
    }

    private var context: Context {
        Context(libraryID: selectedLibrary?.id,
                term: text.trimmingCharacters(in: .whitespacesAndNewlines),
                mode: mode, sort: sort, fromLetter: fromLetter)
    }

    private var currentEntries: [PersonEntry] {
        guard loadedContext == context else { return [] }
        let visible = entries.filter { entry in
            if mode == .favorites, !isFavorite(entry) { return false }
            if let fromLetter, entry.name.localizedStandardCompare(fromLetter) == .orderedAscending { return false }
            return true
        }
        if sort == .random { return visible }
        return visible.sorted { lhs, rhs in
            let order = lhs.name.localizedStandardCompare(rhs.name)
            return sort == .nameDescending ? order == .orderedDescending : order == .orderedAscending
        }
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 14) {
                controls
                if let total, loadedContext == context {
                    Text("\(total) 人").font(.caption).foregroundStyle(ArcTheme.textSecondary)
                }
                grid
                if !loading, loadedContext == context, offset == nil, currentEntries.isEmpty, error == nil {
                    ContentUnavailableView("没有匹配演员", systemImage: "person.2")
                }
                if let error {
                    LoadProblem(message: error) { Task { await loadPage() } }
                } else if loading || loadedContext != context {
                    ProgressView().frame(maxWidth: .infinity)
                } else if let offset {
                    Button("载入更多演员") { Task { await loadPage() } }
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .id(offset)
                        .onScrollVisibilityChange(threshold: 0.25) { visible in
                            if visible { Task { await loadPage() } }
                        }
                }
            }
            .padding(16).padding(.trailing, fromLetter != nil || text.isEmpty ? 20 : 0)
            .frame(maxWidth: 1080).frame(maxWidth: .infinity)
        }
        .overlay(alignment: .trailing) { if text.isEmpty, mode != .favorites { alphabet } }
        .background(ArcPalette.background)
        .navigationTitle(initialLibrary.map { "\($0.name) · 演员" } ?? "演员")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $text, prompt: "搜索演员")
        .toolbar {
            Menu {
                Picker("排列", selection: $sort) {
                    ForEach([MediaSort.nameAscending, .nameDescending, .random], id: \.self) { value in
                        Text(value.searchTitle).tag(value)
                    }
                }
            } label: {
                Label("排列演员", systemImage: "arrow.up.arrow.down")
            }
        }
        .task(id: context) { await reload(debounce: true) }
        .task { await loadLibraries() }
        .task(id: model.favoritesRevision) { await loadFavorites() }
        .refreshable { await reload(debounce: false) }
    }

    private var controls: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 6) {
                ForEach(Mode.allCases, id: \.self) { value in
                    ArcFilterPill(title: value.rawValue, selected: mode == value) { mode = value }
                }
                if !libraries.isEmpty {
                    Menu {
                        Button("全部媒体库") { selectedLibrary = nil }
                        ForEach(libraries) { library in
                            Button(library.name) { selectedLibrary = library }
                        }
                    } label: {
                        Label(selectedLibrary?.name ?? "按媒体库", systemImage: "rectangle.stack")
                            .font(.subheadline).frame(minHeight: 44)
                    }
                }
            }
        }.scrollIndicators(.hidden)
    }

    private var grid: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 94), spacing: 14)], spacing: 18) {
            ForEach(currentEntries) { entry in
                NavigationLink {
                    PersonDetailView(model: model, account: account, personID: entry.id, name: entry.name,
                                     initial: entry.item, initialTag: entry.tag)
                } label: {
                    VStack(spacing: 6) {
                        PersonPortrait(model: model, account: account, personID: entry.id, name: entry.name, tag: entry.tag)
                            .overlay(alignment: .bottomTrailing) {
                                if isFavorite(entry) {
                                    Image(systemName: "heart.fill").font(.caption)
                                        .foregroundStyle(ArcTheme.favorite)
                                        .padding(5).background(.regularMaterial, in: Circle())
                                }
                            }
                        Text(entry.name).font(.subheadline).lineLimit(2)
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity, alignment: .top)
                }
                .buttonStyle(.plain)
                .contextMenu {
                    let favorite = isFavorite(entry)
                    Button(favorite ? "取消收藏" : "收藏", systemImage: favorite ? "heart.slash" : "heart") {
                        Task { await setFavorite(entry, favorite: !favorite) }
                    }
                }
            }
        }
    }

    private var alphabet: some View {
        ScrollView(.vertical) {
            VStack(spacing: 2) {
                Button("全") { fromLetter = nil }.accessibilityLabel("所有首字母")
                ForEach(Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ"), id: \.self) { letter in
                    Button(String(letter)) {
                        fromLetter = String(letter)
                        if sort != .nameAscending { sort = .nameAscending }
                    }
                    .foregroundStyle(fromLetter == String(letter) ? ArcTheme.accent : ArcTheme.textSecondary)
                }
            }
        }
        .font(.system(size: 11, weight: .semibold, design: .monospaced))
        .buttonStyle(.plain).scrollIndicators(.hidden)
        .frame(width: 22)
        .background(.thinMaterial, in: Capsule())
        .padding(.vertical, 12)
    }

    private func reload(debounce: Bool) async {
        let requested = context
        let request = UUID()
        generation = request
        loadedContext = requested
        loading = true
        error = nil
        entries = []
        offset = 0
        total = nil
        if debounce, !requested.term.isEmpty {
            do { try await Task.sleep(for: .milliseconds(240)) }
            catch { return }
        }
        guard request == generation, !Task.isCancelled else { return }
        loading = false
        await loadPage()
    }

    private func loadPage() async {
        guard let offset, !loading, !Task.isCancelled, loadedContext == context else { return }
        let requested = context
        let request = generation
        let revision = model.userData.revision
        loading = true
        error = nil
        defer { if request == generation { loading = false } }
        do {
            let supportsPaging: Bool
            if let pagingSupport { supportsPaging = pagingSupport }
            else {
                supportsPaging = try await model.supportsScopedPeople(for: account)
                guard request == generation, !Task.isCancelled else { return }
                pagingSupport = supportsPaging
            }

            let response: (entries: [PersonEntry], next: Int?, total: Int?)
            if !supportsPaging, let parentID = requested.libraryID {
                response = try await scopedCredits(parentID, context: requested, offset: offset)
            } else {
                let page = try await model.client.personPage(
                    for: account, query: requested.term, parentID: requested.libraryID,
                    actorsOnly: requested.mode == .actors, favoritesOnly: requested.mode == .favorites,
                    fromLetter: requested.fromLetter, sort: requested.sort, offset: offset, supportsScopedPaging: supportsPaging
                )
                response = (page.items.map(PersonEntry.init(item:)), page.nextOffset, page.totalCount)
            }
            guard request == generation, !Task.isCancelled, model.isCurrent(account) else { return }
            model.userData.reconcile(response.entries.compactMap(\.item), account: account, since: revision)
            var seen = Set(entries.map(\.id))
            entries += response.entries.filter { seen.insert($0.id).inserted }
            let scope = KnownScope(libraryID: requested.libraryID, mode: requested.mode)
            let known = knownEntries[scope] ?? []
            if requested.term.isEmpty && requested.fromLetter == nil {
                var knownIDs = Set(known.map(\.id))
                knownEntries[scope] = known + response.entries.filter { knownIDs.insert($0.id).inserted }
            } else if !requested.term.isEmpty {
                entries += known.filter { CatalogSearchMatching.matches($0.name, query: requested.term) && seen.insert($0.id).inserted }
            }
            self.offset = response.next
            total = response.total
        } catch is CancellationError {
            return
        } catch {
            guard request == generation, model.isCurrent(account) else { return }
            model.handle(error, account: account)
            self.error = arcMessage(error)
        }
    }

    private func scopedCredits(_ parentID: String, context: Context, offset: Int) async throws
        -> (entries: [PersonEntry], next: Int?, total: Int?) {
        let filter = MediaFilter(includeItemTypes: CatalogSearchMatching.browseKinds, recursive: true)
        let page = try await model.client.items(for: account, parentID: parentID, sort: context.sort,
                                                filter: filter, offset: offset, limit: 40, includePeople: true)
        var seen = Set<String>()
        let people = page.items.flatMap(\.people).filter { person in
            if context.mode == .actors, person.kind?.caseInsensitiveCompare("Actor") != .orderedSame { return false }
            if !context.term.isEmpty, !CatalogSearchMatching.matches(person.name, query: context.term) { return false }
            return seen.insert(person.id).inserted
        }
        let next = context.sort == .random ? nil : page.nextOffset
        return (people.map(PersonEntry.init(person:)), next, nil)
    }

    private func loadLibraries() async {
        if let cached = model.catalogCache.shelf(.libraries, for: account.profile) {
            libraries = cached.value
            if cached.isFresh { return }
        }
        do {
            let list = try await model.client.libraries(for: account)
            guard !Task.isCancelled, model.isCurrent(account) else { return }
            libraries = list
        } catch { model.handle(error, account: account) }
    }

    private func loadFavorites() async {
        do {
            let filter = MediaFilter(isFavorite: true, includeItemTypes: ["Person"], recursive: true)
            let revision = model.userData.revision
            var pageOffset: Int? = 0
            var people: [String: MediaItem] = [:]
            while let start = pageOffset {
                let page = try await model.client.items(for: account, filter: filter, offset: start, limit: 100)
                try Task.checkCancellation()
                for item in page.items { people[item.id] = item }
                pageOffset = page.nextOffset
            }
            guard model.isCurrent(account) else { return }
            model.userData.reconcile(Array(people.values), account: account, since: revision)
            knownFavorites = people
        } catch { model.handle(error, account: account) }
    }

    private func isFavorite(_ entry: PersonEntry) -> Bool {
        guard let item = entry.item ?? knownFavorites[entry.id] else { return false }
        return model.userData.value(.favorite, item: item, account: account)
    }

    private func setFavorite(_ entry: PersonEntry, favorite: Bool) async {
        do {
            let item: MediaItem
            if let loaded = entry.item ?? knownFavorites[entry.id] { item = loaded }
            else { item = try await model.client.item(for: account, id: entry.id) }
            try await model.updateUserData(.favorite, value: favorite, item: item, account: account)
            if favorite { knownFavorites[entry.id] = item }
            else { knownFavorites.removeValue(forKey: entry.id) }
        } catch is CancellationError {
            return
        } catch {
            model.handle(error, account: account)
            model.accountIssue = arcMessage(error)
        }
    }

    private enum Mode: String, CaseIterable { case all = "全部", actors = "仅演员", favorites = "已收藏" }

    private struct KnownScope: Hashable {
        let libraryID: String?
        let mode: Mode
    }

    private struct Context: Equatable {
        let libraryID: String?
        let term: String
        let mode: Mode
        let sort: MediaSort
        let fromLetter: String?
    }

    private struct PersonEntry: Identifiable {
        let id: String
        let name: String
        let tag: String?
        let item: MediaItem?

        init(item: MediaItem) {
            id = item.id
            name = item.name
            tag = item.primaryImageTag
            self.item = item
        }

        init(person: MediaPerson) {
            id = person.id
            name = person.name
            tag = person.primaryImageTag
            item = nil
        }
    }
}
