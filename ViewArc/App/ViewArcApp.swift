import CryptoKit
import Observation
import SwiftUI
import ViewArcCore

@main
struct ViewArcApp: App {
    @State private var model = AppModel()

    var body: some Scene {
        WindowGroup {
            AppRoot(model: model)
                .tint(ArcPalette.accent)
        }
    }
}

@MainActor
private struct AppRoot: View {
    let model: AppModel
    @State private var showingLogin = false

    var body: some View {
        Group {
            if let account = model.active {
                TabView {
                    Tab("首页", systemImage: "house") {
                        NavigationStack { HomeView(model: model, account: account) }
                    }
                    Tab("媒体库", systemImage: "rectangle.stack") {
                        LibrariesView(model: model, account: account)
                    }
                    Tab("设置", systemImage: "gearshape") {
                        NavigationStack {
                            SettingsView(model: model) { showingLogin = true }
                        }
                    }
                }
                .id(account.profile.id)
            } else {
                NavigationStack {
                    ServerLoginView(model: model, preset: model.selectedProfile, showAccounts: true)
                }
                .id(model.selectedProfile?.id)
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
}

@MainActor @Observable
final class AppModel {
    private static let activeAccountKey = "activeAccount.v1"
    private static let blockedExternalMediaServersKey = "blockedExternalMediaServers.v1"

    let client = JellyfinClient()
    let thumbnails = ThumbnailStore()
    let catalogCache = CatalogSnapshotCache()
    private let vault = AccountVault()
    private var blockedExternalMediaServerIDs: Set<String> = []
    private(set) var profiles: [AccountProfile] = []
    private(set) var active: JellyfinAccount?
    private(set) var selectedProfile: AccountProfile?
    var accountIssue: String?
    var latestPlaybackDiagnostic: String?
    var playbackReportIssue: String?
    var libraryRevision = 0

    init() {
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

    func select(_ profile: AccountProfile) {
        guard !requiresHTTPConsent(for: profile.server) else {
            if active == nil { selectedProfile = profile }
            return
        }
        selectedProfile = profile
        active = nil
        latestPlaybackDiagnostic = nil
        playbackReportIssue = nil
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
            profiles = try vault.profiles()
            if !profiles.contains(where: { $0.server == profile.server }) {
                UserDefaults.standard.removeObject(forKey: Self.httpConsentKey(for: profile.server))
                setAllowsExternalMediaRedirects(true, for: profile.server)
            }
            thumbnails.clear()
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
        active = nil
        latestPlaybackDiagnostic = nil
        thumbnails.clear()
        accountIssue = "登录已过期，请重新连接服务器。"
    }

    func recordReportFailure(_ error: JellyfinError?, account: JellyfinAccount) {
        guard isCurrent(account) else { return }
        playbackReportIssue = error.map(arcMessage) ?? "观看进度同步失败。"
        if let error { handle(error, account: account) }
    }

    func refreshAfterPlayback(account: JellyfinAccount, itemID: String) {
        guard isCurrent(account) else { return }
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
