import SwiftUI
import ViewArcCore

@MainActor
struct DirectoryView: View {
    let model: AppModel
    let account: JellyfinAccount
    let folder: MediaItem?

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @AppStorage("catalog.layout") private var layout: CatalogLayout = .grid
    @State private var query = ""
    @State private var sort: MediaSort = .nameAscending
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
    @State private var visibleItemID: String?
    @State private var generation = UUID()

    init(model: AppModel, account: JellyfinAccount, folder: MediaItem?) {
        self.model = model
        self.account = account
        self.folder = folder
        let initialContext = LoadContext(query: "", sort: .nameAscending)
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
            } else if initial || context != currentContext {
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
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Menu {
                    if currentContext.query.isEmpty, folder != nil {
                        Picker("排序", selection: $sort) {
                            Text("名称升序").tag(MediaSort.nameAscending)
                            Text("名称降序").tag(MediaSort.nameDescending)
                            Text("最近添加").tag(MediaSort.recent)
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

    private var collection: some View {
        ScrollView {
            LazyVGrid(columns: columns, spacing: layout == .list ? 6 : 18) {
                ForEach(items, id: \.id) { item in
                    NavigationLink(value: item) {
                        if layout == .list {
                            MediaRow(model: model, account: account, item: item)
                                .padding(.vertical, 8).padding(.horizontal, 10)
                                .background(ArcPalette.surface, in: RoundedRectangle(cornerRadius: 12))
                        } else {
                            MediaCard(model: model, account: account, item: item,
                                      ratio: layout == .poster && !item.isFolder ? 2 / 3 : 1.6)
                        }
                    }.buttonStyle(.plain)
                }
            }
            .scrollTargetLayout()
            nextPage
            if !currentContext.query.isEmpty {
                Text("按 Jellyfin 的搜索顺序显示。匹配较多时，可缩小搜索范围。")
                    .font(.footnote).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 10)
            }
        }
        .contentMargins(.horizontal, 18)
        .safeAreaPadding(.bottom, 16)
        .scrollPosition(id: $visibleItemID, anchor: .top)
        .refreshable { await reload(currentContext, force: true) }
    }

    private var columns: [GridItem] {
        if layout == .list || dynamicTypeSize.isAccessibilitySize { return [GridItem(.flexible())] }
        return [GridItem(.adaptive(minimum: layout == .poster ? 104 : 150), spacing: 12, alignment: .top)]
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
        return LoadContext(query: term, sort: term.isEmpty ? sort : .nameAscending)
    }

    private func snapshot(for requested: LoadContext) -> CatalogSnapshot<CatalogSnapshotCache.Directory>? {
        model.catalogCache.directory(for: account.profile, parentID: folder?.id,
                                     query: requested.query, sort: requested.sort)
    }

    private func reload(_ requested: LoadContext, force: Bool = false) async {
        guard requested == currentContext, model.isCurrent(account), !Task.isCancelled else { return }
        if context == requested, awaiting, !force { return }
        let cached = snapshot(for: requested)
        let requestID = UUID()
        generation = requestID
        if context != requested {
            items = cached?.value.items ?? []
            seen = Set(items.map(\.id))
            offset = if let cached { cached.value.offset } else { 0 }
            invalidItemCount = cached?.value.invalidItemCount ?? 0
            loadedContext = nil
            visibleItemID = nil
        }
        context = requested
        issue = nil
        awaiting = false
        initial = cached == nil && loadedContext == nil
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
            self.offset = page.nextOffset
            model.catalogCache.storeDirectory(.init(items: items, offset: page.nextOffset, invalidItemCount: invalidItemCount),
                                              for: account.profile, parentID: folder?.id,
                                              query: context.query, sort: context.sort)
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
    }
}

private enum CatalogLayout: String, CaseIterable {
    case grid, poster, list

    var title: String {
        switch self { case .grid: "网格"; case .poster: "海报"; case .list: "列表" }
    }

    var icon: String {
        switch self { case .grid: "square.grid.2x2"; case .poster: "rectangle.portrait"; case .list: "list.bullet" }
    }
}
