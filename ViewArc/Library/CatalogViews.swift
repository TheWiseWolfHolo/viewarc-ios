import SwiftUI
import ViewArcCore

func visibleMediaTags(_ tags: [String]) -> [String] {
    tags.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !CatalogSearchMatching.isPinyinTag($0) }
}

@MainActor
struct HomeView: View {
    let model: AppModel
    let account: JellyfinAccount
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @State private var home: HomeContent
    @State private var shelfRequests: [CatalogSnapshotCache.Shelf: UUID] = [:]
    @State private var pendingServerChange: AccountProfile?
    @State private var perLibrary: [String: [MediaItem]] = [:]
    @State private var recentRevision = UUID()
    @State private var loadedRecent: [String: UUID] = [:]
    @State private var viewportHeight: CGFloat = 844
    @State private var topSafeArea: CGFloat = 0
    @State private var serverHeadingHeight: CGFloat = 44

    private var regularWidth: Bool { ArcLayout.isRegularWidth(horizontalSizeClass) }
    private var pageInset: CGFloat { ArcLayout.pageInset(regularWidth: regularWidth) }
    private var heroHeight: CGFloat {
        ArcLayout.heroHeight(regularWidth: regularWidth, compactHeight: verticalSizeClass == .compact, viewportHeight: viewportHeight)
    }
    private var continuing: [MediaItem] {
        var seen = Set<String>()
        guard model.isCurrent(account) else { return [] }
        return (model.history.unfinished + (home.resume.items ?? [])).filter {
            $0.isPlayable && seen.insert($0.id).inserted && !model.history.completed($0)
                && !model.userData.value(.watched, item: $0, account: account)
                && (model.userData.positionTicks(for: $0, account: account) ?? 0) > 0
        }
    }
    private var heroItems: [MediaItem] {
        var seen = Set<String>()
        let items = Array(continuing.prefix(1)) + (home.recent.items ?? [])
        return Array(items.prefix(5).filter { seen.insert($0.id).inserted }.prefix(4))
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
                    .frame(height: heroHeight)
            } else {
                Color.clear.frame(height: regularWidth ? 24 : topSafeArea + serverHeadingHeight)
            }
            LazyVStack(alignment: .leading, spacing: 28) {
                let unfinished = continuing
                let continuingIDs = Set(unfinished.map(\.id))
                shelf("继续观看", content: Shelf(items: home.resume.items == nil && unfinished.isEmpty ? nil : unfinished,
                                             issue: home.resume.issue), ratio: 16 / 9, showProgress: true)
                if !regularWidth {
                    shelf("媒体库", content: home.libraries, ratio: 16 / 9)
                }
                shelf("接下来观看", content: Shelf(items: home.nextUp.items?.filter {
                    !continuingIDs.contains($0.id) && !model.userData.value(.watched, item: $0, account: account)
                }, issue: home.nextUp.issue), ratio: 16 / 9)
                let libraries = Array((home.libraries.items ?? []).prefix(6))
                if libraries.isEmpty || libraries.allSatisfy({ perLibrary[$0.id]?.isEmpty == true }) {
                    shelf("最近添加", content: home.recent, ratio: 2 / 3)
                }
                ForEach(libraries, id: \.id) { library in
                    if perLibrary[library.id]?.isEmpty != true || loadedRecent[library.id] != recentRevision {
                        shelf("\(library.name) · 最近添加", content: Shelf(items: perLibrary[library.id]),
                              ratio: 2 / 3, destination: library)
                            .task(id: recentRevision) { await loadRecent(for: library.id, revision: recentRevision) }
                    }
                }
                shelf("我的收藏", content: Shelf(items: home.favorites.items?.filter {
                    model.userData.value(.favorite, item: $0, account: account)
                }, issue: home.favorites.issue), ratio: 2 / 3)
                shelf("合集", content: home.collections, ratio: 2 / 3)
            }
            .padding(.vertical, 16)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .ignoresSafeArea(.container, edges: .top)
        .overlay(alignment: .top) {
            if !regularWidth {
                serverHeading.onGeometryChange(for: CGFloat.self, of: { $0.size.height }) {
                    serverHeadingHeight = $0
                }
            }
        }
        .onGeometryChange(for: CGFloat.self, of: { $0.safeAreaInsets.top }) { topSafeArea = $0 }
        .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { height in
            if height.isFinite && height > 0 { viewportHeight = height }
        }
        .toolbar(regularWidth ? .visible : .hidden, for: .navigationBar)
        .toolbarBackground(.hidden, for: .navigationBar)
        .toolbar {
            if regularWidth {
                ToolbarItem(placement: .topBarLeading) { serverMenu }
            }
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

    private var serverMenu: some View {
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
            }
            .foregroundStyle(regularWidth || heroItems.isEmpty ? ArcTheme.textPrimary : .white)
            .padding(.horizontal, 12).frame(height: 34)
            .arcGlass(in: Capsule(), interactive: true, darkFallback: !regularWidth && !heroItems.isEmpty)
            .shadow(color: .black.opacity(0.24), radius: 8, x: 0, y: 3)
            .frame(minHeight: 44).accessibilityLabel("切换服务器账号")
            .accessibilityValue("\(account.profile.serverName)，\(account.profile.username)")
        }.buttonStyle(ArcSpringPressStyle())
    }

    private var serverHeading: some View {
        HStack {
            serverMenu
            Spacer()
            ArcGlassCircleButton(title: model.updates.available == nil ? "设置" : "设置，有新版本", symbol: "gearshape",
                                 size: 36, foreground: heroItems.isEmpty ? ArcTheme.textPrimary : .white) {
                model.requestedTab = "settings"
            }
            .overlay(alignment: .topTrailing) {
                if model.updates.available != nil {
                    Circle().fill(ArcTheme.accent).frame(width: 9, height: 9)
                        .padding(5).allowsHitTesting(false).accessibilityHidden(true)
                }
            }
        }
        .padding(.horizontal, pageInset)
    }

    @ViewBuilder
    private func shelf(_ title: String, content: Shelf, ratio: CGFloat, showProgress: Bool = false,
                       destination: MediaItem? = nil) -> some View {
        if content.items?.isEmpty == true, content.issue == nil, title != "媒体库" {
            EmptyView()
        } else {
            let width: CGFloat = ratio < 1
                ? ArcLayout.posterWidth(regularWidth: regularWidth)
                : ArcLayout.continueCardWidth(regularWidth: regularWidth)
            VStack(alignment: .leading, spacing: 12) {
                Group {
                    if let destination {
                        NavigationLink(value: destination) {
                            HStack(spacing: 7) {
                                ArcSectionHeader(title: title)
                                Image(systemName: "chevron.right").font(.footnote.weight(.semibold))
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
                                    if showProgress {
                                        NavigationLink(value: CatalogRoute.play(item: item)) {
                                            MediaCard(model: model, account: account, item: item, ratio: ratio,
                                                      showProgress: true, expectedWidth: Int(width))
                                                .frame(width: width)
                                        }.buttonStyle(ArcCardPressStyle())
                                    } else {
                                        NavigationLink(value: item) {
                                            Group {
                                                if item.isFolder {
                                                    LibraryArtworkCard(model: model, account: account, library: item)
                                                } else {
                                                    MediaCard(model: model, account: account, item: item, ratio: ratio,
                                                              expectedWidth: Int(width))
                                                }
                                            }.frame(width: width)
                                        }.buttonStyle(ArcCardPressStyle())
                                    }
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
            return
        }
        let stateRevision = model.userData.revision
        do {
            let entries = try await requestShelf(shelf)
            guard !Task.isCancelled, model.isCurrent(account), shelfRequests[shelf] == request else { return }
            model.userData.reconcile(entries, account: account, since: stateRevision)
            home[shelf] = Shelf(items: entries)
            if shelf != .libraries { model.catalogCache.storeShelf(entries, shelf, for: account.profile) }
            if shelf == .libraries, force {
                let current = Set(entries.prefix(6).map(\.id))
                perLibrary = perLibrary.filter { current.contains($0.key) && !$0.value.isEmpty }
                loadedRecent = [:]
                recentRevision = UUID()
            }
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
        case .libraries: return try await model.catalogCache.refreshLibraries(for: account, client: model.client)
        case .resume: return try await model.client.resume(for: account)
        case .recent: return try await model.client.recent(for: account)
        case .nextUp: return try await model.client.nextUp(for: account, limit: 16)
        case .favorites: return try await model.client.favorites(for: account, limit: 16)
        case .collections:
            let filter = MediaFilter(includeItemTypes: ["BoxSet"], recursive: true)
            return try await model.client.items(for: account, filter: filter, offset: 0, limit: 16).items
        }
    }

    // 书架进入 LazyVStack 的可见区域时才请求，避免首页与多份最近添加同时争用连接。
    private func loadRecent(for id: String, revision: UUID) async {
        guard loadedRecent[id] != revision, model.isCurrent(account), !Task.isCancelled else { return }
        let stateRevision = model.userData.revision
        do {
            let entries = try await model.client.recent(for: account, parentID: id, limit: 12)
            guard !Task.isCancelled, model.isCurrent(account), revision == recentRevision else { return }
            model.userData.reconcile(entries, account: account, since: stateRevision)
            model.catalogCache.rememberLibrary(id, for: entries, account: account.profile)
            perLibrary[id] = entries
        } catch is CancellationError { return }
        catch {
            guard !Task.isCancelled, model.isCurrent(account), revision == recentRevision else { return }
            model.handle(error, account: account)
            if perLibrary[id] == nil { perLibrary[id] = [] }
        }
        loadedRecent[id] = revision
    }

    private func skeleton(ratio: CGFloat) -> some View {
        let width: CGFloat = ratio < 1
            ? ArcLayout.posterWidth(regularWidth: regularWidth)
            : ArcLayout.continueCardWidth(regularWidth: regularWidth)
        return HStack(spacing: 12) {
            ForEach(0..<3, id: \.self) { _ in
                RoundedRectangle(cornerRadius: ArcRadius.md, style: .continuous)
                    .fill(ArcTheme.surfaceCard)
                    .frame(width: width, height: width / ratio)
                    .modifier(ArcShimmerModifier())
                    .clipShape(RoundedRectangle(cornerRadius: ArcRadius.md, style: .continuous))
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
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Environment(\.displayScale) private var displayScale
    @State private var selection: String?

    private var compactHeight: Bool { verticalSizeClass == .compact }

    var body: some View {
        TabView(selection: $selection) {
            ForEach(items, id: \.id) { item in
                slide(item).tag(Optional(item.id))
            }
        }
        .tabViewStyle(.page(indexDisplayMode: .never))
        .overlay(alignment: .bottom) {
            if items.count > 1 {
                HStack(spacing: 6) {
                    ForEach(items, id: \.id) { item in
                        let current = item.id == selection
                        Capsule()
                            .fill(current ? ArcTheme.textPrimary : ArcTheme.textSecondary.opacity(0.42))
                            .frame(width: current ? 22 : 6, height: 5)
                    }
                }
                .animation(.spring(response: 0.32, dampingFraction: 0.80), value: selection)
                .padding(.bottom, 10)
                .accessibilityHidden(true)
            }
        }
        .onChange(of: items.map(\.id), initial: true) { previous, ids in
            if selection == nil || selection == previous.first || !ids.contains(where: { $0 == selection }) {
                selection = ids.first
            }
        }
        .task(id: items.map(\.id)) {
            // 提前取好另外几张大图，左右滑动时不再先露出占位。像素宽度要和 MediaArtwork 的取法一致。
            let width = Int(960 * max(1, displayScale / 2))
            await model.thumbnails.prefetch(client: model.client, account: account, items: items, width: width,
                                            preferred: [.backdrop, .thumb, .primary])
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
                .overlay { ArcTheme.heroScrim.allowsHitTesting(false) }
                .overlay(alignment: .bottom) {
                    Group {
                        if compactHeight {
                            HStack(spacing: 12) {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(item.name).font(.headline).lineLimit(2)
                                    metadata(for: item)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                actions(for: item, resume: resume, favorite: favorite)
                            }
                        } else {
                            VStack(spacing: 9) {
                                HomeHeroTitle(model: model, account: account, item: item)
                                metadata(for: item)
                                actions(for: item, resume: resume, favorite: favorite).padding(.top, 4)
                            }
                        }
                    }
                    .foregroundStyle(ArcTheme.textPrimary)
                    .padding(.horizontal, 16).padding(.bottom, items.count > 1 ? 26 : 16)
                }
        }
        .clipped()
    }

    private func metadata(for item: MediaItem) -> some View {
        let ticks = model.userData.positionTicks(for: item, account: account) ?? 0
        let progress = ticks > 0 && !model.userData.value(.watched, item: item, account: account)
            ? "看到 \(arcTime(Double(ticks) / 10_000_000))" : nil
        return Text([progress, item.genres.first, item.productionYear.map { String($0) }, item.catalogDuration,
                     item.catalogRating.map { "★ \($0)" }].compactMap { $0 }.joined(separator: " · "))
            .font(.footnote.monospacedDigit()).foregroundStyle(ArcTheme.textSecondary).lineLimit(1)
    }

    private func actions(for item: MediaItem, resume: Bool, favorite: Bool) -> some View {
        let size: CGFloat = compactHeight ? 44 : 46
        return HStack(spacing: compactHeight ? 6 : 10) {
            Group {
                if item.isPlayable {
                    NavigationLink(value: CatalogRoute.play(item: item)) {
                        Label(resume ? "继续观看" : "播放", systemImage: "play.fill")
                    }
                } else {
                    NavigationLink(value: item) {
                        Label("查看详情", systemImage: "info.circle")
                    }
                }
            }
            .buttonStyle(ArcPrimaryButtonStyle(width: compactHeight ? 132 : 168, height: size))
            ArcGlassCircleButton(title: favorite ? "取消收藏" : "收藏",
                                 symbol: favorite ? "heart.fill" : "heart",
                                 size: size, foreground: favorite ? ArcTheme.favorite : ArcTheme.textPrimary) {
                Task {
                    do { try await model.updateUserData(.favorite, value: !favorite, item: item, account: account) }
                    catch is CancellationError { return }
                    catch { model.accountIssue = arcMessage(error) }
                }
            }
            .symbolEffect(.bounce, value: favorite)
            .disabled(model.userData.isPending(.favorite, item: item, account: account))
            if item.isPlayable {
                NavigationLink(value: item) {
                    Label("详情", systemImage: "info").labelStyle(.iconOnly)
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(ArcTheme.textPrimary)
                        .frame(width: size, height: size)
                        .arcGlass(in: Circle(), interactive: true, darkFallback: false)
                        .shadow(color: .black.opacity(0.24), radius: 8, x: 0, y: 3)
                }.buttonStyle(ArcSpringPressStyle())
            }
        }
        .fixedSize(horizontal: true, vertical: false)
    }
}

private struct HomeHeroTitle: View {
    let model: AppModel
    let account: JellyfinAccount
    let item: MediaItem
    @Environment(\.colorScheme) private var colorScheme
    @State private var hasLogo = false

    var body: some View {
        ZStack {
            if colorScheme == .light || !hasLogo {
                Text(item.name)
                    .font(.largeTitle.bold())
                    .lineLimit(2).minimumScaleFactor(0.8)
            }
            if colorScheme == .dark {
                MediaArtwork(model: model, account: account, item: item, width: 640, ratio: 3,
                             preferred: [.logo], fit: true, rounded: false, contentAlignment: .bottom,
                             onImageAvailability: { hasLogo = $0 })
                    .frame(maxHeight: hasLogo ? 100 : 0)
            }
        }
        .frame(maxWidth: 300)
        .multilineTextAlignment(.center)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(item.name)
    }
}

private struct LibraryArtworkCard: View {
    let model: AppModel
    let account: JellyfinAccount
    let library: MediaItem
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: ArcRadius.md, style: .continuous)
        MediaArtwork(model: model, account: account, item: library, width: 480, ratio: 16 / 9,
                     preferred: [.thumb, .backdrop, .primary], rounded: false)
            .overlay {
                LinearGradient(stops: [.init(color: .clear, location: 0.34),
                                       .init(color: .black.opacity(0.82), location: 1)],
                               startPoint: .top, endPoint: .bottom)
                    .allowsHitTesting(false)
            }
            .overlay(alignment: .bottomLeading) {
                Text(library.name)
                    .font(.title3.bold()).foregroundStyle(.white).lineLimit(1)
                    .shadow(color: .black.opacity(0.42), radius: 4, x: 0, y: 1)
                    .padding(14)
            }
            .clipShape(shape)
            .overlay {
                shape.strokeBorder(ArcTheme.strokeHairline, lineWidth: 0.5).allowsHitTesting(false)
            }
            .shadow(color: colorScheme == .light ? ArcTheme.cardShadow : .clear, radius: 8, x: 0, y: 3)
    }
}

@MainActor
struct LibrariesView: View {
    let model: AppModel
    let account: JellyfinAccount
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @State private var libraries: [MediaItem]?
    @State private var issue: String?
    @State private var actorLibrary: MediaItem?
    private var regularWidth: Bool { ArcLayout.isRegularWidth(horizontalSizeClass) }
    private var pageInset: CGFloat { ArcLayout.pageInset(regularWidth: regularWidth) }

    var body: some View {
        let columns = [GridItem(.adaptive(minimum: 300), spacing: 12)]
        ScrollView {
            VStack(spacing: 16) {
                localEntry
                if let libraries {
                    if libraries.isEmpty {
                        ContentUnavailableView("没有媒体库", systemImage: "rectangle.stack")
                    } else {
                        LazyVGrid(columns: columns, spacing: 12) {
                            ForEach(libraries, id: \.id) { library in
                                NavigationLink(value: library) {
                                    LibraryArtworkCard(model: model, account: account, library: library)
                                }.buttonStyle(ArcCardPressStyle())
                            }
                        }
                        if let issue { Text(issue).font(.footnote).foregroundStyle(ArcTheme.warning) }
                    }
                } else if let issue {
                    LoadProblem(message: issue) { Task { await load(force: true) } }
                } else {
                    LazyVGrid(columns: columns, spacing: 12) {
                        ForEach(0..<4, id: \.self) { _ in
                            RoundedRectangle(cornerRadius: ArcRadius.md, style: .continuous)
                                .fill(ArcTheme.surfaceCard)
                                .aspectRatio(16 / 9, contentMode: .fit)
                                .modifier(ArcShimmerModifier())
                                .clipShape(RoundedRectangle(cornerRadius: ArcRadius.md, style: .continuous))
                        }
                    }
                    .accessibilityElement(children: .ignore).accessibilityLabel("正在载入媒体库")
                }
            }
            .padding(.horizontal, pageInset).padding(.vertical, 16)
        }
        .refreshable { await load(force: true) }
        .background(ArcPalette.background)
        .navigationTitle("媒体库")
        .navigationDestination(item: $actorLibrary) { library in PeopleDirectoryView(model: model, account: account, initialLibrary: library) }
        .toolbar {
            if !regularWidth {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("设置", systemImage: "gearshape") { model.requestedTab = "settings" }
                }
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

    private var localEntry: some View {
        NavigationLink {
            LocalLibraryView(model: model)
        } label: {
            HStack(spacing: 12) {
                ArcSettingRowIcon(symbol: "internaldrive", tint: ArcTheme.accent)
                Text("本机视频").font(.headline).foregroundStyle(ArcTheme.textPrimary)
                Spacer(minLength: 0)
                Image(systemName: "chevron.right").font(.footnote.weight(.semibold))
                    .foregroundStyle(ArcTheme.textSecondary).accessibilityHidden(true)
            }
            .padding(14)
            .background(ArcTheme.surfaceCard, in: RoundedRectangle(cornerRadius: ArcRadius.md, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(ArcCardPressStyle())
    }

    private func load(force: Bool = false) async {
        if let cached = await model.catalogCache.restoreShelf(.libraries, for: account.profile) {
            guard !Task.isCancelled, model.isCurrent(account) else { return }
            libraries = cached.value
            if cached.isFresh, !force { return }
        }
        issue = nil
        do {
            let entries = try await model.catalogCache.refreshLibraries(for: account, client: model.client)
            guard !Task.isCancelled, model.isCurrent(account) else { return }
            libraries = entries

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

    private var positionTicks: Int64? { model.userData.positionTicks(for: item, account: account) }

    private var progress: Double? {
        guard let position = positionTicks,
              let duration = item.runtimeTicks, position > 0, duration > 0,
              !model.userData.value(.watched, item: item, account: account) else { return nil }
        return Double(min(position, duration)) / Double(duration)
    }

    private var episodeContext: String? {
        guard item.kind == "Episode" else { return nil }
        let season = item.parentIndexNumber.map { "第 \($0) 季" }
        let episode = item.indexNumber.map { "第 \($0) 集" }
        let parts = [item.subtitle, season, episode].compactMap { $0 }.filter { !$0.isEmpty }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    var body: some View {
        let progress = progress
        Group {
            if showProgress {
                ArcContinueCard(title: item.name, subtitle: episodeContext,
                                remaining: progress == nil ? nil : catalogRemainingTime(runtimeTicks: item.runtimeTicks, positionTicks: positionTicks),
                                progress: progress) { artwork }
            } else {
                ArcPosterCard(title: item.name, subtitle: item.productionYear.map { String($0) },
                              watched: model.userData.value(.watched, item: item, account: account)) {
                    artwork.overlay(alignment: .bottom) {
                        if let progress {
                            ArcHairlineProgress(value: progress, onDarkMedia: true)
                                .padding(.horizontal, 8).padding(.bottom, 7)
                                .frame(height: 28, alignment: .bottom)
                                .background(alignment: .bottom) {
                                    LinearGradient(colors: [.clear, .black.opacity(0.68)], startPoint: .top, endPoint: .bottom)
                                        .clipShape(UnevenRoundedRectangle(bottomLeadingRadius: ArcRadius.md, bottomTrailingRadius: ArcRadius.md))
                                }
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
            if let width = expectedWidth ?? cardWidth {
                MediaArtwork(model: model, account: account, item: item, width: max(88, min(width, 1_600)) * 2, ratio: ratio,
                             preferred: ratio > 1 ? [.thumb, .backdrop, .primary] : [.primary],
                             cornerRadius: ArcRadius.md)
            } else {
                ArcTheme.surfaceCard
                    .aspectRatio(ratio, contentMode: .fit)
                    .clipShape(.rect(cornerRadius: ArcRadius.md))
            }
        }
        .overlay(alignment: .topLeading) {
            if let badge = item.catalogBadges.first(where: { $0 == "VR" || $0 == "8K" || $0.hasSuffix(" 段") }) {
                ArcBadge(title: badge, isVR: badge == "VR").padding(6)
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
        if item.isPlayable {
            let hasProgress = !model.userData.value(.watched, item: item, account: account)
                && (model.userData.positionTicks(for: item, account: account) ?? 0) > 0
            Button(hasProgress ? "继续播放" : "播放", systemImage: "play.fill") {
                model.open(CatalogRoute.play(item: item))
            }
            if hasProgress {
                Button("从头播放", systemImage: "gobackward") {
                    model.open(CatalogRoute.play(item: item, fromBeginning: true))
                }
            }
        }
        Button("查看详情", systemImage: "info.circle") { model.open(item) }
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

func catalogRemainingTime(runtimeTicks: Int64?, positionTicks: Int64?) -> String? {
    guard let runtimeTicks, runtimeTicks > 0, let positionTicks, positionTicks > 0 else { return nil }
    let minutes = (runtimeTicks - min(runtimeTicks, positionTicks)) / 600_000_000
    return minutes == 0 ? "剩余不足 1 分钟" : "剩余 \(minutes) 分钟"
}

struct MediaRow: View {
    let model: AppModel
    let account: JellyfinAccount
    let item: MediaItem
    @Environment(\.colorScheme) private var colorScheme

    private var secondary: String? {
        let metadata = [item.subtitle, item.productionYear.map { String($0) }, item.catalogDuration, item.catalogRating.map { "\($0) 分" }]
            .compactMap { $0 }
        return metadata.isEmpty ? nil : metadata.joined(separator: " · ")
    }

    var body: some View {
        let cardShape = RoundedRectangle(cornerRadius: ArcRadius.md, style: .continuous)
        HStack(spacing: 12) {
            MediaArtwork(model: model, account: account, item: item, width: 128,
                         ratio: item.isFolder ? 16 / 9 : 2 / 3, cornerRadius: ArcRadius.sm)
                .frame(width: 64)
            VStack(alignment: .leading, spacing: 4) {
                Text(item.name).font(.body.weight(.medium)).foregroundStyle(ArcTheme.textPrimary).lineLimit(2)
                if let secondary { Text(secondary).font(.footnote).foregroundStyle(ArcTheme.textSecondary).lineLimit(1) }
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
                    .foregroundStyle(ArcTheme.textTertiary).accessibilityHidden(true)
            }
        }
        .padding(10)
        .background(ArcTheme.surfaceCard, in: cardShape)
        .overlay {
            if colorScheme == .dark {
                cardShape.strokeBorder(ArcTheme.strokeHairline, lineWidth: 0.5).allowsHitTesting(false)
            }
        }
        .shadow(color: colorScheme == .light ? ArcTheme.cardShadow : .clear, radius: 6, x: 0, y: 2)
        .contentShape(cardShape)
        .contextMenu { CatalogItemActions(model: model, account: account, item: item) }
    }
}
