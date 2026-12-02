import SwiftUI
import ViewArcCore

func visibleMediaTags(_ tags: [String]) -> [String] {
    tags.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && CatalogSearchMatching.pinyinTagValue($0) == nil }
}

@MainActor
struct HomeView: View {
    let model: AppModel
    let account: JellyfinAccount
    @State private var home: HomeContent
    @State private var shelfRequests: [CatalogSnapshotCache.Shelf: UUID] = [:]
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
            LazyVStack(alignment: .leading, spacing: 26) {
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
        .task { await reload() }
        .onChange(of: model.libraryRevision) { _, _ in Task { await reload(force: true) } }
        .onChange(of: model.favoritesRevision) { _, _ in Task { await reload(for: [.favorites], force: true) } }
        .task(id: model.playbackUpdates?.id) {
            guard let update = model.playbackUpdates, update.isConfirmed, update.accountID == account.profile.id else { return }
            await reload(for: [.resume, .nextUp], force: true)
        }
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
                    let title = "\(profile.serverName) · \(profile.username)"
                    Button {
                        if model.requiresHTTPConsent(for: profile.server) { pendingServerChange = profile }
                        else { model.select(profile) }
                    } label: {
                        if profile.id == account.profile.id { Label(title, systemImage: "checkmark") }
                        else { Text(title) }
                    }
                    .disabled(profile.id == account.profile.id)
                }
            } label: {
                HStack(spacing: 7) {
                    Text(account.profile.serverName).font(.system(size: 28, weight: .bold)).lineLimit(1)
                    Image(systemName: "chevron.down").font(.caption.weight(.semibold))
                }.frame(minHeight: 44).accessibilityLabel("切换服务器账号")
                    .accessibilityValue("\(account.profile.serverName)，\(account.profile.username)")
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
                    skeleton(ratio: ratio)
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

    private func reload(for shelves: [CatalogSnapshotCache.Shelf] = CatalogSnapshotCache.Shelf.allCases, force: Bool = false) async {
        guard model.isCurrent(account), !Task.isCancelled else { return }
        await withTaskGroup(of: Void.self) { group in
            let ordered = shelves.sorted { $0 == .resume && $1 != .resume }
            for shelf in ordered {
                let priority: TaskPriority = shelf == .resume ? .userInitiated : .medium
                group.addTask(priority: priority) { await loadShelf(shelf, force: force) }
            }
        }
    }

    private func loadShelf(_ shelf: CatalogSnapshotCache.Shelf, force: Bool) async {
        let request = UUID()
        shelfRequests[shelf] = request
        let cache = model.catalogCache.shelf(shelf, for: account.profile)
        if !force, home[shelf].issue == nil, let cache, cache.isFresh {
            home[shelf] = Shelf(items: cache.value)
            if shelf == .libraries { await loadRecentPerLibrary(cache.value, request: request, force: false) }
            return
        }
        let stateRevision = model.userData.revision
        do {
            let entries = try await requestShelf(shelf)
            guard !Task.isCancelled, model.isCurrent(account), shelfRequests[shelf] == request else { return }
            model.userData.reconcile(entries, account: account, since: stateRevision)
            home[shelf] = Shelf(items: entries)
            model.catalogCache.storeShelf(entries, shelf, for: account.profile)
            if shelf == .libraries { await loadRecentPerLibrary(entries, request: request, force: force) }
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled, model.isCurrent(account), shelfRequests[shelf] == request else { return }
            model.handle(error, account: account)
            home[shelf] = Shelf(items: home[shelf].items ?? cache?.value, issue: arcMessage(error))
        }
    }

    private func requestShelf(_ shelf: CatalogSnapshotCache.Shelf) async throws -> [MediaItem] {
        switch shelf {
        case .libraries: return try await model.client.libraries(for: account)
        case .resume: return try await model.client.resume(for: account)
        case .recent: return try await model.client.recent(for: account)
        case .nextUp: return try await model.client.nextUp(for: account, limit: 16)
        case .favorites: return try await model.client.favorites(for: account, limit: 16)
        case .collections:
            let filter = MediaFilter(includeItemTypes: ["BoxSet"], recursive: true)
            return try await model.client.items(for: account, filter: filter, offset: 0, limit: 16).items
        }
    }

    private struct LibraryRecent: Sendable {
        let id: String
        let result: Result<[MediaItem], any Error>
    }

    private func loadRecentPerLibrary(_ libraries: [MediaItem], request: UUID, force: Bool) async {
        let pending = libraries.prefix(6).filter { force || perLibrary[$0.id] == nil }
        let client = model.client
        let stateRevision = model.userData.revision
        await withTaskGroup(of: LibraryRecent.self) { group in
            for library in pending {
                group.addTask {
                    do {
                        let entries = try await client.recent(for: account, parentID: library.id, limit: 12)
                        return LibraryRecent(id: library.id, result: .success(entries))
                    } catch { return LibraryRecent(id: library.id, result: .failure(error)) }
                }
            }
            for await response in group {
                guard !Task.isCancelled, model.isCurrent(account), shelfRequests[.libraries] == request else {
                    group.cancelAll()
                    return
                }
                switch response.result {
                case .success(let entries):
                    model.userData.reconcile(entries, account: account, since: stateRevision)
                    perLibrary[response.id] = entries
                case .failure(let error):
                    if !(error is CancellationError) { model.handle(error, account: account) }
                }
            }
        }
    }

    private func skeleton(ratio: CGFloat) -> some View {
        let width: CGFloat = ratio < 1 ? 128 : 200
        return HStack(spacing: 12) {
            ForEach(0..<3) { _ in
                RoundedRectangle(cornerRadius: 10)
                    .fill(ArcTheme.surfaceCard)
                    .frame(width: width, height: width / ratio)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .clipped()
        .padding(.horizontal, 20)
        .accessibilityLabel("正在载入")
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

        subscript(_ shelf: CatalogSnapshotCache.Shelf) -> Shelf {
            get {
                switch shelf {
                case .libraries: libraries
                case .resume: resume
                case .recent: recent
                case .nextUp: nextUp
                case .favorites: favorites
                case .collections: collections
                }
            }
            set {
                switch shelf {
                case .libraries: libraries = newValue
                case .resume: resume = newValue
                case .recent: recent = newValue
                case .nextUp: nextUp = newValue
                case .favorites: favorites = newValue
                case .collections: collections = newValue
                }
            }
        }
    }
}

@MainActor
struct LibrariesView: View {
    let model: AppModel
    let account: JellyfinAccount
    @State private var libraries: [MediaItem]?
    @State private var issue: String?
    @State private var actorLibrary: MediaItem?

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
                                    VStack(alignment: .leading, spacing: 6) {
                                        MediaArtwork(model: model, account: account, item: library, width: 300, ratio: 16 / 9,
                                                     preferred: [.thumb, .backdrop, .primary])
                                        Label(library.name, systemImage: library.collectionSymbol)
                                            .font(.headline).foregroundStyle(ArcTheme.textPrimary)
                                            .padding(.horizontal, 10).padding(.bottom, 10)
                                    }.background(ArcTheme.surfaceCard, in: .rect(cornerRadius: 12))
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
        .navigationDestination(item: $actorLibrary) { library in PeopleDirectoryView(model: model, account: account, initialLibrary: library) }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("设置", systemImage: "gearshape") { model.requestedTab = "settings" }
            }
            if let libraries, !libraries.isEmpty {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        ForEach(libraries) { library in
                            Button(library.name) { actorLibrary = library }
                        }
                    } label: { Label("按库浏览演员", systemImage: "person.2") }
                }
            }
        }
        .task { await load() }
        .onChange(of: model.libraryRevision) { _, _ in Task { await load(force: true) } }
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
    @State private var cardWidth = 128

    private var progress: Double? {
        guard let position = model.userData.positionTicks(for: item, account: account),
              let duration = item.runtimeTicks, position > 0, duration > 0,
              !model.userData.value(.watched, item: item, account: account) else { return nil }
        return Double(min(position, duration)) / Double(duration)
    }

    private var artworkWidth: Int { max(88, min(cardWidth, 1_600)) * 2 }

    private var episodeContext: String? {
        guard item.kind == "Episode" else { return nil }
        let season = item.parentIndexNumber.map { "第 \($0) 季" }
        let episode = item.indexNumber.map { "第 \($0) 集" }
        let parts = [item.subtitle, season, episode].compactMap { $0 }.filter { !$0.isEmpty }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private var remainingTime: String? {
        guard let duration = item.runtimeTicks, duration > 0,
              let position = model.userData.positionTicks(for: item, account: account), position > 0 else { return nil }
        let remaining = duration - min(duration, position)
        return remaining < 600_000_000 ? "剩余不足 1 分钟" : "剩余 \(remaining / 600_000_000) 分钟"
    }

    var body: some View {
        Group {
            if showProgress {
                ArcContinueCard(title: item.name, subtitle: episodeContext,
                                remaining: remainingTime, progress: progress) { artwork }
            } else {
                ArcPosterCard(title: item.name, subtitle: item.productionYear.map { String($0) }) {
                    artwork.overlay(alignment: .bottom) {
                        if let progress {
                            ProgressView(value: progress).tint(ArcTheme.accent).padding(.horizontal, 3).padding(.bottom, 4)
                        }
                    }
                }
            }
        }
        .onGeometryChange(for: Int.self) { proxy in
            Int(proxy.size.width.rounded(.up))
        } action: { width in
            if width > 0 { cardWidth = width }
        }
        .contextMenu { CatalogItemActions(model: model, account: account, item: item) }
    }

    private var artwork: some View {
        MediaArtwork(model: model, account: account, item: item, width: artworkWidth, ratio: ratio,
                     preferred: ratio > 1 ? [.thumb, .backdrop, .primary] : [.primary])
            .overlay(alignment: .topLeading) {
                HStack(spacing: 3) {
                    ForEach(item.catalogBadges, id: \.self) { badge in ArcBadge(title: badge, isVR: badge == "VR") }
                }.padding(4)
            }
            .overlay(alignment: .topTrailing) {
                if model.userData.value(.watched, item: item, account: account) {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(ArcTheme.watched)
                        .padding(6).accessibilityLabel("已观看")
                }
            }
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
        }.disabled(model.userData.isPending(.favorite, item: item, account: account))
        if item.isPlayable {
            let watched = model.userData.value(.watched, item: item, account: account)
            Button(watched ? "标记未观看" : "标记已观看", systemImage: watched ? "circle" : "checkmark.circle") {
                mutate(.watched, to: !watched)
            }.disabled(model.userData.isPending(.watched, item: item, account: account))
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

    private var secondary: String? {
        let metadata = [item.subtitle, item.productionYear.map { String($0) }, item.catalogDuration, item.catalogRating.map { "\($0) 分" }]
            .compactMap { $0 }
        return metadata.isEmpty ? nil : metadata.joined(separator: " · ")
    }

    var body: some View {
        HStack(spacing: 12) {
            MediaArtwork(model: model, account: account, item: item, width: 128, ratio: item.isFolder ? 16 / 9 : 2 / 3)
                .frame(width: 64)
            VStack(alignment: .leading, spacing: 4) {
                Text(item.name).font(.body).lineLimit(2)
                if let secondary { Text(secondary).font(.footnote).foregroundStyle(.secondary).lineLimit(1) }
                let badges = item.catalogBadges
                if !badges.isEmpty {
                    HStack(spacing: 4) {
                        ForEach(badges, id: \.self) { badge in ArcBadge(title: badge, isVR: badge == "VR") }
                    }
                }
                if let position = model.userData.positionTicks(for: item, account: account), let duration = item.runtimeTicks,
                   position > 0, duration > 0, !model.userData.value(.watched, item: item, account: account) {
                    ProgressView(value: Double(min(position, duration)) / Double(duration)).tint(ArcTheme.accent).frame(maxWidth: 160)
                }
            }
            Spacer(minLength: 0)
            if item.isFolder {
                Image(systemName: "chevron.forward").font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary).accessibilityHidden(true)
            }
        }
        .contentShape(Rectangle())
        .contextMenu { CatalogItemActions(model: model, account: account, item: item) }
    }
}
