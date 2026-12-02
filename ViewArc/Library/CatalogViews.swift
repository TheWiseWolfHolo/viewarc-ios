import SwiftUI
import ViewArcCore

func visibleMediaTags(_ tags: [String]) -> [String] {
    tags.filter { tag in
        let prefix = tag.split(maxSplits: 1, whereSeparator: { $0.isWhitespace || ":：_-=＝|｜.·[]【】".contains($0) }).first
        guard let prefix else { return false }
        return !["py", "pinyin"].contains(prefix.lowercased())
    }
}

@MainActor
struct HomeView: View {
    let model: AppModel
    let account: JellyfinAccount
    @State private var home: HomeContent
    @State private var loadingRevision: Int?
    @State private var pendingServerChange: AccountProfile?
    @State private var perLibrary: [String: [MediaItem]] = [:]

    init(model: AppModel, account: JellyfinAccount) {
        self.model = model
        self.account = account
        let cache = model.catalogCache
        _home = State(initialValue: HomeContent(
            libraries: Shelf(items: cache.shelf(.libraries, for: account.profile)?.value),
            resume: Shelf(items: cache.shelf(.resume, for: account.profile)?.value),
            recent: Shelf(items: cache.shelf(.recent, for: account.profile)?.value),
            nextUp: Shelf(items: cache.shelf(.nextUp, for: account.profile)?.value),
            favorites: Shelf(items: cache.shelf(.favorites, for: account.profile)?.value),
            collections: Shelf(items: cache.shelf(.collections, for: account.profile)?.value)
        ))
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 30) {
                serverHeading

                shelf("继续观看", content: Shelf(items: home.resume.items?.filter {
                    $0.isPlayable && !model.userData.value(.watched, item: $0, account: account)
                }, issue: home.resume.issue), ratio: 16 / 9, showProgress: true)
                shelf("媒体库", content: home.libraries, ratio: 1.55)
                shelf("接下来观看", content: home.nextUp, ratio: 16 / 9)
                shelf("最近添加", content: home.recent, ratio: 2 / 3)
                ForEach(home.libraries.items ?? [], id: \.id) { library in
                    if let entries = perLibrary[library.id], !entries.isEmpty {
                        shelf("\(library.name) · 最近添加", content: Shelf(items: entries), ratio: 2 / 3, destination: library)
                    }
                }
                shelf("我的收藏", content: Shelf(items: home.favorites.items?.filter {
                    model.userData.value(.favorite, item: $0, account: account)
                }, issue: home.favorites.issue), ratio: 2 / 3)
                shelf("合集", content: home.collections, ratio: 2 / 3)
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
        .confirmUnencryptedHTTP($pendingServerChange) { profile in
            model.allowHTTP(to: profile.server)
            model.select(profile)
        }
    }

    private var serverHeading: some View {
        HStack {
            Menu {
                ForEach(model.profiles, id: \.id) { profile in
                    Button(profile.serverName) {
                        if model.requiresHTTPConsent(for: profile.server) { pendingServerChange = profile }
                        else { model.select(profile) }
                    }
                }
            } label: {
                HStack(spacing: 7) {
                    Text(account.profile.serverName).font(.system(size: 28, weight: .bold)).lineLimit(1)
                    Image(systemName: "chevron.down").font(.caption.weight(.semibold))
                }.frame(minHeight: 44).accessibilityLabel("切换服务器，当前 \(account.profile.serverName)")
            }.buttonStyle(.plain)
            Spacer()
            Button { model.requestedTab = "settings" } label: {
                Image(systemName: "person.crop.circle.fill").font(.system(size: 29))
                    .frame(width: 44, height: 44).accessibilityLabel("账号设置")
            }.buttonStyle(.plain)
        }
        .padding(.horizontal, 20).foregroundStyle(ArcTheme.textPrimary)
    }

    @ViewBuilder
    private func shelf(_ title: String, content: Shelf, ratio: CGFloat, showProgress: Bool = false,
                       destination: MediaItem? = nil) -> some View {
        if content.items?.isEmpty == true, content.issue == nil, title != "媒体库" {
            EmptyView()
        } else {
            VStack(alignment: .leading, spacing: 13) {
                HStack {
                    ArcSectionHeader(title: title)
                    if let destination {
                        NavigationLink(value: destination) {
                            Image(systemName: "chevron.right").frame(width: 44, height: 44).accessibilityLabel("查看全部")
                        }.buttonStyle(.plain)
                    }
                }.padding(.horizontal, 20)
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
        async let nextUp = fetch(.nextUp, previous: home.nextUp, force: force, revision: revision) {
            try await model.client.nextUp(for: account, limit: 16)
        }
        async let favorites = fetch(.favorites, previous: home.favorites, force: force, revision: revision) {
            try await model.client.favorites(for: account, limit: 16)
        }
        async let collections = fetch(.collections, previous: home.collections, force: force, revision: revision) {
            var filter = MediaFilter()
            filter.includeItemTypes = ["BoxSet"]
            filter.recursive = true
            return try await model.client.items(for: account, filter: filter, offset: 0, limit: 16).items
        }
        let fresh = await HomeContent(libraries: libraries, resume: resume, recent: recent, nextUp: nextUp,
                                      favorites: favorites, collections: collections)
        guard !Task.isCancelled, model.libraryRevision == revision, model.isCurrent(account) else { return }
        home = fresh
        for library in (fresh.libraries.items ?? []).prefix(6) {
            if !force, perLibrary[library.id] != nil { continue }
            do {
                let entries = try await model.client.recent(for: account, parentID: library.id, limit: 12)
                guard !Task.isCancelled, model.libraryRevision == revision, model.isCurrent(account) else { return }
                perLibrary[library.id] = entries
            } catch is CancellationError { return }
            catch { model.handle(error, account: account) }
        }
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
        var nextUp: Shelf
        var favorites: Shelf
        var collections: Shelf
    }
}

@MainActor
struct LibrariesView: View {
    let model: AppModel
    let account: JellyfinAccount
    @State private var libraries: [MediaItem]?
    @State private var issue: String?

    var body: some View {
        Group {
            if let libraries {
                if libraries.isEmpty {
                    ContentUnavailableView("没有媒体库", systemImage: "rectangle.stack")
                } else {
                    ScrollView {
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 164), spacing: 12)], spacing: 12) {
                            ForEach(libraries, id: \.id) { library in
                                NavigationLink(value: library) {
                                    Label(library.name, systemImage: library.collectionSymbol)
                                        .font(.headline).foregroundStyle(ArcTheme.textPrimary)
                                        .frame(maxWidth: .infinity, minHeight: 84, alignment: .leading)
                                        .padding(.horizontal, 14)
                                        .background(ArcTheme.surfaceCard, in: .rect(cornerRadius: 14))
                                        .overlay { RoundedRectangle(cornerRadius: 14).strokeBorder(ArcTheme.strokeHairline) }
                                }.buttonStyle(.plain)
                            }
                        }.padding(16)
                        if let issue { Text(issue).font(.footnote).foregroundStyle(ArcTheme.warning) }
                    }.refreshable { await load(force: true) }
                }
            } else if let issue {
                LoadProblem(message: issue) { Task { await load(force: true) } }
            } else {
                ProgressView("正在载入媒体库")
            }
        }
        .background(ArcPalette.background)
        .navigationTitle("媒体库")
        .navigationDestination(for: MediaItem.self) { CatalogDestination(model: model, account: account, item: $0) }
        .task(id: model.libraryRevision) { await load() }
    }

    private func load(force: Bool = false) async {
        if let cached = model.catalogCache.shelf(.libraries, for: account.profile) {
            libraries = cached.value
            if cached.isFresh, !force { return }
        }
        issue = nil
        do {
            let entries = try await model.client.libraries(for: account)
            guard !Task.isCancelled, model.isCurrent(account) else { return }
            libraries = entries
            model.catalogCache.storeShelf(entries, .libraries, for: account.profile)
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled, model.isCurrent(account) else { return }
            model.handle(error, account: account)
            issue = arcMessage(error)
        }
    }
}

extension MediaItem {
    var collectionSymbol: String {
        switch collectionType?.lowercased() {
        case "movies": "film"
        case "tvshows": "tv"
        case "music": "music.note"
        case "photos": "photo.on.rectangle"
        case "boxsets": "square.stack"
        default: "rectangle.stack"
        }
    }
}

struct CatalogDestination: View {
    let model: AppModel
    let account: JellyfinAccount
    let item: MediaItem
    @ViewBuilder
    var body: some View {
        if item.kind == "Series" {
            SeriesDetailView(model: model, account: account, item: item)
        } else if item.kind == "Person" {
            PersonDetailView(model: model, account: account, personID: item.id, name: item.name, initial: item)
        } else if item.isFolder || ["Genre", "Studio"].contains(item.kind) {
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
        Group {
            if showProgress, let position = item.positionTicks, let total = item.runtimeTicks, total > 0 {
                let watched = min(total, max(0, position))
                ArcContinueCard(title: item.name, remaining: "剩余 \((total - watched) / 600_000_000) 分钟",
                                progress: Double(watched) / Double(total)) {
                    MediaArtwork(model: model, account: account, item: item, ratio: ratio, preferred: [.thumb, .backdrop, .primary])
                }
            } else {
                ArcPosterCard(title: item.name) {
                    MediaArtwork(model: model, account: account, item: item, ratio: ratio,
                                 preferred: ratio > 1 ? [.thumb, .backdrop, .primary] : [.primary])
                        .overlay(alignment: .topTrailing) {
                            if model.userData.value(.watched, item: item, account: account) {
                                Image(systemName: "checkmark.circle.fill").foregroundStyle(ArcTheme.watched)
                                    .padding(6).accessibilityLabel("已观看")
                            }
                        }
                }
            }
        }
        .contextMenu { CatalogItemActions(model: model, account: account, item: item) }
    }
}

struct CatalogItemActions: View {
    let model: AppModel
    let account: JellyfinAccount
    let item: MediaItem

    var body: some View {
        let favorited = model.userData.value(.favorite, item: item, account: account)
        Button(favorited ? "取消收藏" : "收藏", systemImage: favorited ? "heart.slash" : "heart") {
            mutate(.favorite, to: !favorited)
        }
        if item.isPlayable {
            let watched = model.userData.value(.watched, item: item, account: account)
            Button(watched ? "标记未观看" : "标记已观看", systemImage: watched ? "circle" : "checkmark.circle") {
                mutate(.watched, to: !watched)
            }
        }
    }

    private func mutate(_ field: UserDataStore.Field, to value: Bool) {
        Task {
            do { try await model.updateUserData(field, value: value, item: item, account: account) }
            catch is CancellationError { return }
            catch { model.accountIssue = arcMessage(error) }
        }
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
