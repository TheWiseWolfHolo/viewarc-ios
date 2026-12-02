import SwiftUI
import ViewArcCore

@MainActor
struct DirectoryView: View {
    let model: AppModel
    let account: JellyfinAccount
    let folder: MediaItem?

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
    @State private var generation = UUID()

    var body: some View {
        Group {
            if initial || context != currentContext {
                ProgressView("正在载入…")
            } else if items.isEmpty, let issue {
                LoadProblem(message: issue) { Task { await reload(currentContext) } }
            } else if items.isEmpty, offset == nil {
                ContentUnavailableView(
                    invalidItemCount > 0 ? "返回的条目无法识别" : (query.isEmpty ? "空目录" : "没有匹配结果"),
                    systemImage: invalidItemCount > 0 ? "exclamationmark.circle" : (query.isEmpty ? "folder" : "magnifyingglass")
                )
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
                    Picker("排序", selection: $sort) {
                        Text("名称升序").tag(MediaSort.nameAscending)
                        Text("名称降序").tag(MediaSort.nameDescending)
                        Text("最近添加").tag(MediaSort.recent)
                    }
                    Picker("显示方式", selection: $layout) {
                        ForEach(CatalogLayout.allCases, id: \.self) { option in
                            Label(option.title, systemImage: option.icon).tag(option)
                        }
                    }
                } label: {
                    Label("排序与显示方式", systemImage: "line.3.horizontal.decrease.circle")
                }
            }
        }
        .task(id: currentContext) {
            let requested = currentContext
            if !requested.query.isEmpty {
                do { try await Task.sleep(for: .milliseconds(280)) } catch { return }
            }
            await reload(requested)
        }
    }

    @ViewBuilder private var collection: some View {
        if layout == .list {
            List {
                ForEach(items, id: \.id) { item in
                    CatalogLink(model: model, account: account, item: item) {
                        MediaRow(model: model, account: account, item: item)
                    }
                }
                nextPage
            }
            .refreshable { await reload(currentContext) }
        } else {
            ScrollView {
                let poster = layout == .poster
                LazyVGrid(columns: [GridItem(.adaptive(minimum: poster ? 104 : 150), spacing: 12, alignment: .top)], spacing: 18) {
                    ForEach(items, id: \.id) { item in
                        CatalogLink(model: model, account: account, item: item) {
                            MediaCard(model: model, account: account, item: item, ratio: poster && !item.isFolder ? 2 / 3 : 1.6)
                        }
                    }
                }
                nextPage
            }
            .contentMargins(.horizontal, 18)
            .safeAreaPadding(.bottom, 16)
            .refreshable { await reload(currentContext) }
        }
    }

    @ViewBuilder private var nextPage: some View {
        if let issue {
            VStack(spacing: 8) {
                Text(issue).font(.footnote).foregroundStyle(.secondary)
                Button("重试此页") { Task { await loadPage(generation: generation) } }
            }
            .frame(maxWidth: .infinity).padding(.vertical, 12)
        } else if offset != nil {
            Button("载入更多") { Task { await loadPage(generation: generation) } }
                .opacity(awaiting ? 0 : 1)
                .overlay { if awaiting { ProgressView().accessibilityLabel("正在载入下一页") } }
                .frame(maxWidth: .infinity, minHeight: 44)
                .onScrollVisibilityChange(threshold: 0.25) { visible in
                    if visible { Task { await loadPage(generation: generation) } }
                }
        } else if invalidItemCount > 0 {
            Text("服务器返回的 \(invalidItemCount) 条记录缺少可用标识").font(.footnote)
                .foregroundStyle(.secondary).frame(maxWidth: .infinity).padding(.vertical, 12)
        }
    }

    private var currentContext: LoadContext {
        LoadContext(query: query.trimmingCharacters(in: .whitespacesAndNewlines), sort: sort)
    }

    private func reload(_ requested: LoadContext) async {
        guard requested == currentContext, !Task.isCancelled else { return }
        let requestID = UUID()
        generation = requestID
        if context != requested { items = [] }
        context = requested
        seen = []
        invalidItemCount = 0
        offset = 0
        issue = nil
        awaiting = false
        await loadPage(generation: requestID)
    }

    private func loadPage(generation requestID: UUID) async {
        guard requestID == generation, let context, context == currentContext,
              let offset, !awaiting, !Task.isCancelled else { return }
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
            guard generation == requestID, context == currentContext else { return }
            if offset == 0 { items = [] }
            for item in page.items where seen.insert(item.id).inserted { items.append(item) }
            invalidItemCount += page.invalidItemCount
            self.offset = page.nextOffset
        } catch where !Task.isCancelled {
            guard generation == requestID, context == currentContext else { return }
            model.handle(error, account: account)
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
