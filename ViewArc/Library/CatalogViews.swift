import SwiftUI
import UIKit
import ViewArcCore

func visibleMediaTags(_ tags: [String]) -> [String] {
    tags.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !CatalogSearchMatching.isPinyinTag($0) }
}

@MainActor
struct HomeView: View {
    let model: AppModel
    let account: JellyfinAccount
    @State private var home: HomeContent
    @State private var shelfRequests: [CatalogSnapshotCache.Shelf: UUID] = [:]
    @State private var pendingServerChange: AccountProfile?
    @State private var perLibrary: [String: [MediaItem]] = [:]
    @State private var pageWidth: CGFloat = 0

    private var pageInset: CGFloat { UIDevice.current.userInterfaceIdiom == .pad ? 24 : 16 }
    private var heroItems: [MediaItem] {
        let resume = home.resume.items?.first {
            $0.isPlayable && !model.userData.value(.watched, item: $0, account: account)
        }
        var seen: Set<String> = []
        return ([resume].compactMap { $0 } + Array((home.recent.items ?? []).prefix(4))).filter {
            seen.insert($0.id).inserted
        }
    }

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
            if !heroItems.isEmpty {
                HomeHeroCarousel(model: model, account: account, items: heroItems)
                    .frame(height: UIDevice.current.userInterfaceIdiom == .pad ? 460 : min(pageWidth * 1.15, 500))
            } else {
                Color.clear.frame(height: 60)
            }
            LazyVStack(alignment: .leading, spacing: 28) {
                shelf("继续观看", content: Shelf(items: home.resume.items?.filter {
                    $0.isPlayable && !model.userData.value(.watched, item: $0, account: account)
                }, issue: home.resume.issue), ratio: 16 / 9, showProgress: true)
                shelf("媒体库", content: home.libraries, ratio: 16 / 9)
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
        .ignoresSafeArea(.container, edges: .top)
        .overlay(alignment: .top) { serverHeading }
        .onGeometryChange(for: CGFloat.self, of: { $0.size.width }) { pageWidth = $0 }
        .toolbar(.hidden, for: .navigationBar)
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
                    Text(account.profile.serverName).font(.subheadline.weight(.semibold)).lineLimit(1)
                    Image(systemName: "chevron.down").font(.caption.weight(.semibold))
                }.padding(.horizontal, 12).frame(height: 34)
                    .background(.black.opacity(0.26), in: Capsule())
                    .background(.ultraThinMaterial, in: Capsule())
                    .overlay { Capsule().strokeBorder(ArcTheme.glassGloss, lineWidth: 0.5) }
                    .frame(minHeight: 44).accessibilityLabel("切换服务器账号")
                    .accessibilityValue("\(account.profile.serverName)，\(account.profile.username)")
            }.buttonStyle(.plain)
            Spacer()
            ArcGlassCircleButton(title: "账号设置", symbol: "person.crop.circle", size: 36) {
                model.requestedTab = "settings"
            }
        }
        .padding(.horizontal, pageInset).foregroundStyle(.white)
    }

    @ViewBuilder
    private func shelf(_ title: String, content: Shelf, ratio: CGFloat, showProgress: Bool = false,
                       destination: MediaItem? = nil) -> some View {
        if content.items?.isEmpty == true, content.issue == nil, title != "媒体库" {
            EmptyView()
        } else {
            let width: CGFloat = ratio < 1 ? 132 : 244
            VStack(alignment: .leading, spacing: 12) {
                Group {
                    if let destination {
                        NavigationLink(value: destination) {
                            HStack(spacing: 7) {
                                ArcSectionHeader(title: title)
                                Image(systemName: "chevron.right").font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(ArcTheme.textSecondary).accessibilityHidden(true)
                            }
                        }.buttonStyle(.plain)
                    } else {
                        ArcSectionHeader(title: title)
                    }
                }.padding(.horizontal, pageInset)
                if let entries = content.items {
                    if entries.isEmpty {
                        if title == "媒体库" {
                            Text("此账号暂无可访问的媒体库").font(.subheadline)
                                .foregroundStyle(.secondary).padding(.horizontal, pageInset)
                        }
                    } else {
                        ScrollView(.horizontal) {
                            LazyHStack(alignment: .top, spacing: 12) {
                                ForEach(entries, id: \.id) { item in
                                    NavigationLink(value: item) {
                                        Group {
                                            if item.isFolder {
                                                LibraryArtworkCard(model: model, account: account, library: item)
                                            } else {
                                                MediaCard(model: model, account: account, item: item, ratio: ratio,
                                                          showProgress: showProgress, expectedWidth: Int(width))
                                            }
                                        }.frame(width: width)
                                    }.buttonStyle(.plain)
                                }
                            }.scrollTargetLayout()
                        }
                        .contentMargins(.horizontal, pageInset, for: .scrollContent)
                        .scrollTargetBehavior(.viewAligned(limitBehavior: .never))
                        .scrollIndicators(.hidden)
                    }
                } else if content.issue == nil {
                    skeleton(ratio: ratio)
                }
                if let issue = content.issue {
                    VStack(alignment: .leading, spacing: 7) {
                        Text(issue).font(.subheadline).foregroundStyle(.secondary)
                        Button("重试") { Task { await reload() } }
                    }.padding(.horizontal, pageInset)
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
        let cache = await model.catalogCache.restoreShelf(shelf, for: account.profile)
        guard !Task.isCancelled, model.isCurrent(account), shelfRequests[shelf] == request else { return }
        if home[shelf].items == nil, let cache { home[shelf].items = cache.value }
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
        let width: CGFloat = ratio < 1 ? 132 : 244
        return HStack(spacing: 12) {
            ForEach(0..<3) { _ in
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(ArcTheme.surfaceCard)
                    .frame(width: width, height: width / ratio)
                    .modifier(ArcShimmerModifier())
                    .clipShape(.rect(cornerRadius: 12))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .clipped()
        .padding(.horizontal, pageInset)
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
private struct HomeHeroCarousel: View {
    let model: AppModel
    let account: JellyfinAccount
    let items: [MediaItem]
    @State private var selection: String?

    var body: some View {
        TabView(selection: $selection) {
            ForEach(items, id: \.id) { item in
                slide(item).tag(Optional(item.id))
            }
        }
        .tabViewStyle(.page(indexDisplayMode: .never))
        .overlay(alignment: .bottom) {
            if items.count > 1 {
                HStack(spacing: 5) {
                    ForEach(items, id: \.id) { item in
                        let current = item.id == selection
                        Capsule().fill(.white.opacity(current ? 1 : 0.45))
                            .frame(width: current ? 18 : 5, height: 5)
                    }
                }
                .animation(.easeOut(duration: 0.2), value: selection)
                .padding(.bottom, 10)
                .accessibilityHidden(true)
            }
        }
        .onChange(of: items.map(\.id), initial: true) { _, ids in
            if !ids.contains(where: { $0 == selection }) { selection = ids.first }
        }
    }

    private func slide(_ item: MediaItem) -> some View {
        GeometryReader { proxy in
            let resume = item.isPlayable && !model.userData.value(.watched, item: item, account: account)
                && (model.userData.positionTicks(for: item, account: account) ?? 0) > 0
            let favorite = model.userData.value(.favorite, item: item, account: account)
            MediaArtwork(model: model, account: account, item: item, width: 960,
                         ratio: max(0.01, proxy.size.width / max(1, proxy.size.height)),
                         preferred: [.backdrop, .thumb, .primary], rounded: false)
                .overlay {
                    LinearGradient(stops: [.init(color: .black.opacity(0.28), location: 0),
                                           .init(color: .clear, location: 0.30),
                                           .init(color: .black.opacity(0.72), location: 0.76),
                                           .init(color: .black, location: 1)],
                                   startPoint: .top, endPoint: .bottom)
                }
                .overlay(alignment: .bottom) {
                    VStack(spacing: 9) {
                        Text(resume ? "继续观看" : "最近添加")
                            .font(.caption.weight(.semibold)).padding(.horizontal, 9).padding(.vertical, 4)
                            .overlay { Capsule().strokeBorder(.white.opacity(0.34), lineWidth: 0.5) }
                        HomeHeroTitle(model: model, account: account, item: item)
                        Text([item.productionYear.map { String($0) }, item.catalogDuration,
                              item.catalogRating.map { "★ \($0)" }].compactMap { $0 }.joined(separator: " · "))
                            .font(.footnote.monospacedDigit()).foregroundStyle(.white.opacity(0.76)).lineLimit(1)
                        HStack(spacing: 10) {
                            NavigationLink(value: item.isPlayable ? CatalogRoute.play(item: item) : nil) {
                                Label(resume ? "继续观看" : "播放", systemImage: "play.fill")
                            }.buttonStyle(ArcPrimaryButtonStyle(width: 168, height: 46))
                            .disabled(!item.isPlayable)
                            ArcGlassCircleButton(title: favorite ? "取消收藏" : "收藏", symbol: favorite ? "heart.fill" : "heart", size: 46) {
                                Task {
                                    do { try await model.updateUserData(.favorite, value: !favorite, item: item, account: account) }
                                    catch is CancellationError { return }
                                    catch { model.accountIssue = arcMessage(error) }
                                }
                            }.disabled(model.userData.isPending(.favorite, item: item, account: account))
                            NavigationLink(value: item) {
                                Label("详情", systemImage: "info").labelStyle(.iconOnly)
                                    .font(.system(size: 16, weight: .semibold)).frame(width: 46, height: 46)
                                    .background(.black.opacity(0.26), in: Circle())
                                    .background(.ultraThinMaterial, in: Circle())
                                    .overlay { Circle().strokeBorder(ArcTheme.glassGloss, lineWidth: 0.5) }
                            }.buttonStyle(ArcSpringPressStyle())
                        }.padding(.top, 4)
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 16).padding(.bottom, items.count > 1 ? 24 : 14)
                }
        }
        .clipped()
    }
}

private struct HomeHeroTitle: View {
    let model: AppModel
    let account: JellyfinAccount
    let item: MediaItem
    @State private var hasLogo = false

    var body: some View {
        ZStack {
            if !hasLogo { Text(item.name).font(.system(size: 28, weight: .bold)).lineLimit(2) }
            MediaArtwork(model: model, account: account, item: item, width: 480, ratio: 4,
                         preferred: [.logo], fit: true, rounded: false,
                         onImageAvailability: { hasLogo = $0 })
                .frame(maxHeight: hasLogo ? 56 : 0)
        }
        .frame(maxWidth: 224)
        .multilineTextAlignment(.center)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(item.name)
    }
}

private struct LibraryArtworkCard: View {
    let model: AppModel
    let account: JellyfinAccount
    let library: MediaItem

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        MediaArtwork(model: model, account: account, item: library, width: 480, ratio: 16 / 9,
                     preferred: [.thumb, .backdrop, .primary], rounded: false)
            .overlay(alignment: .bottom) {
                GeometryReader { proxy in
                    LinearGradient(colors: [.clear, .black.opacity(0.82)], startPoint: .top, endPoint: .bottom)
                        .frame(height: proxy.size.height * 0.52)
                        .frame(maxHeight: .infinity, alignment: .bottom)
                }
            }
            .overlay(alignment: .bottomLeading) {
                Label(library.name, systemImage: library.collectionSymbol)
                    .font(.system(size: 16, weight: .bold)).foregroundStyle(.white).lineLimit(1)
                    .padding(10)
            }
            .clipShape(shape)
            .overlay { shape.strokeBorder(ArcTheme.artworkGloss, lineWidth: 0.5).allowsHitTesting(false) }
    }
}

@MainActor
struct LibrariesView: View {
    let model: AppModel
    let account: JellyfinAccount
    @State private var libraries: [MediaItem]?
    @State private var issue: String?
    @State private var actorLibrary: MediaItem?
    private var pageInset: CGFloat { UIDevice.current.userInterfaceIdiom == .pad ? 24 : 16 }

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
                                    LibraryArtworkCard(model: model, account: account, library: library)
                                }.buttonStyle(.plain)
                            }
                        }.padding(.horizontal, pageInset).padding(.vertical, 16)
                        if let issue { Text(issue).font(.footnote).foregroundStyle(ArcTheme.warning) }
                    }.refreshable { await load(force: true) }
                }
            } else if let issue {
                LoadProblem(message: issue) { Task { await load(force: true) } }
            } else {
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 164), spacing: 12)], spacing: 12) {
                        ForEach(0..<4) { _ in
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .fill(ArcTheme.surfaceCard)
                                .aspectRatio(16 / 9, contentMode: .fit)
                                .modifier(ArcShimmerModifier())
                                .clipShape(.rect(cornerRadius: 14))
                        }
                    }.padding(.horizontal, pageInset).padding(.vertical, 16)
                }.accessibilityElement(children: .ignore).accessibilityLabel("正在载入媒体库")
            }
        }
        .background(ArcPalette.background)
        .navigationTitle("媒体库")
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
        if let cached = await model.catalogCache.restoreShelf(.libraries, for: account.profile) {
            guard !Task.isCancelled, model.isCurrent(account) else { return }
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
    @Environment(\.dismiss) private var dismiss
    let model: AppModel
    let account: JellyfinAccount
    let item: MediaItem
    @ViewBuilder
    var body: some View {
        if item.kind == "Series" {
            SeriesDetailView(model: model, account: account, item: item)
        } else if item.kind == "Person" {
            PersonDetailView(model: model, account: account, personID: item.id, name: item.name, initial: item)
        } else if item.kind == "Genre" || item.kind == "Studio" {
            Color.clear.task {
                dismiss()
                model.openSearch(item.kind == "Genre" ? .genre(item.name) : .studio(item.name))
            }
        } else if item.isFolder {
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
    var expectedWidth: Int? = nil
    @State private var cardWidth: Int?

    private var progress: Double? {
        guard let position = model.userData.positionTicks(for: item, account: account),
              let duration = item.runtimeTicks, position > 0, duration > 0,
              !model.userData.value(.watched, item: item, account: account) else { return nil }
        return Double(min(position, duration)) / Double(duration)
    }

    private var artworkWidth: Int? { (expectedWidth ?? cardWidth).map { max(88, min($0, 1_600)) * 2 } }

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
                ArcPosterCard(title: item.name, subtitle: item.productionYear.map { String($0) },
                              watched: model.userData.value(.watched, item: item, account: account)) {
                    artwork.overlay(alignment: .bottom) {
                        if let progress {
                            ArcHairlineProgress(value: progress).padding(.horizontal, 6).padding(.bottom, 6)
                        }
                    }
                }
            }
        }
        .onGeometryChange(for: Int.self) { proxy in
            Int(proxy.size.width.rounded(.up))
        } action: { width in
            if expectedWidth == nil, width > 0 { cardWidth = width }
        }
        .contextMenu { CatalogItemActions(model: model, account: account, item: item) }
    }

    private var artwork: some View {
        Group {
            if let artworkWidth {
                MediaArtwork(model: model, account: account, item: item, width: artworkWidth, ratio: ratio,
                             preferred: ratio > 1 ? [.thumb, .backdrop, .primary] : [.primary],
                             cornerRadius: showProgress ? 14 : 12)
            } else {
                RoundedRectangle(cornerRadius: showProgress ? 14 : 12, style: .continuous)
                    .fill(ArcTheme.surfaceCard).aspectRatio(ratio, contentMode: .fit)
            }
        }
        .overlay(alignment: .topLeading) {
            if let badge = item.catalogBadges.first(where: { $0 == "VR" || $0 == "8K" || $0.hasSuffix(" 段") }) {
                ArcBadge(title: badge, isVR: badge == "VR").padding(5)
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
                    ArcHairlineProgress(value: Double(min(position, duration)) / Double(duration)).frame(maxWidth: 160)
                }
            }
            Spacer(minLength: 0)
            if item.isFolder {
                Image(systemName: "chevron.forward").font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary).accessibilityHidden(true)
            }
        }
        .padding(8)
        .background(ArcTheme.surfaceCard, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .contentShape(Rectangle())
        .contextMenu { CatalogItemActions(model: model, account: account, item: item) }
    }
}
