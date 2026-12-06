import SwiftUI
import UIKit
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
    @State private var consecutiveEmptyPages = 0
    @State private var activeIndex: String?
    @State private var favoritesRequest: (revision: Int, task: Task<Void, Error>)?
    @State private var loadedFavoritesRevision: Int?

    init(model: AppModel, account: JellyfinAccount, initialLibrary: MediaItem? = nil) {
        self.model = model
        self.account = account
        self.initialLibrary = initialLibrary
        _selectedLibrary = State(initialValue: initialLibrary)
    }

    private var context: Context {
        let term = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return Context(libraryID: selectedLibrary?.id, term: term, mode: mode, sort: sort,
                       fromLetter: mode != .favorites && term.isEmpty ? fromLetter : nil)
    }

    private var currentEntries: [PersonEntry] {
        guard loadedContext == context else { return [] }
        let visible = entries.filter { entry in
            if mode == .favorites, !isFavorite(entry) { return false }
            if let fromLetter = context.fromLetter, entry.name.localizedStandardCompare(fromLetter) == .orderedAscending { return false }
            return true
        }
        if sort == .random { return visible }
        return visible.sorted { lhs, rhs in
            let order = lhs.name.localizedStandardCompare(rhs.name)
            if order == .orderedSame { return lhs.id < rhs.id }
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
                    Button(consecutiveEmptyPages >= 3 ? "继续扫描" : "载入更多演员") {
                        Task {
                            consecutiveEmptyPages = 0
                            await loadPage()
                        }
                    }
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .id(offset)
                        .onScrollVisibilityChange(threshold: 0.25) { visible in
                            if visible, consecutiveEmptyPages < 3 { Task { await loadPage() } }
                        }
                }
            }
            .padding(16).padding(.trailing, context.term.isEmpty && mode != .favorites ? 22 : 0)
            .frame(maxWidth: 1080).frame(maxWidth: .infinity)
        }
        .overlay(alignment: .trailing) { if context.term.isEmpty, mode != .favorites { alphabet } }
        .background(ArcPalette.background)
        .navigationTitle(initialLibrary.map { "\($0.name) · 演员" } ?? "演员")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $text, prompt: "搜索演员")
        .onChange(of: text) { _, value in if !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { fromLetter = nil } }
        .onChange(of: mode) { _, value in if value == .favorites { fromLetter = nil } }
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
        .task(id: model.favoritesRevision) {
            do { try await loadFavorites() }
            catch is CancellationError { return }
            catch { model.handle(error, account: account) }
        }
        .onDisappear { favoritesRequest?.task.cancel() }
        .refreshable {
            let scope = KnownScope(libraryID: context.libraryID, mode: context.mode)
            knownEntries.removeValue(forKey: scope)
            await reload(debounce: false)
        }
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
            }.scrollTargetLayout()
        }.scrollTargetBehavior(.viewAligned(limitBehavior: .never)).scrollIndicators(.hidden)
    }

    private var grid: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 94), spacing: 14)], spacing: 18) {
            ForEach(currentEntries) { entry in
                NavigationLink(value: CatalogRoute.person(id: entry.id, name: entry.name, initial: entry.item, tag: entry.tag)) {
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
        let letters = Array("全ABCDEFGHIJKLMNOPQRSTUVWXYZ").map(String.init)
        return GeometryReader { proxy in
            let rowHeight = min(17, proxy.size.height / CGFloat(letters.count))
            let height = rowHeight * CGFloat(letters.count)
            VStack(spacing: 0) {
                ForEach(letters, id: \.self) { letter in
                    Button(letter) { selectIndex(letter) }
                        .frame(maxWidth: .infinity).frame(height: rowHeight)
                        .foregroundStyle(letter == (fromLetter ?? "全") ? ArcTheme.accent : ArcTheme.textSecondary)
                        .accessibilityLabel(letter == "全" ? "所有首字母" : letter)
                }
            }
            .frame(height: height)
            .background(.thinMaterial, in: Capsule())
            .contentShape(Rectangle())
            .simultaneousGesture(DragGesture(minimumDistance: 0)
                .onChanged { value in
                    guard rowHeight > 0 else { return }
                    let index = min(letters.count - 1, max(0, Int(value.location.y / rowHeight)))
                    let letter = letters[index]
                    if activeIndex != letter {
                        activeIndex = letter
                        UISelectionFeedbackGenerator().selectionChanged()
                    }
                    selectIndex(letter)
                }
                .onEnded { _ in activeIndex = nil })
            .overlay(alignment: .leading) {
                if let activeIndex {
                    Text(activeIndex).font(.title3.bold())
                        .frame(width: 44, height: 44)
                        .background(.regularMaterial, in: .rect(cornerRadius: 12))
                        .offset(x: -51)
                        .allowsHitTesting(false).accessibilityHidden(true)
                }
            }
            .frame(maxHeight: .infinity)
        }
        .font(.system(size: 11, weight: .semibold, design: .monospaced))
        .buttonStyle(.plain)
        .frame(width: 27)
        .padding(.trailing, 3)
        .padding(.vertical, 12)
    }

    private func selectIndex(_ letter: String) {
        fromLetter = letter == "全" ? nil : letter
        if fromLetter != nil, sort != .nameAscending { sort = .nameAscending }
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
        consecutiveEmptyPages = 0
        defer { if request == generation { loading = false } }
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
                if requested.mode == .favorites { try await loadFavorites() }
                guard request == generation, !Task.isCancelled else { return }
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
            let additions = response.entries.filter { seen.insert($0.id).inserted }
            entries += additions
            if !supportsPaging, requested.libraryID != nil {
                consecutiveEmptyPages = additions.isEmpty ? consecutiveEmptyPages + 1 : 0
            }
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
            if context.mode == .favorites, !isFavorite(PersonEntry(person: person)) { return false }
            if !context.term.isEmpty, !CatalogSearchMatching.matches(person.name, query: context.term) { return false }
            if let letter = context.fromLetter, person.name.localizedStandardCompare(letter) == .orderedAscending { return false }
            return seen.insert(person.id).inserted
        }
        let next = context.sort == .random ? nil : page.nextOffset
        return (people.map(PersonEntry.init(person:)), next, nil)
    }

    private func loadLibraries() async {
        if let cached = await model.catalogCache.restoreShelf(.libraries, for: account.profile) {
            libraries = cached.value
            if cached.isFresh { return }
        }
        do {
            let list = try await model.client.libraries(for: account)
            guard !Task.isCancelled, model.isCurrent(account) else { return }
            libraries = list
        } catch { model.handle(error, account: account) }
    }

    private func loadFavorites() async throws {
        let target = model.favoritesRevision
        if loadedFavoritesRevision == target { return }
        if let favoritesRequest, favoritesRequest.revision == target {
            return try await favoritesRequest.task.value
        }
        favoritesRequest?.task.cancel()
        let task = Task {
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
            guard model.isCurrent(account), model.favoritesRevision == target else { throw CancellationError() }
            model.userData.reconcile(Array(people.values), account: account, since: revision)
            knownFavorites = people
            loadedFavoritesRevision = target
        }
        favoritesRequest = (target, task)
        defer { if favoritesRequest?.revision == target { favoritesRequest = nil } }
        try await task.value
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
