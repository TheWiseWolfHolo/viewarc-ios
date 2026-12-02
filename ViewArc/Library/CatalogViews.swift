import SwiftUI
import ViewArcCore

@MainActor
struct HomeView: View {
    let model: AppModel
    let account: JellyfinAccount
    @State private var home: HomeContent
    @State private var loadingRevision: Int?

    init(model: AppModel, account: JellyfinAccount) {
        self.model = model
        self.account = account
        let cache = model.catalogCache
        _home = State(initialValue: HomeContent(
            libraries: Shelf(items: cache.shelf(.libraries, for: account.profile)?.value),
            resume: Shelf(items: cache.shelf(.resume, for: account.profile)?.value),
            recent: Shelf(items: cache.shelf(.recent, for: account.profile)?.value)
        ))
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 30) {
                Text(account.profile.serverName)
                    .font(.system(.largeTitle, design: .serif, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
                    .padding(.horizontal, 20)

                shelf("继续观看", content: home.resume, ratio: 16 / 9, showProgress: true)
                shelf("媒体库", content: home.libraries, ratio: 1.55)
                shelf("最近添加", content: home.recent, ratio: 2 / 3)
            }
            .padding(.vertical, 16)
            .frame(maxWidth: 1060, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .navigationTitle("首页").navigationBarTitleDisplayMode(.inline)
        .navigationDestination(for: MediaItem.self) { item in
            CatalogDestination(model: model, account: account, item: item)
        }
        .background(ArcPalette.background)
        .task(id: model.libraryRevision) { await reload() }
        .refreshable { await reload(force: true) }
    }

    @ViewBuilder
    private func shelf(_ title: String, content: Shelf, ratio: CGFloat, showProgress: Bool = false) -> some View {
        if content.items?.isEmpty == true, content.issue == nil, title != "媒体库" {
            EmptyView()
        } else {
            VStack(alignment: .leading, spacing: 13) {
                Text(title).font(.title3.weight(.semibold))
                    .accessibilityAddTraits(.isHeader).padding(.horizontal, 20)
                if let entries = content.items {
                    if entries.isEmpty {
                        if title == "媒体库" {
                            Text("此账号暂无可访问的媒体库").font(.subheadline)
                                .foregroundStyle(.secondary).padding(.horizontal, 20)
                        }
                    } else {
                        ScrollView(.horizontal) {
                            LazyHStack(alignment: .top, spacing: 13) {
                                ForEach(entries, id: \.id) { item in
                                    NavigationLink(value: item) {
                                        MediaCard(model: model, account: account, item: item, ratio: ratio, showProgress: showProgress)
                                            .frame(width: ratio < 1 ? 128 : 220)
                                    }.buttonStyle(.plain)
                                }
                            }.padding(.horizontal, 20)
                        }.scrollIndicators(.hidden)
                    }
                } else if content.issue == nil {
                    ProgressView().accessibilityLabel("正在载入").padding(.horizontal, 20)
                }
                if let issue = content.issue {
                    VStack(alignment: .leading, spacing: 7) {
                        Text(issue).font(.subheadline).foregroundStyle(.secondary)
                        Button("重试") { Task { await reload() } }
                    }.padding(.horizontal, 20)
                }
            }
        }
    }

    private func reload(force: Bool = false) async {
        let revision = model.libraryRevision
        guard loadingRevision != revision, model.isCurrent(account), !Task.isCancelled else { return }
        loadingRevision = revision
        defer { if loadingRevision == revision { loadingRevision = nil } }
        async let libraries = fetch(.libraries, previous: home.libraries, force: force, revision: revision) {
            try await model.client.libraries(for: account)
        }
        async let resume = fetch(.resume, previous: home.resume, force: force, revision: revision) {
            try await model.client.resume(for: account)
        }
        async let recent = fetch(.recent, previous: home.recent, force: force, revision: revision) {
            try await model.client.recent(for: account)
        }
        let fresh = await HomeContent(libraries: libraries, resume: resume, recent: recent)
        if !Task.isCancelled, model.libraryRevision == revision, model.isCurrent(account) { home = fresh }
    }

    private func fetch(_ shelf: CatalogSnapshotCache.Shelf, previous: Shelf, force: Bool, revision: Int,
                       _ load: () async throws -> [MediaItem]) async -> Shelf {
        let cached = model.catalogCache.shelf(shelf, for: account.profile)
        if !force, previous.issue == nil, let cached, cached.isFresh { return Shelf(items: cached.value) }
        do {
            let entries = try await load()
            try Task.checkCancellation()
            guard model.libraryRevision == revision, model.isCurrent(account) else { return previous }
            model.catalogCache.storeShelf(entries, shelf, for: account.profile)
            return Shelf(items: entries)
        } catch {
            guard !Task.isCancelled, model.libraryRevision == revision, model.isCurrent(account) else { return previous }
            model.handle(error, account: account)
            return Shelf(items: previous.items ?? cached?.value, issue: arcMessage(error))
        }
    }

    private struct Shelf: Sendable {
        var items: [MediaItem]?
        var issue: String?
    }

    private struct HomeContent {
        var libraries: Shelf
        var resume: Shelf
        var recent: Shelf
    }
}

@MainActor
struct LibrariesView: View {
    let model: AppModel
    let account: JellyfinAccount
    @State private var libraries: [MediaItem]?
    @State private var issue: String?
    @State private var loading = false
    @State private var selection: LibraryRoot?
    @State private var detailPath: [MediaItem] = []
    @State private var compactColumn: NavigationSplitViewColumn = .sidebar

    private enum LibraryRoot: Hashable { case library(String), search }

    init(model: AppModel, account: JellyfinAccount) {
        self.model = model
        self.account = account
        _libraries = State(initialValue: model.catalogCache.shelf(.libraries, for: account.profile)?.value)
    }

    var body: some View {
        NavigationSplitView(preferredCompactColumn: $compactColumn) {
            sidebar
                .navigationTitle("媒体库")
                .navigationSplitViewColumnWidth(min: 240, ideal: 300, max: 360)
        } detail: {
            NavigationStack(path: $detailPath) {
                selectedDirectory
                    .id(selection)
                    .navigationDestination(for: MediaItem.self) { item in
                        CatalogDestination(model: model, account: account, item: item)
                    }
            }
        }
        .onChange(of: selection) { _, _ in detailPath.removeAll() }
        .task { await load() }
    }

    @ViewBuilder private var sidebar: some View {
        Group {
            if let libraries {
                List(selection: $selection) {
                    Section {
                        ForEach(libraries, id: \.id) { item in
                            NavigationLink(value: LibraryRoot.library(item.id)) {
                                Label(item.name, systemImage: "rectangle.stack")
                            }
                        }
                        NavigationLink(value: LibraryRoot.search) {
                            Label("搜索所有媒体", systemImage: "magnifyingglass")
                        }
                    }
                    if libraries.isEmpty {
                        Text("此账号暂无可访问的媒体库").foregroundStyle(.secondary)
                    }
                    if let issue {
                        Section {
                            Button("重试") { Task { await load(force: true) } }
                        } footer: { Text(issue) }
                    }
                }.listStyle(.sidebar).refreshable { await load(force: true) }
            } else if let issue {
                LoadProblem(message: issue) { Task { await load(force: true) } }
            } else {
                ProgressView("正在载入媒体库")
            }
        }
    }

    @ViewBuilder private var selectedDirectory: some View {
        switch selection {
        case .library(let id):
            if let folder = libraries?.first(where: { $0.id == id }) {
                DirectoryView(model: model, account: account, folder: folder)
            } else {
                ContentUnavailableView("媒体库已不可用", systemImage: "folder")
            }
        case .search:
            DirectoryView(model: model, account: account, folder: nil)
        case nil:
            ContentUnavailableView("选择媒体库", systemImage: "rectangle.stack")
        }
    }

    private func load(force: Bool = false) async {
        guard !loading, model.isCurrent(account), !Task.isCancelled else { return }
        if let cached = model.catalogCache.shelf(.libraries, for: account.profile) {
            libraries = cached.value
            if cached.isFresh, !force {
                issue = nil
                return
            }
        }
        loading = true
        defer { loading = false }
        issue = nil
        do {
            let entries = try await model.client.libraries(for: account)
            try Task.checkCancellation()
            guard model.isCurrent(account) else { return }
            libraries = entries
            model.catalogCache.storeShelf(entries, .libraries, for: account.profile)
        } catch where !Task.isCancelled {
            guard model.isCurrent(account) else { return }
            model.handle(error, account: account)
            issue = arcMessage(error)
        } catch {}
    }
}

struct CatalogDestination: View {
    let model: AppModel
    let account: JellyfinAccount
    let item: MediaItem
    @ViewBuilder
    var body: some View {
        if item.isFolder {
            DirectoryView(model: model, account: account, folder: item)
        } else {
            MediaDetailsView(model: model, account: account, initial: item)
        }
    }
}

struct MediaCard: View {
    let model: AppModel
    let account: JellyfinAccount
    let item: MediaItem
    let ratio: CGFloat
    var showProgress = false

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            MediaArtwork(model: model, account: account, item: item, ratio: ratio)
                .overlay(alignment: .bottom) {
                    if showProgress, let position = item.positionTicks, let total = item.runtimeTicks, total > 0 {
                        ProgressView(value: min(1, max(0, Double(position) / Double(total))))
                            .padding(.horizontal, 10).padding(.bottom, 6)
                            .accessibilityLabel("观看进度")
                    }
                }
            Text(item.name).font(.subheadline.weight(.medium)).lineLimit(2)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct MediaRow: View {
    let model: AppModel
    let account: JellyfinAccount
    let item: MediaItem

    var body: some View {
        HStack(spacing: 12) {
            MediaArtwork(model: model, account: account, item: item, width: 160).frame(width: 64)
            VStack(alignment: .leading, spacing: 4) {
                Text(item.name).font(.body).lineLimit(2)
                if let subtitle = item.subtitle { Text(subtitle).font(.footnote).foregroundStyle(.secondary) }
            }
            Spacer(minLength: 0)
            if item.isFolder {
                Image(systemName: "chevron.forward").font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary).accessibilityHidden(true)
            }
        }.contentShape(Rectangle())
    }
}
