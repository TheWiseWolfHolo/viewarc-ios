import SwiftUI
import ViewArcCore

@MainActor
struct DirectoryView: View {
    let model: AppModel
    let account: JellyfinAccount
    let folder: MediaItem?

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @AppStorage private var layout: CatalogLayout
    @State private var query = ""
    @State private var sort: MediaSort
    @State private var filter = MediaFilter()
    @State private var vrOnly = false
    @State private var serverFilters: LibraryFilters?
    @State private var filterIssue: String?
    @State private var totalCount: Int?
    @State private var items: [MediaItem] = []
    @State private var seen = CatalogPageIDs()
    @State private var offsets: [Int?] = []
    @State private var invalidItemCount = 0
    @State private var issue: String?
    @State private var loading = false
    @State private var loadedContext: LoadContext?
    @State private var generation = UUID()
    @State private var showingPeople = false

    init(model: AppModel, account: JellyfinAccount, folder: MediaItem?) {
        self.model = model
        self.account = account
        self.folder = folder
        let identity = AppModel.preferenceID(account.profile.id + "/" + (folder?.id ?? "all"))
        _layout = AppStorage(wrappedValue: .grid, "catalog.layout." + identity)
        let fallback: MediaSort
        switch folder?.kind {
        case "Series", "Season", "Playlist": fallback = .serverDefault
        case "BoxSet": fallback = .releaseDateAscending
        default: fallback = .nameAscending
        }
        let sort = UserDefaults.standard.string(forKey: "catalog.sort." + identity).flatMap(MediaSort.init(rawValue:)) ?? fallback
        _sort = State(initialValue: sort)
        if let cached = model.catalogCache.directory(for: account.profile, parentID: folder?.id, query: "", sort: sort) {
            _loadedContext = State(initialValue: LoadContext(query: "", sort: sort, filter: .init(), vrOnly: false))
            _items = State(initialValue: cached.value.items)
            _offsets = State(initialValue: [cached.value.offset])
            _totalCount = State(initialValue: cached.value.totalCount)
            _invalidItemCount = State(initialValue: cached.value.invalidItemCount)
        }
    }

    private var context: LoadContext {
        LoadContext(query: query.trimmingCharacters(in: .whitespacesAndNewlines), sort: sort, filter: filter, vrOnly: vrOnly)
    }
    private var hasFilters: Bool { filter != MediaFilter() || vrOnly }
    private var regularWidth: Bool { ArcLayout.isRegularWidth(horizontalSizeClass) }
    private var pageInset: CGFloat { ArcLayout.pageInset(regularWidth: regularWidth) }
    private var usesList: Bool { layout == .list || dynamicTypeSize.isAccessibilitySize }
    private var hasMore: Bool { offsets.contains(where: { $0 != nil }) }
    private var displayedItems: [MediaItem] {
        guard loadedContext == context else { return [] }
        if filter.playState == .unplayed {
            return items.filter { !model.userData.value(.watched, item: $0, account: account) }
        }
        return items
    }

    var body: some View {
        listing
            // 空状态和报错视图按内容大小排版，不撑满时顶部的筛选摘要会跟着挤到屏幕中间。
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(ArcPalette.background)
            .navigationTitle(folder?.name ?? "全部媒体")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $query, prompt: "搜索媒体")
            .safeAreaInset(edge: .top, spacing: 8) { if hasFilters { filterSummary } }
            .navigationDestination(isPresented: $showingPeople) {
                PeopleDirectoryView(model: model, account: account, initialLibrary: folder)
            }
            .toolbar { directoryToolbar }
            .onChange(of: sort) { _, value in
                let id = AppModel.preferenceID(account.profile.id + "/" + (folder?.id ?? "all"))
                UserDefaults.standard.set(value.rawValue, forKey: "catalog.sort." + id)
            }
            .onChange(of: model.libraryRevision) { _, _ in Task { await reload(force: true) } }
            .task(id: folder?.id) { await loadFilters() }
            .task(id: context) { await reload(force: false) }
            .task(id: model.playbackUpdates?.id) { await refreshPlaybackItem() }
    }

    @ViewBuilder private var listing: some View {
        if folder == nil && context.query.isEmpty {
            ContentUnavailableView("输入片名搜索", systemImage: "magnifyingglass")
        } else if displayedItems.isEmpty && (loadedContext != context || loading) {
            ScrollView {
                if usesList {
                    ArcSkeletonRows(artworkWidth: 64, artworkRatio: 2 / 3)
                } else {
                    ArcSkeletonGrid(regularWidth: regularWidth, ratio: layout == .wide ? 16 / 9 : 2 / 3)
                }
            }.contentMargins(.horizontal, pageInset).safeAreaPadding(.bottom, 16)
        } else if displayedItems.isEmpty, let issue {
            LoadProblem(message: issue) { Task { await loadPage() } }
        } else if displayedItems.isEmpty && !hasMore {
            ContentUnavailableView {
                Label(hasFilters || !context.query.isEmpty ? "无匹配结果" : "空目录", systemImage: "folder")
            } description: {
                if invalidItemCount > 0 { Text("服务器有 \(invalidItemCount) 条记录无法识别") }
            } actions: {
                if hasFilters { Button("清除筛选", action: resetFilters) }
                else { Button("刷新") { Task { await reload(force: true) } } }
            }
        } else {
            collection
        }
    }

    @ToolbarContentBuilder private var directoryToolbar: some ToolbarContent {
        if folder != nil {
            ToolbarItem(placement: .primaryAction) { filterMenu }
        }
        ToolbarItem(placement: .primaryAction) {
            Menu {
                Picker("排序", selection: $sort) {
                    ForEach(MediaSort.allCases, id: \.self) { Text($0.viewArcTitle).tag($0) }
                }
                Picker("显示方式", selection: $layout) {
                    ForEach(CatalogLayout.allCases, id: \.self) { Label($0.title, systemImage: $0.icon).tag($0) }
                }
                if folder != nil {
                    Button("按此库浏览演员", systemImage: "person.2") { showingPeople = true }
                }
            } label: { Label("排序与显示方式", systemImage: "arrow.up.arrow.down") }
        }
    }

    private var filterMenu: some View {
        Menu {
            Section {
                Toggle("未观看", isOn: Binding(get: { filter.playState == .unplayed }, set: { filter.playState = $0 ? .unplayed : nil }))
                Toggle("VR", isOn: $vrOnly)
                Toggle("4K · 8K", isOn: Binding(get: { filter.is4K == true }, set: { filter.is4K = $0 ? true : nil }))
                Toggle("有字幕", isOn: Binding(get: { filter.hasSubtitles == true }, set: { filter.hasSubtitles = $0 ? true : nil }))
                Toggle("含子文件夹", isOn: Binding(get: { filter.recursive == true }, set: { filter.recursive = $0 ? true : nil }))
            }
            Section {
                if let serverFilters {
                    Picker("类型", selection: Binding(get: { filter.genres.first }, set: { filter.genres = $0.map { [$0] } ?? [] })) {
                        Text("不限").tag(nil as String?)
                        ForEach(serverFilters.genres, id: \.name) { Text($0.name).tag(Optional($0.name)) }
                    }.pickerStyle(.menu)
                    Picker("年份", selection: Binding(get: { filter.years.first }, set: { filter.years = $0.map { [$0] } ?? [] })) {
                        Text("不限").tag(nil as Int?)
                        ForEach(serverFilters.years, id: \.self) { Text(String($0)).tag(Optional($0)) }
                    }.pickerStyle(.menu)
                    Picker("标签", selection: Binding(get: { filter.tags.first }, set: { filter.tags = $0.map { [$0] } ?? [] })) {
                        Text("不限").tag(nil as String?)
                        ForEach(visibleMediaTags(serverFilters.tags), id: \.self) { Text($0).tag(Optional($0)) }
                    }.pickerStyle(.menu)
                } else if let filterIssue {
                    Text(filterIssue)
                    Button("重新载入筛选项") { Task { await loadFilters() } }
                }
                Picker("按首字母开始", selection: $filter.nameStartsWithOrGreater) {
                    Text("全部").tag(nil as String?)
                    ForEach("ABCDEFGHIJKLMNOPQRSTUVWXYZ".map(String.init), id: \.self) { Text($0).tag(Optional($0)) }
                }.pickerStyle(.menu)
            }
            if hasFilters {
                Button("清除筛选", systemImage: "xmark.circle", action: resetFilters)
            }
        } label: {
            Label(hasFilters ? "筛选，已启用" : "筛选",
                  systemImage: hasFilters ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease")
        }
    }

    private var activeFilterNames: [String] {
        var names: [String] = []
        if filter.playState == .unplayed { names.append("未观看") }
        if vrOnly { names.append("VR") }
        if filter.is4K == true { names.append("4K · 8K") }
        if filter.hasSubtitles == true { names.append("有字幕") }
        if filter.recursive == true { names.append("含子文件夹") }
        names += filter.genres
        names += filter.years.map { String($0) }
        names += filter.tags
        if let letter = filter.nameStartsWithOrGreater { names.append("\(letter) 起") }
        return names
    }

    private var filterSummary: some View {
        HStack(spacing: 12) {
            Text(activeFilterNames.joined(separator: " · "))
                .font(.footnote).foregroundStyle(ArcTheme.textSecondary).lineLimit(1)
            Spacer(minLength: 0)
            Button("清除", action: resetFilters).font(.footnote.weight(.semibold))
                .frame(minWidth: 44, minHeight: 36)
        }
        .padding(.horizontal, pageInset)
        .background(ArcPalette.background.opacity(0.94))
    }

    private var collection: some View {
        ScrollView {
            let folders = displayedItems.filter(\.isFolder)
            let media = displayedItems.filter { !$0.isFolder }
            if !folders.isEmpty { itemGrid(folders, isFolder: true) }
            if !media.isEmpty { itemGrid(media, isFolder: false) }
            nextPage
        }
        .contentMargins(.horizontal, pageInset).safeAreaPadding(.bottom, 16)
        .refreshable { await reload(force: true) }
    }

    private func itemGrid(_ entries: [MediaItem], isFolder: Bool) -> some View {
        let minimum: CGFloat = isFolder || layout == .wide
            ? (regularWidth ? 240 : 168)
            : layout == .poster
                ? (regularWidth ? 116 : 80)
                : (regularWidth ? 152 : 108)
        let columns = [GridItem(usesList ? .flexible() : .adaptive(minimum: minimum), spacing: 10, alignment: .top)]
        return LazyVGrid(columns: columns, spacing: usesList ? 8 : 18) {
            ForEach(entries) { item in
                NavigationLink(value: item) {
                    if usesList {
                        MediaRow(model: model, account: account, item: item)
                    } else {
                        MediaCard(model: model, account: account, item: item,
                                  ratio: isFolder || layout == .wide ? 16 / 9 : 2 / 3)
                    }
                }.buttonStyle(ArcCardPressStyle())
            }
        }
    }

    @ViewBuilder private var nextPage: some View {
        if let issue {
            VStack(spacing: 8) {
                Text(issue).font(.footnote).foregroundStyle(.secondary)
                Button("重试此页") { Task { await loadPage() } }
            }.frame(maxWidth: .infinity).padding(.vertical, 12)
        } else if loading {
            ProgressView().frame(maxWidth: .infinity, minHeight: 44)
        } else if hasMore {
            Button("载入更多") { Task { await loadPage() } }
                .frame(maxWidth: .infinity, minHeight: 44)
                .id(offsets)
                .onScrollVisibilityChange(threshold: 0.25) { visible in
                    if visible { Task { await loadPage() } }
                }
        } else if invalidItemCount > 0 {
            Text("服务器有 \(invalidItemCount) 条记录无法识别")
                .font(.footnote).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity).padding(.vertical, 12)
        }
    }

    private func resetFilters() {
        vrOnly = false
        filter = MediaFilter()
    }

    private func loadFilters() async {
        guard let folder else { return }
        do {
            let filters = try await model.client.filters(for: account, parentID: folder.id)
            guard !Task.isCancelled, model.isCurrent(account) else { return }
            serverFilters = filters
            filterIssue = nil
        } catch is CancellationError {
            return
        } catch {
            model.handle(error, account: account)
            filterIssue = arcMessage(error)
        }
    }

    private func reload(force: Bool) async {
        let requested = context
        guard model.isCurrent(account) else { return }
        let id = UUID()
        generation = id
        if folder == nil && requested.query.isEmpty {
            items = []
            seen.reset()
            offsets = []
            totalCount = nil
            invalidItemCount = 0
            loadedContext = requested
            issue = nil
            loading = false
            return
        }
        let cached = requested.vrOnly ? nil : model.catalogCache.directory(
            for: account.profile, parentID: folder?.id, query: requested.query, sort: requested.sort, filter: requested.filter
        )
        if loadedContext != requested {
            items = cached?.value.items ?? []
            seen.reset(to: items)
            totalCount = cached?.value.totalCount
            invalidItemCount = cached?.value.invalidItemCount ?? 0
        }
        loadedContext = requested
        issue = nil
        loading = false
        if !force, let cached, cached.isFresh {
            items = cached.value.items
            seen.reset(to: items)
            offsets = [cached.value.offset]
            totalCount = cached.value.totalCount
            invalidItemCount = cached.value.invalidItemCount
            return
        }
        offsets = requested.requests(parentID: folder?.id).map { _ in 0 }
        if !force, !requested.query.isEmpty, cached == nil {
            loading = true
            do { try await Task.sleep(for: .milliseconds(240)) }
            catch { if id == generation { loading = false }; return }
            guard id == generation else { return }
            loading = false
        }
        await loadPage(replacing: true)
    }

    private func loadPage(replacing: Bool = false) async {
        guard hasMore, !loading, !Task.isCancelled, loadedContext == context, model.isCurrent(account) else { return }
        let requested = context
        let id = generation
        let stateRevision = model.userData.revision
        let requests = requested.requests(parentID: folder?.id)
        let freshPage = replacing || offsets.allSatisfy { $0 == 0 }
        loading = true
        issue = nil
        defer { if generation == id { loading = false } }
        let results = await fetchCatalogPages(client: model.client, account: account, requests: requests, offsets: offsets, limit: 100)
        guard generation == id, context == requested, !Task.isCancelled, model.isCurrent(account) else { return }
        var additions: [MediaItem] = []
        var invalidCount = freshPage ? 0 : invalidItemCount
        var received = false
        for result in results {
            switch result.result {
            case .success(let page):
                if freshPage && !received { seen.reset() }
                received = true
                model.userData.reconcile(page.items, account: account, since: stateRevision)
                additions += page.items.filter { item in
                    (!requested.vrOnly || CatalogSearchMatching.isVR(item)) && seen.insert(item.id)
                }
                offsets[result.index] = page.nextOffset
                invalidCount += page.invalidItemCount
                if !requested.vrOnly, requests.count == 1 { totalCount = page.totalCount }
            case .failure(let error):
                if error is CancellationError { continue }
                model.handle(error, account: account)
                issue = arcMessage(error)
            }
        }
        if received {
            invalidItemCount = invalidCount
            if freshPage { items = [] }
            appendMedia(additions, to: &items, by: requests.count == 1 ? .serverDefault : requested.sort)
            if !requested.vrOnly, requests.count == 1 {
                model.catalogCache.storeDirectory(.init(items: items, offset: offsets.first ?? nil, totalCount: totalCount, invalidItemCount: invalidCount),
                                                  for: account.profile, parentID: folder?.id, query: requested.query,
                                                  sort: requested.sort, filter: requested.filter, additions: additions)
            } else {
                totalCount = hasMore ? nil : items.count
            }
        }
    }

    private func refreshPlaybackItem() async {
        guard let update = model.playbackUpdates, update.isConfirmed, update.accountID == account.profile.id,
              items.contains(where: { update.contains($0.id) }) else { return }
        let requested = items.filter { update.contains($0.id) }.map(\.id)
        let id = generation
        for idToRefresh in requested {
            let revision = model.userData.revision
            do {
                let item = try await model.client.item(for: account, id: idToRefresh)
                guard id == generation, !Task.isCancelled, model.isCurrent(account),
                      let index = items.firstIndex(where: { $0.id == idToRefresh }) else { return }
                model.userData.reconcile(item, account: account, since: revision)
                items[index] = item
            } catch is CancellationError {
                return
            } catch { model.handle(error, account: account) }
        }
    }

    private struct LoadContext: Equatable {
        let query: String
        let sort: MediaSort
        let filter: MediaFilter
        let vrOnly: Bool

        func requests(parentID: String?) -> [CatalogPageRequest] {
            CatalogSearchMatching.vrVariants(filter, enabled: vrOnly).map {
                CatalogPageRequest(parentID: parentID, term: query.isEmpty ? nil : query, sort: sort, filter: $0)
            }
        }
    }
}

private enum CatalogLayout: String, CaseIterable {
    case grid, poster, wide, list

    var title: String {
        switch self { case .grid: "标准海报"; case .poster: "紧凑海报"; case .wide: "宽图"; case .list: "列表" }
    }

    var icon: String {
        switch self { case .grid: "square.grid.2x2"; case .poster: "rectangle.portrait"; case .wide: "rectangle"; case .list: "list.bullet" }
    }
}

private extension MediaSort {
    var viewArcTitle: String {
        switch self {
        case .serverDefault: "服务器顺序"
        case .nameAscending: "名称升序"
        case .nameDescending: "名称降序"
        case .recent: "最近添加"
        case .dateAddedAscending: "最早添加"
        case .releaseDateDescending: "最新发行"
        case .releaseDateAscending: "最早发行"
        case .communityRatingDescending: "观众评分"
        case .criticRatingDescending: "影评评分"
        case .datePlayedDescending: "最近观看"
        case .runtimeDescending: "时长从长到短"
        case .runtimeAscending: "时长从短到长"
        case .random: "随机"
        }
    }
}
