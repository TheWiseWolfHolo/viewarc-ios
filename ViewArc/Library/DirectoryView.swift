import SwiftUI
import ViewArcCore

@MainActor
struct DirectoryView: View {
    let model: AppModel
    let account: JellyfinAccount
    let folder: MediaItem?

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @AppStorage private var layout: CatalogLayout
    @State private var query = ""
    @State private var sort: MediaSort = .nameAscending
    @State private var filter = MediaFilter()
    @State private var serverFilters: LibraryFilters?
    @State private var filterIssue: String?
    @State private var totalCount: Int?
    @State private var items: [MediaItem] = []
    @State private var seen: Set<String> = []
    @State private var invalidItemCount = 0
    @State private var offset: Int? = 0
    @State private var issue: String?
    @State private var awaiting = false
    @State private var initial = true
    @State private var context: LoadContext?
    @State private var loadedContext: LoadContext?
    @State private var retryFirstPage = false
    @State private var generation = UUID()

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
        let initialContext = LoadContext(query: "", sort: sort, filter: MediaFilter())
        if let folder, let cached = model.catalogCache.directory(
            for: account.profile, parentID: folder.id, query: initialContext.query, sort: initialContext.sort
        ) {
            _context = State(initialValue: initialContext)
            _items = State(initialValue: cached.value.items)
            _seen = State(initialValue: Set(cached.value.items.map(\.id)))
            _offset = State(initialValue: cached.value.offset)
            _invalidItemCount = State(initialValue: cached.value.invalidItemCount)
            _initial = State(initialValue: false)
        }
    }

    var body: some View {
        Group {
            if folder == nil, currentContext.query.isEmpty {
                ContentUnavailableView("输入片名搜索", systemImage: "magnifyingglass")
            } else if items.isEmpty, initial || context != currentContext {
                ProgressView("正在载入…")
            } else if items.isEmpty, let issue {
                LoadProblem(message: issue) { Task { await reload(currentContext, force: true) } }
            } else if items.isEmpty, offset == nil {
                ContentUnavailableView {
                    Label(
                        invalidItemCount > 0 ? "返回的条目无法识别" : (currentContext.query.isEmpty ? "空目录" : "没有匹配结果"),
                        systemImage: invalidItemCount > 0 ? "exclamationmark.circle" : (currentContext.query.isEmpty ? "folder" : "magnifyingglass")
                    )
                } description: {
                    EmptyView()
                } actions: {
                    Button("刷新") { Task { await reload(currentContext, force: true) } }
                        .disabled(awaiting)
                }
            } else {
                collection
            }
        }
        .background(ArcPalette.background)
        .navigationTitle(folder?.name ?? "搜索媒体")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "搜索媒体")
        .safeAreaInset(edge: .top, spacing: 0) {
            if folder != nil { filters }
        }
        .overlay(alignment: .top) {
            if awaiting, !items.isEmpty { ProgressView().progressViewStyle(.linear).frame(height: 2) }
        }
        .navigationDestination(for: MediaItem.self) { CatalogDestination(model: model, account: account, item: $0) }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Menu {
                    if currentContext.query.isEmpty, folder != nil {
                        Picker("排序", selection: $sort) {
                            ForEach(MediaSort.allCases, id: \.self) { Text($0.viewArcTitle).tag($0) }
                        }
                    }
                    Picker("显示方式", selection: $layout) {
                        ForEach(CatalogLayout.allCases, id: \.self) { option in
                            Label(option.title, systemImage: option.icon).tag(option)
                        }
                    }
                } label: {
                    Label(currentContext.query.isEmpty && folder != nil ? "排序与显示方式" : "显示方式",
                          systemImage: "line.3.horizontal.decrease.circle")
                }
            }
        }
        .onChange(of: sort) { _, value in
            let id = AppModel.preferenceID(account.profile.id + "/" + (folder?.id ?? "all"))
            UserDefaults.standard.set(value.rawValue, forKey: "catalog.sort." + id)
        }
        .onChange(of: model.libraryRevision) { _, _ in Task { await reload(currentContext, force: true) } }
        .task(id: folder?.id) {
            guard let folder else { return }
            do {
                let available = try await model.client.filters(for: account, parentID: folder.id)
                guard !Task.isCancelled, model.isCurrent(account) else { return }
                serverFilters = available
            } catch where !Task.isCancelled { filterIssue = arcMessage(error) }
            catch { return }
        }
        .task(id: currentContext) {
            let requested = currentContext
            guard folder != nil || !requested.query.isEmpty else { return }
            guard loadedContext != requested || context != requested else { return }
            if !requested.query.isEmpty, snapshot(for: requested) == nil {
                do { try await Task.sleep(for: .milliseconds(280)) } catch { return }
            }
            await reload(requested)
        }
    }

    private var filters: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 8) {
                ArcFilterPill(title: "全部", selected: filter == MediaFilter()) { filter = MediaFilter() }
                ArcFilterPill(title: "未观看", selected: filter.playState == .unplayed) {
                    filter.playState = filter.playState == .unplayed ? nil : .unplayed
                }
                ArcFilterPill(title: "VR", selected: !Set(filter.tags).isDisjoint(with: vrTags)) {
                    if Set(filter.tags).isDisjoint(with: vrTags) { filter.tags += vrTags }
                    else { filter.tags.removeAll { vrTags.contains($0) } }
                }
                ArcFilterPill(title: "4K · 8K", selected: filter.is4K == true) { filter.is4K = filter.is4K == true ? nil : true }
                ArcFilterPill(title: "有字幕", selected: filter.hasSubtitles == true) {
                    filter.hasSubtitles = filter.hasSubtitles == true ? nil : true
                }
                ArcFilterPill(title: "平铺", selected: filter.recursive == true) {
                    filter.recursive = filter.recursive == true ? nil : true
                }
                Menu {
                    if let serverFilters {
                        Picker("类型", selection: Binding(get: { filter.genres.first }, set: { filter.genres = $0.map { [$0] } ?? [] })) {
                            Text("不限").tag(nil as String?)
                            ForEach(serverFilters.genres, id: \.name) { Text($0.name).tag(Optional($0.name)) }
                        }
                        Picker("年份", selection: Binding(get: { filter.years.first }, set: { filter.years = $0.map { [$0] } ?? [] })) {
                            Text("不限").tag(nil as Int?)
                            ForEach(serverFilters.years, id: \.self) { Text(String($0)).tag(Optional($0)) }
                        }
                        Picker("标签", selection: Binding(get: { filter.tags.first }, set: { filter.tags = $0.map { [$0] } ?? [] })) {
                            Text("不限").tag(nil as String?)
                            ForEach(visibleMediaTags(serverFilters.tags), id: \.self) { Text($0).tag(Optional($0)) }
                        }
                    } else if let filterIssue { Text(filterIssue) }
                    Picker("按首字母开始", selection: $filter.nameStartsWithOrGreater) {
                        Text("全部").tag(nil as String?)
                        ForEach("ABCDEFGHIJKLMNOPQRSTUVWXYZ".map(String.init), id: \.self) { Text($0).tag(Optional($0)) }
                    }
                } label: {
                    Label("更多筛选", systemImage: "slider.horizontal.3").font(.subheadline)
                        .padding(.horizontal, 9).frame(minHeight: 44)
                }
            }
            .padding(.horizontal, 16)
        }
        .scrollIndicators(.hidden)
        .frame(minHeight: 46)
        .background(.ultraThinMaterial)
    }

    private let vrTags = ["VR", "VR180", "VR360", "VR全景"]

    private var collection: some View {
        ScrollView {
            if let totalCount {
                Text("\(totalCount) 项").font(.caption).monospacedDigit().foregroundStyle(ArcTheme.textSecondary)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 8)
            }
            LazyVGrid(columns: columns, spacing: layout == .list ? 6 : 18) {
                ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                    NavigationLink(value: item) {
                        if layout == .list {
                            MediaRow(model: model, account: account, item: item)
                                .padding(.vertical, 8).padding(.horizontal, 10)
                                .background(ArcPalette.surface, in: RoundedRectangle(cornerRadius: 12))
                        } else {
                            MediaCard(model: model, account: account, item: item,
                                      ratio: layout == .wide || item.isFolder ? 16 / 9 : 2 / 3)
                        }
                    }
                    .buttonStyle(.plain)
                    .onScrollVisibilityChange(threshold: 0.1) { visible in
                        if visible, index >= items.count - 24, offset != nil { Task { await loadPage(generation: generation) } }
                    }
                }
            }
            nextPage
        }
        .contentMargins(.horizontal, 18)
        .safeAreaPadding(.bottom, 16)
        .refreshable { await reload(currentContext, force: true) }
    }

    private var columns: [GridItem] {
        if layout == .list || dynamicTypeSize.isAccessibilitySize { return [GridItem(.flexible())] }
        let minimum: CGFloat = layout == .poster ? 72 : layout == .wide ? 145 : 100
        return [GridItem(.adaptive(minimum: minimum), spacing: 12, alignment: .top)]
    }

    @ViewBuilder private var nextPage: some View {
        if let issue {
            VStack(spacing: 8) {
                Text(issue).font(.footnote).foregroundStyle(.secondary)
                Button(retryFirstPage ? "重新刷新" : "重试此页") {
                    Task { await loadPage(generation: generation, replacing: retryFirstPage) }
                }
            }
            .frame(maxWidth: .infinity).padding(.vertical, 12)
        } else if let offset {
            Button("载入更多") { Task { await loadPage(generation: generation) } }
                .opacity(awaiting ? 0 : 1)
                .overlay { if awaiting { ProgressView().accessibilityLabel("正在载入下一页") } }
                .frame(maxWidth: .infinity, minHeight: 44)
                .id(offset)
                .onScrollVisibilityChange(threshold: 0.25) { visible in
                    if visible { Task { await loadPage(generation: generation) } }
                }
        } else if invalidItemCount > 0 {
            Text("服务器返回的 \(invalidItemCount) 条记录缺少可用标识").font(.footnote)
                .foregroundStyle(.secondary).frame(maxWidth: .infinity).padding(.vertical, 12)
        }
    }

    private var currentContext: LoadContext {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return LoadContext(query: term, sort: term.isEmpty ? sort : .serverDefault, filter: filter)
    }

    private func snapshot(for requested: LoadContext) -> CatalogSnapshot<CatalogSnapshotCache.Directory>? {
        model.catalogCache.directory(for: account.profile, parentID: folder?.id,
                                     query: requested.query, sort: requested.sort, filter: requested.filter)
    }

    private func reload(_ requested: LoadContext, force: Bool = false) async {
        guard requested == currentContext, model.isCurrent(account), !Task.isCancelled else { return }
        if context == requested, awaiting, !force { return }
        let cached = snapshot(for: requested)
        let requestID = UUID()
        generation = requestID
        if context != requested {
            if let cached { items = cached.value.items }
            seen = Set(items.map(\.id))
            offset = if let cached { cached.value.offset } else { 0 }
            invalidItemCount = cached?.value.invalidItemCount ?? 0
            loadedContext = nil
        }
        context = requested
        issue = nil
        awaiting = false
        initial = cached == nil && loadedContext == nil && items.isEmpty
        if !force, cached?.isFresh == true {
            loadedContext = requested
            return
        }
        await loadPage(generation: requestID, replacing: true)
    }

    private func loadPage(generation requestID: UUID, replacing: Bool = false) async {
        guard requestID == generation, let context, context == currentContext,
              let offset = replacing ? 0 : offset, !awaiting, model.isCurrent(account), !Task.isCancelled else { return }
        awaiting = true
        issue = nil
        defer {
            if requestID == generation {
                awaiting = false
                initial = false
            }
        }
        do {
            let page = try await model.client.items(
                for: account,
                parentID: folder?.id,
                query: context.query.isEmpty ? nil : context.query,
                sort: context.sort,
                filter: context.filter,
                offset: offset,
                limit: 200
            )
            try Task.checkCancellation()
            guard generation == requestID, context == currentContext, model.isCurrent(account) else { return }
            if offset == 0 {
                items = []
                seen = []
                invalidItemCount = 0
                loadedContext = context
            }
            for item in page.items where seen.insert(item.id).inserted { items.append(item) }
            invalidItemCount += page.invalidItemCount
            totalCount = page.totalCount
            self.offset = page.nextOffset
            model.catalogCache.storeDirectory(.init(items: items, offset: page.nextOffset, invalidItemCount: invalidItemCount),
                                              for: account.profile, parentID: folder?.id,
                                              query: context.query, sort: context.sort, filter: context.filter)
        } catch where !Task.isCancelled {
            guard generation == requestID, context == currentContext, model.isCurrent(account) else { return }
            model.handle(error, account: account)
            retryFirstPage = offset == 0
            issue = arcMessage(error)
        } catch {}
    }

    private struct LoadContext: Equatable {
        let query: String
        let sort: MediaSort
        let filter: MediaFilter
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
