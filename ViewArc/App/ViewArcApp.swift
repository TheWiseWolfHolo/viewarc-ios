import CryptoKit
import Network
import Observation
import SwiftUI
import UIKit
import ViewArcCore

@main
struct ViewArcApp: App {
    @State private var model = AppModel()
    @UIApplicationDelegateAdaptor(ViewArcOrientationDelegate.self) private var orientationDelegate
    #if DEBUG
    /// 截图测试通过它驱动正在运行的这一份应用。
    static private(set) weak var debugModel: AppModel?
    #endif

    var body: some Scene {
        WindowGroup {
            AppRoot(model: model)
                .modifier(AITranslationSyncLifecycle())
                #if DEBUG
                .onAppear { Self.debugModel = model }
                #endif
        }
        .commands {
            CommandGroup(after: .newItem) {
                Button("搜索") { model.requestedTab = "search" }.keyboardShortcut("f")
                Button("刷新资料库") { model.libraryRevision += 1 }.keyboardShortcut("r")
                Button("首页") { model.requestedTab = "home" }.keyboardShortcut("1")
                Button("媒体库") { model.requestedTab = "libraries" }.keyboardShortcut("2")
                Button("演员") { model.requestedTab = "people" }.keyboardShortcut("3")
                Button("收藏") { model.requestedTab = "favorites" }.keyboardShortcut("4")
            }
            // ⌘, 归系统的「设置」菜单项，另加一项会让两个快捷键冲突。
            CommandGroup(replacing: .appSettings) {
                Button("设置") { model.requestedTab = "settings" }.keyboardShortcut(",")
            }
        }
    }
}

@MainActor
final class ViewArcOrientationDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        OrientationLockController.shared.supportedOrientations(for: window?.windowScene)
    }
}


enum SearchIntent: Equatable, Hashable, Sendable {
    case keyword(String), tag(String), genre(String), studio(String)

    var term: String {
        switch self {
        case .keyword(let value), .tag(let value), .genre(let value), .studio(let value): value
        }
    }
}

struct SearchRequest: Equatable {
    let id = UUID()
    let intent: SearchIntent
}

enum CatalogRoute: Hashable {
    case play(item: MediaItem, siblings: [MediaItem] = [], fromBeginning: Bool = false)
    case person(id: String, name: String, initial: MediaItem?, tag: String?)
    case episode(item: MediaItem, siblings: [MediaItem])
    case cast(people: [MediaPerson])
}

enum AppNavigationDestination: Hashable {
    case item(MediaItem)
    case route(CatalogRoute)
}

struct AppNavigationRequest: Equatable {
    let id = UUID()
    let destination: AppNavigationDestination
}

struct PlaybackCatalogUpdate: Equatable {
    let id = UUID()
    let accountID: String
    let itemID: String
    let parentID: String?
    let isConfirmed: Bool
    func contains(_ itemID: String) -> Bool { self.itemID == itemID || parentID == itemID }
}


@MainActor
private struct AppRoot: View {
    let model: AppModel
    @AppStorage("appearance.viewarc") private var appearance = ArcAppearance.theater
    @SceneStorage("scene.viewarc.selectedTab") private var selectedTab = "home"
    @Environment(\.horizontalSizeClass) private var widthClass
    @State private var showingLogin = false
    @State private var showingSettings = false
    @State private var addingFromSettings = false
    @State private var libraryTabs: [MediaItem] = []
    @State private var paths: [String: NavigationPath] = [:]

    private var loginRequest: Binding<AccountProfile?> {
        Binding(get: { model.reauthenticationProfile }, set: { model.reauthenticationProfile = $0 })
    }

    var body: some View {
        Group {
            if let account = model.active {
                tabs(account)
            } else {
                NavigationStack {
                    ServerLoginView(model: model, preset: model.selectedProfile, showAccounts: true)
                }
                .id(model.selectedProfile?.id)
            }
        }
        .preferredColorScheme(appearance.colorScheme)
        .background(ArcPalette.background.ignoresSafeArea())
        .safeAreaInset(edge: .bottom, spacing: 0) { statusBanner }
        .sheet(isPresented: $showingLogin) {
            NavigationStack { ServerLoginView(model: model) }
        }
        .sheet(isPresented: $showingSettings) {
            NavigationStack {
                SettingsView(model: model, showsDismissButton: true) { addingFromSettings = true }
            }
            .sheet(isPresented: $addingFromSettings) { NavigationStack { ServerLoginView(model: model) } }
        }
        .sheet(item: loginRequest) { profile in
            NavigationStack { ServerLoginView(model: model, preset: profile) }
        }
        .sheet(item: Binding(get: { model.updates.announcement }, set: { model.updates.announcement = $0 })) { release in
            UpdateSheet(updater: model.updates, release: release)
        }
        .task { await model.updates.checkOnLaunch() }
        .localPlayer(Binding(get: { model.openedVideo }, set: { model.openedVideo = $0 }), model: model)
        .onOpenURL { url in
            guard url.isFileURL, model.openedVideo == nil else { return }
            Task {
                if let video = await model.local.video(opening: url) {
                    if model.openedVideo == nil { model.openedVideo = LocalPlayRequest(video: video) }
                } else { model.accountIssue = model.local.issue ?? "无法打开本机视频，请检查文件格式和访问权限。" }
            }
        }
        .alert("ViewArc", isPresented: .init(
            get: { model.accountIssue != nil },
            set: { if !$0 { model.accountIssue = nil } }
        )) {
            Button("好", role: .cancel) { model.accountIssue = nil }
        } message: {
            Text(model.accountIssue ?? "")
        }
    }

    @ViewBuilder private var statusBanner: some View {
        if model.active != nil {
            if let issue = model.playbackReportIssue {
                HStack(spacing: 8) {
                    Text(issue).font(.footnote)
                    Spacer(minLength: 4)
                    if model.history.hasPending {
                        Button("重试") { Task { await model.retryPlaybackReport() } }
                            .frame(minHeight: 44)
                    }
                    Button { model.history.dismissIssue() } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.body)
                            .foregroundStyle(ArcTheme.textSecondary)
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("关闭提示")
                }
                .padding(.leading, 12)
                .background(.regularMaterial, in: .rect(cornerRadius: 12))
                .padding(.horizontal, 12)
                .padding(.bottom, 4)
            } else if model.networkUnavailable {
                Label("网络连接已断开", systemImage: "wifi.slash")
                    .font(.footnote)
                    .foregroundStyle(ArcTheme.warning)
                    .frame(maxWidth: .infinity)
                    .padding(7)
                    .background(ArcTheme.canvasElevated)
            }
        }
    }

    private func tabs(_ account: JellyfinAccount) -> some View {
        TabView(selection: tabSelection) {
            Tab("首页", systemImage: "house", value: "home") {
                stack("home", account: account) { HomeView(model: model, account: account) }
            }
            Tab("媒体库", systemImage: "rectangle.stack", value: "libraries") {
                stack("libraries", account: account) { LibrariesView(model: model, account: account) }
            }
            Tab("演员", systemImage: "person.2", value: "people") {
                stack("people", account: account) { PeopleDirectoryView(model: model, account: account) }
            }
            Tab("收藏", systemImage: "heart", value: "favorites") {
                stack("favorites", account: account) { FavoritesView(model: model, account: account) }
            }
            if widthClass == .regular {
                Tab("设置", systemImage: "gearshape", value: "settings") {
                    stack("settings", account: account) { SettingsView(model: model) { showingLogin = true } }
                }
                .badge(model.updates.available == nil ? 0 : 1)
                if !libraryTabs.isEmpty {
                    TabSection("我的媒体库") {
                        ForEach(libraryTabs, id: \.id) { library in
                            let key = "library/\(library.id)"
                            Tab(library.name, systemImage: "rectangle.stack", value: key) {
                                stack(key, account: account) { DirectoryView(model: model, account: account, folder: library) }
                            }
                        }
                    }
                }
            }
            Tab(value: "search", role: .search) {
                stack("search", account: account) { GlobalSearchView(model: model, account: account) }
            }
        }
        .tabViewStyle(.sidebarAdaptable)
        .id(account.profile.id)
        .task(id: LibraryTabRequest(accountID: account.profile.id, revision: model.libraryRevision)) {
            await loadLibraryTabs(account, force: model.libraryRevision > 0)
        }
        .onChange(of: widthClass, initial: true) { _, size in
            if size != .regular, selectedTab == "settings" || selectedTab.hasPrefix("library/") {
                selectedTab = "libraries"
            }
        }
        .onChange(of: model.active?.profile.id) { previous, value in
            if previous != value {
                paths = [:]
                libraryTabs = []
                if selectedTab.hasPrefix("library/") { selectedTab = "libraries" }
            }
        }
        .onChange(of: model.requestedTab) { _, tab in
            guard let tab else { return }
            if tab == "settings", widthClass != .regular {
                showingSettings = true
            } else {
                selectTab(tab)
            }
            model.requestedTab = nil
        }
        .onChange(of: model.searchRequest?.id) { _, request in
            guard request != nil else { return }
            paths["search"] = NavigationPath()
            selectedTab = "search"
        }
        .onChange(of: model.navigationRequest?.id) { _, id in
            guard let id, let request = model.navigationRequest else { return }
            var path = paths[selectedTab] ?? NavigationPath()
            switch request.destination {
            case .item(let item): path.append(item)
            case .route(let route): path.append(route)
            }
            paths[selectedTab] = path
            model.consumeNavigationRequest(id)
        }
    }

    private var tabSelection: Binding<String> {
        Binding(get: { selectedTab }, set: { selectTab($0) })
    }

    private func selectTab(_ tab: String) {
        if tab == selectedTab, paths[tab]?.isEmpty == false {
            paths[tab] = NavigationPath()
        }
        selectedTab = tab
    }

    private func stack<Content: View>(_ tab: String, account: JellyfinAccount, @ViewBuilder content: () -> Content) -> some View {
        NavigationStack(path: Binding(get: { paths[tab] ?? NavigationPath() }, set: { paths[tab] = $0 })) {
            content()
                .navigationDestination(for: MediaItem.self) { item in
                    CatalogDestination(model: model, account: account, item: item)
                }
                .navigationDestination(for: CatalogRoute.self) { route in
                    switch route {
                    case let .play(item, siblings, fromBeginning):
                        MediaDetailsView(model: model, account: account, initial: item, siblingEpisodes: siblings,
                                         autoplay: true, autoplayFromBeginning: fromBeginning)
                    case let .person(id, name, initial, tag):
                        PersonDetailView(model: model, account: account, personID: id, name: name, initial: initial, initialTag: tag)
                    case let .episode(item, siblings):
                        MediaDetailsView(model: model, account: account, initial: item, siblingEpisodes: siblings)
                    case let .cast(people):
                        CastDirectoryView(model: model, account: account, people: people)
                    }
                }
        }
    }

    private struct LibraryTabRequest: Equatable {
        let accountID: String
        let revision: Int
    }

    private func loadLibraryTabs(_ account: JellyfinAccount, force: Bool = false) async {
        if let cache = await model.catalogCache.restoreShelf(.libraries, for: account.profile) {
            guard !Task.isCancelled, model.isCurrent(account) else { return }
            libraryTabs = cache.value
            if cache.isFresh, !force { return }
        }
        do {
            let entries = try await model.catalogCache.refreshLibraries(for: account, client: model.client)
            guard !Task.isCancelled, model.isCurrent(account) else { return }
            libraryTabs = entries

            if selectedTab.hasPrefix("library/"), !entries.contains(where: { "library/\($0.id)" == selectedTab }) {
                selectedTab = "libraries"
            }
        } catch is CancellationError {
            return
        } catch {
            model.handle(error, account: account)
        }
    }
}

@MainActor @Observable
final class AppModel {
    private static let activeAccountKey = "activeAccount.v1"
    private static let blockedExternalMediaServersKey = "blockedExternalMediaServers.v1"

    let client = JellyfinClient(device: UIDevice.current.model)
    let thumbnails = ThumbnailStore()
    let catalogCache = CatalogSnapshotCache()
    let userData = UserDataStore()
    let updates = AppUpdater()
    let local = LocalLibrary()
    var openedVideo: LocalPlayRequest?
    private let vault = AccountVault()
    private var blockedExternalMediaServerIDs: Set<String> = []
    private(set) var profiles: [AccountProfile] = []
    private(set) var active: JellyfinAccount?
    private(set) var selectedProfile: AccountProfile?
    var accountIssue: String?
    var latestPlaybackDiagnostic: String?
    let history = ViewingHistory()
    var playbackReportIssue: String? { history.issue }
    var libraryRevision = 0
    var requestedTab: String?
    private(set) var searchRequest: SearchRequest?
    private(set) var navigationRequest: AppNavigationRequest?
    var reauthenticationProfile: AccountProfile?
    private(set) var favoritesRevision = 0
    private(set) var latestFavoriteChange: (item: MediaItem, value: Bool)?
    private(set) var playbackUpdates: PlaybackCatalogUpdate?
    @ObservationIgnored private var peoplePaging: [String: Bool] = [:]
    @ObservationIgnored private var vocabularies: [String: (expires: ContinuousClock.Instant, value: LibraryFilters)] = [:]
    private(set) var networkUnavailable = false
    @ObservationIgnored private let connectivity = NWPathMonitor()

    init() {
        connectivity.pathUpdateHandler = { [weak self] path in
            let unavailable = path.status == .unsatisfied
            Task { @MainActor [weak self] in
                guard let self else { return }
                let restored = self.networkUnavailable && !unavailable
                self.networkUnavailable = unavailable
                if restored { await self.retryPlaybackReport() }
            }
        }
        connectivity.start(queue: DispatchQueue(label: "viewarc.connectivity"))
        blockedExternalMediaServerIDs = Set(
            UserDefaults.standard.stringArray(forKey: Self.blockedExternalMediaServersKey) ?? []
        )
        UserDefaults.standard.removeObject(forKey: "mediaRedirectHosts.v1")
        do {
            profiles = try vault.profiles()
            let last = UserDefaults.standard.string(forKey: Self.activeAccountKey)
            if let profile = profiles.first(where: { Self.preferenceID($0.id) == last }) ?? profiles.first {
                select(profile)
            }
        } catch {
            accountIssue = "无法读取钥匙串中的服务器账号。"
        }
    }

    deinit { connectivity.cancel() }

    func select(_ profile: AccountProfile) {
        guard !requiresHTTPConsent(for: profile.server) else {
            if active == nil { selectedProfile = profile }
            return
        }
        selectedProfile = profile
        reauthenticationProfile = nil
        searchRequest = nil
        navigationRequest = nil
        latestFavoriteChange = nil
        playbackUpdates = nil
        active = nil
        latestPlaybackDiagnostic = nil
        history.deactivate()
        do {
            active = try vault.account(for: profile)
            if let active { history.restore(active, userData: userData) }
            UserDefaults.standard.set(Self.preferenceID(profile.id), forKey: Self.activeAccountKey)
        } catch {
            accountIssue = "此账号需要重新登录。"
        }
    }

    func finishLogin(_ account: JellyfinAccount) throws {
        try vault.save(account)
        profiles = try vault.profiles()
        if active?.profile.id == account.profile.id {
            catalogCache.cancelRequests(for: account.profile)
            active = account
            reauthenticationProfile = nil
            history.restore(account, userData: userData)
            libraryRevision += 1
        } else {
            catalogCache.remove(for: account.profile)
            userData.remove(account: account.profile.id)
            select(account.profile)
        }
    }

    func openSearch(_ intent: SearchIntent) {
        searchRequest = SearchRequest(intent: intent)
    }

    func consumeSearchRequest(_ id: UUID) {
        if searchRequest?.id == id { searchRequest = nil }
    }

    func open(_ item: MediaItem) {
        navigationRequest = AppNavigationRequest(destination: .item(item))
    }

    func open(_ route: CatalogRoute) {
        navigationRequest = AppNavigationRequest(destination: .route(route))
    }

    func consumeNavigationRequest(_ id: UUID) {
        if navigationRequest?.id == id { navigationRequest = nil }
    }

    func catalogVocabulary(for account: JellyfinAccount) async throws -> LibraryFilters {
        let key = Self.preferenceID(account.profile.id)
        let clock = ContinuousClock()
        if let cached = vocabularies[key], cached.expires > clock.now { return cached.value }
        let result = try await client.filters(for: account)
        try Task.checkCancellation()
        guard isCurrent(account) else { throw CancellationError() }
        vocabularies[key] = (clock.now.advanced(by: .seconds(300)), result)
        return result
    }

    func supportsScopedPeople(for account: JellyfinAccount) async throws -> Bool {
        let key = Self.preferenceID(account.profile.id)
        if let cached = peoplePaging[key] { return cached }
        let version = try await client.serverVersion(on: account.profile.server)
        try Task.checkCancellation()
        guard isCurrent(account) else { throw CancellationError() }
        let components = version.split(separator: ".").prefix(2).compactMap { Int($0) }
        let supported = components.count == 2 && (components[0] > 10 || (components[0] == 10 && components[1] >= 12))
        peoplePaging[key] = supported
        return supported
    }

    func requiresHTTPConsent(for server: ServerAddress) -> Bool {
        server.url.scheme == "http" && !UserDefaults.standard.bool(forKey: Self.httpConsentKey(for: server))
    }

    func allowHTTP(to server: ServerAddress) {
        UserDefaults.standard.set(true, forKey: Self.httpConsentKey(for: server))
    }

    private static func httpConsentKey(for server: ServerAddress) -> String {
        "httpConsent.v1." + preferenceID(server.url.absoluteString)
    }

    func allowsExternalMediaRedirects(for server: ServerAddress) -> Bool {
        !blockedExternalMediaServerIDs.contains(Self.preferenceID(server.url.absoluteString))
    }

    func setAllowsExternalMediaRedirects(_ allowed: Bool, for server: ServerAddress) {
        let id = Self.preferenceID(server.url.absoluteString)
        if allowed {
            blockedExternalMediaServerIDs.remove(id)
        } else {
            blockedExternalMediaServerIDs.insert(id)
        }
        UserDefaults.standard.set(blockedExternalMediaServerIDs.sorted(), forKey: Self.blockedExternalMediaServersKey)
    }

    func forget(_ profile: AccountProfile) {
        do {
            try vault.remove(profile)
            history.forget(profile)
            Task {
                do { try await DialogueLibrary.shared.forget(account: Self.preferenceID(profile.id)) }
                catch { accountIssue = "账号已移除，未能清理这个账号的本机对白库。" }
            }
            UserDefaults.standard.removeObject(forKey: "catalog.searchHistory." + Self.preferenceID(profile.id))
            catalogCache.remove(for: profile)
            userData.remove(account: profile.id)
            let cacheKey = Self.preferenceID(profile.id)
            vocabularies.removeValue(forKey: cacheKey)
            peoplePaging.removeValue(forKey: cacheKey)
            profiles = try vault.profiles()
            if !profiles.contains(where: { $0.server == profile.server }) {
                UserDefaults.standard.removeObject(forKey: Self.httpConsentKey(for: profile.server))
                setAllowsExternalMediaRedirects(true, for: profile.server)
            }
            thumbnails.clear(for: profile.id)
            if selectedProfile?.id == profile.id {
                active = nil
                selectedProfile = nil
                reauthenticationProfile = nil
                searchRequest = nil
                latestFavoriteChange = nil
                playbackUpdates = nil
                history.deactivate()
                latestPlaybackDiagnostic = nil
                UserDefaults.standard.removeObject(forKey: Self.activeAccountKey)
                if let next = profiles.first { select(next) }
            }
        } catch {
            accountIssue = "无法移除此账号。"
        }
    }

    func handle(_ error: Error, account: JellyfinAccount) {
        guard isCurrent(account),
              let error = error as? JellyfinError, case .sessionExpired = error else { return }
        if reauthenticationProfile == nil { reauthenticationProfile = account.profile }
    }

    func retryPlaybackReport() async {
        if let active { await history.retry(for: active, model: self) }
    }

    func updateUserData(_ field: UserDataStore.Field, value: Bool, item: MediaItem, account: JellyfinAccount) async throws {
        guard isCurrent(account) else { throw CancellationError() }
        guard let change = userData.begin(field, value: value, item: item.id, account: account.profile.id) else { return }
        let confirmed: Bool
        do {
            let state: UserItemData
            switch field {
            case .favorite: state = try await client.setFavorite(for: account, itemID: item.id, isFavorite: value)
            case .watched:
                await history.lane.previous?.value
                guard isCurrent(account) else { throw CancellationError() }
                state = try await client.setPlayed(for: account, itemID: item.id, isPlayed: value)
            }
            confirmed = (field == .favorite ? state.isFavorite : state.played) ?? value
            userData.finish(change, value: confirmed)
            if field == .watched, isCurrent(account) {
                history.discard(item.id)
                if !confirmed { userData.recordPlaybackPosition(state.positionTicks ?? 0, itemID: item.id, account: account) }
                confirmPlaybackReport(account: account, itemID: item.id)
            }
        } catch {
            userData.finish(change, value: nil)
            handle(error, account: account)
            throw error
        }
        if (field != .watched || !isCurrent(account)) && profiles.contains(where: { $0.id == account.profile.id }) {
            catalogCache.invalidatePlayback(for: account.profile, itemID: item.id)
        }
        if isCurrent(account), field == .favorite {
            latestFavoriteChange = (item, confirmed)
            favoritesRevision += 1
        }
    }

    func refreshAfterPlayback(account: JellyfinAccount, itemID: String, parentID: String? = nil, positionTicks: Int64? = nil) {
        guard isCurrent(account) else { return }
        if let positionTicks { userData.recordPlaybackPosition(positionTicks, itemID: itemID, account: account) }
        catalogCache.invalidatePlayback(for: account.profile, itemID: itemID, parentID: parentID)
        playbackUpdates = PlaybackCatalogUpdate(accountID: account.profile.id, itemID: itemID, parentID: parentID,
                                                isConfirmed: positionTicks == nil)
    }

    func confirmPlaybackReport(account: JellyfinAccount, itemID: String, parentID: String? = nil) {
        guard isCurrent(account) else { return }
        userData.confirmPlaybackPosition(itemID: itemID, account: account)
        catalogCache.invalidatePlayback(for: account.profile, itemID: itemID, parentID: parentID)
        playbackUpdates = PlaybackCatalogUpdate(accountID: account.profile.id, itemID: itemID, parentID: parentID, isConfirmed: true)
    }

    func isCurrent(_ account: JellyfinAccount) -> Bool {
        guard let active, active.profile.id == account.profile.id else { return false }
        return active.keychainCredential == account.keychainCredential
    }

    private static let preferenceIDLock = NSLock()
    private static var preferenceIDCache: [String: String] = [:]

    static func preferenceID(_ value: String) -> String {
        preferenceIDLock.lock()
        if let cached = preferenceIDCache[value] {
            preferenceIDLock.unlock()
            return cached
        }
        preferenceIDLock.unlock()
        let hashed = SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
        preferenceIDLock.lock()
        if preferenceIDCache.count >= 512 { preferenceIDCache.removeAll(keepingCapacity: true) }
        preferenceIDCache[value] = hashed
        preferenceIDLock.unlock()
        return hashed
    }
}
