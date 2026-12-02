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

    var body: some Scene {
        WindowGroup {
            AppRoot(model: model)
                .tint(ArcPalette.accent)
        }
        .commands {
            CommandGroup(after: .newItem) {
                Button("搜索") { model.requestedTab = "search" }.keyboardShortcut("f")
                Button("刷新资料库") { model.libraryRevision += 1 }.keyboardShortcut("r")
                Button("首页") { model.requestedTab = "home" }.keyboardShortcut("1")
                Button("媒体库") { model.requestedTab = "libraries" }.keyboardShortcut("2")
                Button("收藏") { model.requestedTab = "favorites" }.keyboardShortcut("3")
                Button("全局搜索") { model.requestedTab = "search" }.keyboardShortcut("4")
                Button("设置") { model.requestedTab = "settings" }.keyboardShortcut(",")
            }
        }
    }
}

@MainActor
final class ViewArcOrientationDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        OrientationLockController.shared.supportedOrientations
    }
}

@MainActor
private struct AppRoot: View {
    let model: AppModel
    @AppStorage("appearance.viewarc") private var appearance = ArcAppearance.theater
    @SceneStorage("scene.viewarc.selectedTab") private var selectedTab = "home"
    @Environment(\.horizontalSizeClass) private var widthClass
    @State private var showingLogin = false
    @State private var libraryTabs: [MediaItem] = []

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
        .safeAreaInset(edge: .top, spacing: 0) {
            if model.networkUnavailable, model.active != nil {
                Label("网络连接已断开", systemImage: "wifi.slash")
                    .font(.footnote).foregroundStyle(ArcTheme.warning)
                    .frame(maxWidth: .infinity).padding(7).background(ArcTheme.canvasElevated)
            }
        }
        .overlay(alignment: .top) {
            if let issue = model.playbackReportIssue, model.active != nil {
                HStack(spacing: 8) {
                    Text(issue).font(.footnote)
                    if let retry = model.playbackReportRetry {
                        Button("重试") { Task { await retry() } }.frame(minWidth: 44, minHeight: 44)
                    }
                    ArcGlassCircleButton(title: "关闭提示", symbol: "xmark", size: 28) { model.clearReportIssue() }
                }
                .padding(.leading, 12).background(.regularMaterial, in: .rect(cornerRadius: 12)).padding(.top, 6)
            }
        }
        .sheet(isPresented: $showingLogin) {
            NavigationStack { ServerLoginView(model: model) }
        }
        .alert("账号", isPresented: .init(
            get: { model.accountIssue != nil },
            set: { if !$0 { model.accountIssue = nil } }
        )) {
            Button("好", role: .cancel) { model.accountIssue = nil }
        } message: {
            Text(model.accountIssue ?? "")
        }
    }

    private func tabs(_ account: JellyfinAccount) -> some View {
        TabView(selection: $selectedTab) {
            Tab("首页", systemImage: "house", value: "home") {
                NavigationStack { HomeView(model: model, account: account) }
            }
            Tab("媒体库", systemImage: "rectangle.stack", value: "libraries") {
                NavigationStack { LibrariesView(model: model, account: account) }
            }
            Tab("收藏", systemImage: "heart", value: "favorites") {
                NavigationStack { FavoritesView(model: model, account: account) }
            }
            Tab("设置", systemImage: "gearshape", value: "settings") {
                NavigationStack { SettingsView(model: model) { showingLogin = true } }
            }
            if widthClass == .regular, !libraryTabs.isEmpty {
                TabSection("我的媒体库") {
                    ForEach(libraryTabs, id: \.id) { library in
                        Tab(library.name, systemImage: "rectangle.stack", value: "library/\(library.id)") {
                            NavigationStack { DirectoryView(model: model, account: account, folder: library) }
                        }
                    }
                }
            }
            Tab(value: "search", role: .search) {
                NavigationStack { GlobalSearchView(model: model, account: account) }
            }
        }
        .tabViewStyle(.sidebarAdaptable)
        .id(account.profile.id)
        .task(id: account.profile.id) { await loadLibraryTabs(account) }
        .onChange(of: widthClass) { _, size in
            if size == .compact, selectedTab.hasPrefix("library/") { selectedTab = "libraries" }
        }
        .onChange(of: model.requestedTab) { _, tab in
            if let tab { selectedTab = tab; model.requestedTab = nil }
        }
    }

    private func loadLibraryTabs(_ account: JellyfinAccount) async {
        libraryTabs = model.catalogCache.shelf(.libraries, for: account.profile)?.value ?? []
        do {
            let entries = try await model.client.libraries(for: account)
            guard !Task.isCancelled, model.isCurrent(account) else { return }
            libraryTabs = entries
            model.catalogCache.storeShelf(entries, .libraries, for: account.profile)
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
    private let vault = AccountVault()
    private var blockedExternalMediaServerIDs: Set<String> = []
    private(set) var profiles: [AccountProfile] = []
    private(set) var active: JellyfinAccount?
    private(set) var selectedProfile: AccountProfile?
    var accountIssue: String?
    var latestPlaybackDiagnostic: String?
    var playbackReportIssue: String?
    @ObservationIgnored var playbackReportRetry: (@MainActor () async -> Void)?
    var libraryRevision = 0
    var requestedTab: String?
    var requestedSearch: String?
    private(set) var networkUnavailable = false
    @ObservationIgnored private let connectivity = NWPathMonitor()

    init() {
        connectivity.pathUpdateHandler = { [weak self] path in
            let unavailable = path.status == .unsatisfied
            Task { @MainActor [weak self] in self?.networkUnavailable = unavailable }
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
        active = nil
        latestPlaybackDiagnostic = nil
        clearReportIssue()
        do {
            active = try vault.account(for: profile)
            UserDefaults.standard.set(Self.preferenceID(profile.id), forKey: Self.activeAccountKey)
        } catch {
            accountIssue = "此账号需要重新登录。"
        }
    }

    func finishLogin(_ account: JellyfinAccount) throws {
        try vault.save(account)
        catalogCache.remove(for: account.profile)
        userData.remove(account: account.profile.id)
        profiles = try vault.profiles()
        select(account.profile)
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
            catalogCache.remove(for: profile)
            userData.remove(account: profile.id)
            profiles = try vault.profiles()
            if !profiles.contains(where: { $0.server == profile.server }) {
                UserDefaults.standard.removeObject(forKey: Self.httpConsentKey(for: profile.server))
                setAllowsExternalMediaRedirects(true, for: profile.server)
            }
            thumbnails.clear(for: profile.id)
            if selectedProfile?.id == profile.id {
                active = nil
                selectedProfile = nil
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
        catalogCache.remove(for: account.profile)
        userData.remove(account: account.profile.id)
        active = nil
        latestPlaybackDiagnostic = nil
        thumbnails.clear(for: account.profile.id)
        accountIssue = "登录已过期，请重新连接服务器。"
    }

    func recordReportFailure(_ error: JellyfinError?, account: JellyfinAccount, retry: (@MainActor () async -> Void)? = nil) {
        guard isCurrent(account) else { return }
        playbackReportRetry = retry
        playbackReportIssue = error.map(arcMessage) ?? "观看进度同步失败。"
        if let error { handle(error, account: account) }
    }

    func clearReportIssue() {
        playbackReportIssue = nil
        playbackReportRetry = nil
    }

    func updateUserData(_ field: UserDataStore.Field, value: Bool, item: MediaItem, account: JellyfinAccount) async throws {
        guard isCurrent(account) else { throw CancellationError() }
        guard let change = userData.begin(field, value: value, item: item.id, account: account.profile.id) else { return }
        do {
            let state: UserItemData
            switch field {
            case .favorite: state = try await client.setFavorite(for: account, itemID: item.id, isFavorite: value)
            case .watched: state = try await client.setPlayed(for: account, itemID: item.id, isPlayed: value)
            }
            guard isCurrent(account) else { throw CancellationError() }
            userData.finish(change, value: (field == .favorite ? state.isFavorite : state.played) ?? value)
            catalogCache.invalidatePlayback(for: account.profile, itemID: item.id)
            libraryRevision += 1
        } catch {
            userData.finish(change, value: nil)
            handle(error, account: account)
            throw error
        }
    }

    func refreshAfterPlayback(account: JellyfinAccount, itemID: String) {
        guard isCurrent(account) else { return }
        userData.invalidateWatched(item: itemID, account: account.profile.id)
        catalogCache.invalidatePlayback(for: account.profile, itemID: itemID)
        libraryRevision += 1
    }

    func isCurrent(_ account: JellyfinAccount) -> Bool {
        guard let active, active.profile.id == account.profile.id else { return false }
        return active.keychainCredential == account.keychainCredential
    }

    static func preferenceID(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}
