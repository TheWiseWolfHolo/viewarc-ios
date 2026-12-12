import Combine
import SwiftUI
import UIKit
import ViewArcCore

@MainActor
struct ServerLoginView: View {
    let model: AppModel
    var preset: AccountProfile? = nil
    var showAccounts = false

    @Environment(\.dismiss) private var dismiss
    @State private var address = ""
    @State private var username = ""
    @State private var password = ""
    @State private var issue: String?
    @State private var code: String?
    @State private var codeDeadline: Date?
    @State private var discovery: [LANDiscovery.Server] = []
    @State private var discoveryIssue: String?
    @State private var discoveryTask: Task<Void, Never>?
    @State private var pendingHTTP: HTTPAction?
    @State private var removingProfile: AccountProfile?
    @State private var operation: Task<Void, Never>?
    @FocusState private var focused: Field?

    private enum Field: Hashable { case address, username, password }
    private enum HTTPAction {
        case signIn(ServerAddress, quick: Bool)
        case restore(AccountProfile)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 26) {
                VStack(alignment: .leading, spacing: 8) {
                    Image("BrandMark")
                        .resizable()
                        .scaledToFit()
                        .frame(width: 76, height: 76)
                        .clipShape(RoundedRectangle(cornerRadius: 20))
                        .shadow(color: .black.opacity(0.15), radius: 8, y: 3)
                        .accessibilityHidden(true)
                    Text("ViewArc")
                        .font(.largeTitle.bold())
                }

                if showAccounts {
                    NavigationLink {
                        LocalLibraryView(model: model)
                    } label: {
                        Label("播放本机视频", systemImage: "folder")
                            .frame(maxWidth: .infinity, minHeight: 44)
                    }
                    .buttonStyle(.bordered)
                    .accessibilityHint("无需登录，可以打开文件或添加文件夹")
                }
                if showAccounts, !model.profiles.isEmpty {
                    savedAccounts
                }

                VStack(alignment: .leading, spacing: 14) {
                    loginField("服务器地址") {
                        // 直接写网址会被当成链接渲染成蓝色，看起来像已经填好了。
                        TextField("服务器地址", text: $address,
                                  prompt: Text(verbatim: "https://media.example.com/jellyfin"))
                            .keyboardType(.URL).textContentType(.URL)
                            .textInputAutocapitalization(.never).autocorrectionDisabled()
                            .focused($focused, equals: .address)
                            .submitLabel(.next).onSubmit { focused = .username }
                    }
                    lanDiscovery
                    loginField("用户名") {
                        TextField("用户名", text: $username)
                            .textContentType(.username)
                            .textInputAutocapitalization(.never).autocorrectionDisabled()
                            .focused($focused, equals: .username)
                            .submitLabel(.next).onSubmit { focused = .password }
                    }
                    loginField("密码") {
                        SecureField("密码", text: $password)
                            .textContentType(.password)
                            .focused($focused, equals: .password)
                            .submitLabel(.go)
                            .onSubmit { if canSignIn { start(quick: false) } }
                    }
                }
                .disabled(operation != nil)

                if let issue {
                    Label(issue, systemImage: "exclamationmark.circle")
                        .font(.footnote).foregroundStyle(ArcTheme.error)
                }

                VStack(spacing: 12) {
                    Button { start(quick: false) } label: {
                        Text("登录")
                    }
                    .buttonStyle(ArcPrimaryButtonStyle()).disabled(!canSignIn)

                    if let code {
                        VStack(spacing: 8) {
                            Text("在已登录的 Jellyfin 客户端中输入此代码")
                                .font(.subheadline).foregroundStyle(.secondary)
                            Text(code).font(.system(.title2, design: .monospaced, weight: .semibold))
                                .textSelection(.enabled)
                            HStack(spacing: 10) {
                                if let codeDeadline { Text(timerInterval: Date()...max(Date(), codeDeadline), countsDown: true).monospacedDigit() }
                                Button("复制", systemImage: "doc.on.doc") { UIPasteboard.general.string = code }.frame(minHeight: 44)
                            }.font(.footnote)
                        }
                    }

                    if operation != nil {
                        HStack(spacing: 10) {
                            ProgressView()
                            Button("取消") { cancel() }.buttonStyle(.borderless)
                        }
                    } else {
                        Button("使用 Quick Connect") { start(quick: true) }
                            .disabled(address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }

                }
            }
            .frame(maxWidth: 450)
            .padding(.horizontal, 28)
            .padding(.vertical, 30)
            .frame(maxWidth: .infinity)
        }
        .scrollDismissesKeyboard(.interactively)
        .background(ArcPalette.background.ignoresSafeArea())
        .confirmUnencryptedHTTP($pendingHTTP) { action in
            switch action {
            case .signIn(let server, let quick):
                authenticate(server: server, quick: quick)
            case .restore(let profile):
                model.allowHTTP(to: profile.server)
                model.select(profile)
            }
        }
        .confirmationDialog(
            "移除此账号？",
            isPresented: Binding(get: { removingProfile != nil }, set: { if !$0 { removingProfile = nil } }),
            titleVisibility: .visible,
            presenting: removingProfile
        ) { profile in
            Button("移除账号", role: .destructive) {
                model.forget(profile)
                removingProfile = nil
            }
        } message: { profile in
            Text("将从本机移除 \(profile.username)（\(profile.server.url.absoluteString)）、登录凭据及本机对白库中的相关副本。")
        }
        .toolbar {
            if !showAccounts {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭", systemImage: "xmark") { dismiss() }.labelStyle(.iconOnly)
                }
            }
        }
        .onAppear {
            if let preset, address.isEmpty {
                address = preset.server.url.absoluteString
                username = preset.username
            }
        }
        .onDisappear { cancel(); discoveryTask?.cancel(); discoveryTask = nil }
    }

    private var savedAccounts: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("已保存账号").font(.headline).accessibilityAddTraits(.isHeader)
            ForEach(model.profiles) { profile in
                Button { restore(profile) } label: {
                    AccountCardLabel(profile: profile, showsChevron: true)
                        .padding(12)
                        .background(ArcTheme.surfaceCard, in: RoundedRectangle(cornerRadius: ArcRadius.lg))
                        .contentShape(RoundedRectangle(cornerRadius: ArcRadius.lg))
                }
                .buttonStyle(.plain)
                .contextMenu {
                    Button("移除账号", systemImage: "trash", role: .destructive) { removingProfile = profile }
                }
            }
        }
        .disabled(operation != nil)
    }

    private var lanDiscovery: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button("发现局域网服务器", systemImage: "wifi", action: searchLAN)
                .disabled(discoveryTask != nil)
                .frame(minHeight: 44)
            if discoveryTask != nil { ProgressView("正在查找") }
            if let discoveryIssue {
                Text(discoveryIssue).font(.caption).foregroundStyle(ArcTheme.textSecondary)
            }
            ForEach(discovery) { server in
                Button {
                    address = server.address.url.absoluteString
                    focused = .username
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "server.rack")
                            .foregroundStyle(ArcTheme.accent)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(server.name.isEmpty ? "Jellyfin" : server.name).font(.subheadline.weight(.semibold))
                            Text(server.address.url.absoluteString)
                                .font(.caption).foregroundStyle(ArcTheme.textSecondary).lineLimit(1)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 6)
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .background(ArcTheme.surfaceCard, in: Capsule())
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
            }
        }
    }

    private var canSignIn: Bool {
        operation == nil && !address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
            !username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func loginField<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(title).font(.subheadline.weight(.medium)).foregroundStyle(ArcTheme.textPrimary)
            content()
                .padding(.horizontal, 14).frame(minHeight: 48)
                .background(ArcTheme.surfaceCard, in: RoundedRectangle(cornerRadius: ArcRadius.md, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: ArcRadius.md, style: .continuous)
                        .strokeBorder(ArcTheme.strokeHairline, lineWidth: 0.5)
                        .allowsHitTesting(false)
                }
                .accessibilityLabel(title)
        }
    }

    private func start(quick: Bool) {
        guard operation == nil else { return }
        focused = nil
        issue = nil
        do {
            let server = try ServerAddress(address)
            if model.requiresHTTPConsent(for: server) {
                pendingHTTP = .signIn(server, quick: quick)
            } else {
                authenticate(server: server, quick: quick)
            }
        } catch {
            issue = arcMessage(error)
        }
    }

    private func restore(_ profile: AccountProfile) {
        if model.requiresHTTPConsent(for: profile.server) {
            pendingHTTP = .restore(profile)
        } else {
            model.select(profile)
        }
    }

    private func authenticate(server: ServerAddress, quick: Bool) {
        let credentials = (username.trimmingCharacters(in: .whitespacesAndNewlines), password)
        operation = Task {
            defer {
                if !Task.isCancelled {
                    operation = nil
                    code = nil
                    codeDeadline = nil
                }
            }
            do {
                let account: JellyfinAccount
                if quick {
                    let challenge = try await model.client.startQuickConnect(server: server)
                    try Task.checkCancellation()
                    code = challenge.code
                    codeDeadline = Date().addingTimeInterval(120)
                    account = try await waitForApproval(server: server, challenge: challenge)
                } else {
                    account = try await model.client.authenticate(server: server, username: credentials.0, password: credentials.1)
                }
                try Task.checkCancellation()
                if server.url.scheme == "http" { model.allowHTTP(to: server) }
                try model.finishLogin(account)
                password = ""
                if !showAccounts { dismiss() }
            } catch where !Task.isCancelled {
                issue = (error as? JellyfinError).map(arcMessage) ?? "无法完成登录，请稍后重试。"
            } catch {}
        }
    }

    private func waitForApproval(server: ServerAddress, challenge: QuickConnectChallenge) async throws -> JellyfinAccount {
        let clock = ContinuousClock()
        let expiry = clock.now.advanced(by: .seconds(120))
        while clock.now < expiry {
            try await Task.sleep(for: .seconds(2))
            let account = try await model.client.pollQuickConnect(server: server, challenge: challenge)
            if let account { return account }
        }
        throw JellyfinError.quickConnectUnavailable
    }

    private func cancel() {
        operation?.cancel()
        operation = nil
        code = nil
        codeDeadline = nil
        password = ""
    }

    private func searchLAN() {
        discoveryIssue = nil
        discoveryTask = Task {
            defer { discoveryTask = nil }
            do {
                let servers = try await LANDiscovery.discover()
                try Task.checkCancellation()
                discovery = servers
                if servers.isEmpty { discoveryIssue = "未找到服务器，可以直接输入地址。" }
            } catch is CancellationError { return }
            catch { discoveryIssue = error.localizedDescription }
        }
    }
}

private struct AccountCardLabel: View {
    let profile: AccountProfile
    var showsChevron = false

    var body: some View {
        HStack(spacing: 12) {
            Text(profile.username.prefix(1).uppercased())
                .font(.headline)
                .foregroundStyle(ArcTheme.accent)
                .frame(width: 38, height: 38)
                .background(ArcTheme.accent.opacity(0.16), in: Circle())
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(profile.username).font(.subheadline.weight(.semibold)).foregroundStyle(.primary)
                Text(profile.server.url.absoluteString).font(.footnote).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle)
            }
            Spacer(minLength: 0)
            if showsChevron {
                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold)).foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

@MainActor
struct SettingsView: View {
    let model: AppModel
    var showsDismissButton = false
    let addAccount: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var toRemove: AccountProfile?
    @State private var clearingCache = false
    @State private var cacheClearResult: Bool?
    @State private var cacheBytes: Int = 0
    @State private var signingOut = false
    @State private var confirmLogout = false
    @State private var issue: String?
    @State private var vrDefaults = GlobalVRPreferences.load()
    @State private var subtitleDefaults = SubtitlePreferences.load()
    @State private var translation = AITranslationPreferences.load()
    @AppStorage("appearance.viewarc") private var appearance = ArcAppearance.theater
    @AppStorage("artwork.diskMiB") private var diskMiB = 256
    @AppStorage("playback.autoAdvance") private var autoAdvance = true
    @AppStorage("playback.partDelay") private var partDelay = 1
    @AppStorage("playback.skipSegments") private var autoSkipSegments = false
    @AppStorage("playback.autoLandscape") private var autoLandscape = false
    @AppStorage("playback.doubleTapEnabled") private var doubleTapEnabled = true
    @AppStorage("playback.doubleTapAction") private var doubleTapReset = true
    @AppStorage("playback.doubleTapSeconds") private var doubleTapSeconds = 10
    @AppStorage("playback.backgroundAudio") private var backgroundAudio = false

    private var vrPreferences: Binding<GlobalVRPreferences> {
        Binding(get: { vrDefaults }, set: { value in
            guard value != vrDefaults else { return }
            vrDefaults = value
            value.save()
        })
    }

    private var subtitlePreferences: Binding<SubtitlePreferences> {
        Binding(get: { subtitleDefaults }, set: { value in
            guard value != subtitleDefaults else { return }
            subtitleDefaults = value
            value.save()
        })
    }

    private func refreshPreferences() {
        vrDefaults = GlobalVRPreferences.load()
        subtitleDefaults = SubtitlePreferences.load()
        translation = AITranslationPreferences.load()
    }

    private var translationSummary: String {
        guard let slot = translation.slots.last else { return translation.mode.title }
        return "\(translation.mode.title) · \(translation[slot].model)"
    }

    var body: some View {
        List {
            accountSection.listRowBackground(ArcTheme.surfaceCard)
            playbackSection.listRowBackground(ArcTheme.surfaceCard)
            videoSection.listRowBackground(ArcTheme.surfaceCard)
            subtitlesSection.listRowBackground(ArcTheme.surfaceCard)
            storageSection.listRowBackground(ArcTheme.surfaceCard)
            aboutSection.listRowBackground(ArcTheme.surfaceCard)
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden).background(ArcPalette.background)
        .navigationTitle("设置")
        .toolbar {
            if showsDismissButton {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
        .task(id: diskMiB) {
            await model.thumbnails.setDiskLimit(diskMiB * 1024 * 1024)
            cacheBytes = await model.thumbnails.totalBytes()
        }
        .onAppear(perform: refreshPreferences)
        .onReceive(NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification, object: UserDefaults.standard)
            .receive(on: DispatchQueue.main)) { _ in refreshPreferences() }
        .alert(cacheClearResult == false ? "未能清除缩略图缓存" : "缩略图缓存已清除", isPresented: Binding(
            get: { cacheClearResult != nil }, set: { if !$0 { cacheClearResult = nil } }
        )) { Button("好", role: .cancel) {} }
        .confirmationDialog("移除此账号？", isPresented: .init(
            get: { toRemove != nil }, set: { if !$0 { toRemove = nil } }
        ), titleVisibility: .visible) {
            Button("移除", role: .destructive) {
                if let profile = toRemove { model.forget(profile) }
                toRemove = nil
            }
        }
        .confirmationDialog("退出当前 Jellyfin 会话？", isPresented: $confirmLogout, titleVisibility: .visible) {
            Button("退出登录", role: .destructive) { Task { await logout() } }
        }
        .alert("设置", isPresented: Binding(get: { issue != nil }, set: { if !$0 { issue = nil } })) {
            Button("好", role: .cancel) { issue = nil }
        } message: { Text(issue ?? "") }
    }

    private var accountSection: some View {
        Section("账号") {
            if let profile = model.active?.profile {
                AccountCardLabel(profile: profile)
                    .padding(.vertical, 4)
                    .accessibilityLabel("当前账号，\(profile.username)，\(profile.server.url.absoluteString)")
                    .swipeActions {
                        Button("移除", systemImage: "trash", role: .destructive) { toRemove = profile }
                    }
            }
            if model.profiles.contains(where: { $0.id != model.active?.profile.id }) {
                NavigationLink {
                    AccountSelectionView(model: model)
                } label: {
                    settingLabel("切换账号", symbol: "person.2", tint: ArcTheme.accent)
                }
            }
            Button(action: addAccount) {
                settingLabel("添加服务器或账号", symbol: "plus", tint: ArcTheme.accent)
            }
            if let server = model.active?.profile.server {
                Toggle("允许直连外部媒体地址", isOn: Binding(
                    get: { model.allowsExternalMediaRedirects(for: server) },
                    set: { model.setAllowsExternalMediaRedirects($0, for: server) }
                ))
                Button(role: .destructive) { confirmLogout = true } label: {
                    settingLabel("退出当前 Jellyfin 会话", symbol: "rectangle.portrait.and.arrow.right", tint: ArcTheme.error)
                }
                .disabled(signingOut)
            }
        }
    }

    private var playbackSection: some View {
        Section("播放") {
            Toggle("自动播放下一段或下一集", isOn: $autoAdvance)
            if autoAdvance {
                Picker("分片连播间隔", selection: $partDelay) {
                    Text("立即播放").tag(0)
                    Text("1 秒").tag(1)
                }
            }
            Toggle("自动跳过片头和片尾", isOn: $autoSkipSegments)
            Toggle("进入播放时自动横屏", isOn: $autoLandscape)
            Toggle("双击手势", isOn: $doubleTapEnabled)
            if doubleTapEnabled {
                Picker("双击快进或快退", selection: $doubleTapSeconds) {
                    Text("10 秒").tag(10)
                    Text("15 秒").tag(15)
                }
            }
            Toggle("后台播放音频", isOn: $backgroundAudio)
        }
    }

    private var videoSection: some View {
        Section("画面与 VR") {
            if doubleTapEnabled {
                Toggle("VR 双击中心归中", isOn: $doubleTapReset)
            }
            NavigationLink {
                List {
                    Section("观看方式") {
                        Picker("显示方式", selection: vrPreferences.display) {
                            ForEach(VRDisplayMode.allCases) { Text($0.title).tag($0) }
                        }
                        Toggle("陀螺仪", isOn: vrPreferences.motionEnabled)
                        Toggle("地平线锁定", isOn: vrPreferences.horizonLock)
                        ArcLabeledSlider("默认视野", value: vrPreferences.fieldOfView, in: 35...115, step: 1) { "\(Int($0))°" }
                        ArcLabeledSlider("拖动灵敏度", value: vrPreferences.sensitivity, in: 0.25...3)
                        ArcLabeledSlider("躺看仰角", value: vrPreferences.tiltOffset, in: -45...45, step: 1) { "\(Int($0))°" }
                        Picker("默认眼位", selection: vrPreferences.eye) {
                            ForEach(VREye.allCases) { Text($0.title).tag($0) }
                        }
                        if vrDefaults.display == .headset {
                            ArcLabeledSlider("瞳距偏移", value: vrPreferences.ipdShift, in: -0.15...0.15)
                            ArcLabeledSlider("镜片畸变", value: vrPreferences.distortionK1, in: 0...0.5)
                            ArcLabeledSlider("边缘校正", value: vrPreferences.distortionK2, in: 0...0.5)
                        }
                    }.listRowBackground(ArcTheme.surfaceCard)
                    if let profile = model.active?.profile,
                       let libraries = model.catalogCache.shelf(.libraries, for: profile)?.value, !libraries.isEmpty {
                        Section("每个媒体库的默认投影") {
                            ForEach(libraries, id: \.id) { library in
                                let key = GlobalVRPreferences.libraryKey(profile, library: library.id)
                                Picker(library.name, selection: Binding(get: { vrDefaults.libraryProjection[key] },
                                                                      set: { vrPreferences.wrappedValue.libraryProjection[key] = $0 })) {
                                    Text("自动识别").tag(nil as VRProjection?)
                                    ForEach(VRProjection.allCases) { Text($0.title).tag(Optional($0)) }
                                }
                                if vrDefaults.libraryProjection[key] == nil,
                                   let legacy = vrDefaults.libraryProjection[AppModel.preferenceID(library.id)] {
                                    Button("为「\(library.name)」沿用原有设置（\(legacy.title)）") {
                                        vrPreferences.wrappedValue.libraryProjection[key] = legacy
                                    }
                                }
                            }
                        }.listRowBackground(ArcTheme.surfaceCard)
                    }
                }
                .scrollContentBackground(.hidden).background(ArcPalette.background)
                .navigationTitle("VR 默认设置")
            } label: {
                settingLabel("VR 默认设置", symbol: "viewfinder", tint: ArcTheme.vrTint, summary: vrDefaults.display.title)
            }
        }
    }

    private var subtitlesSection: some View {
        Section("字幕与翻译") {
            NavigationLink {
                AITranslationSettingsView()
            } label: {
                settingLabel("AI 实时翻译", symbol: "waveform.badge.mic", tint: ArcTheme.accent,
                             summary: translationSummary)
            }
            ArcLanguagePicker(title: "首选音轨语言", language: subtitlePreferences.preferredAudioLanguage,
                              customPlaceholder: "音轨语言代码")
            ArcLanguagePicker(title: "首选字幕语言", language: subtitlePreferences.preferredSubtitleLanguage,
                              customPlaceholder: "字幕语言代码")
            NavigationLink {
                List {
                    Section { SubtitleOptionsView(preferences: subtitlePreferences) }
                        .listRowBackground(ArcTheme.surfaceCard)
                }
                .scrollContentBackground(.hidden).background(ArcPalette.background)
                .navigationTitle("字幕样式")
            } label: {
                settingLabel("字幕样式", symbol: "captions.bubble", tint: ArcTheme.accent)
            }
        }
    }

    private var storageSection: some View {
        Section("外观与存储") {
            Picker("外观", selection: $appearance) {
                ForEach(ArcAppearance.allCases) { Text($0.title).tag($0) }
            }
            LabeledContent("缩略图缓存", value: ByteCountFormatter.string(fromByteCount: Int64(cacheBytes), countStyle: .file)).monospacedDigit()
            Picker("磁盘缓存上限", selection: $diskMiB) {
                ForEach([128, 256, 512, 1024], id: \.self) { size in
                    Text(size == 1024 ? "1 GB" : "\(size) MB").monospacedDigit().tag(size)
                }
            }
            Button {
                clearingCache = true
                let operation = model.thumbnails.clear()
                Task {
                    cacheClearResult = await operation.value
                    cacheBytes = await model.thumbnails.totalBytes()
                    clearingCache = false
                }
            } label: {
                settingLabel("清除缩略图缓存", symbol: "trash", tint: ArcTheme.accent)
            }
            .disabled(clearingCache)
        }
    }

    private var aboutSection: some View {
        Section("关于") {
            let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
            let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""
            HStack(spacing: 12) {
                Image("BrandMark")
                    .resizable()
                    .scaledToFit()
                    .frame(width: 36, height: 36)
                    .clipShape(RoundedRectangle(cornerRadius: ArcRadius.sm))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text("ViewArc").font(.headline)
                    Text("版本 \(version) · 构建 \(build)").font(.footnote).foregroundStyle(.secondary).monospacedDigit()
                }
            }
            .accessibilityElement(children: .combine)
            UpdateSettingsRows(updater: model.updates)
            NavigationLink {
                DiagnosticsDetailView(diagnostic: model.latestPlaybackDiagnostic ?? "", notice: model.playbackReportIssue, canSave: true)
            } label: {
                settingLabel("本地播放诊断", symbol: "waveform.path.ecg", tint: ArcTheme.watched)
            }
            NavigationLink {
                SavedDiagnosticsView()
            } label: { settingLabel("已保存的诊断", symbol: "folder", tint: ArcTheme.accent) }
            NavigationLink {
                List {
                    Group {
                        Label("服务器账号保存在本机钥匙串中", systemImage: "lock")
                        Label("Jellyfin 凭据仅发送给已配置的服务器", systemImage: "server.rack")
                        Label("诊断仅在本机生成，可手动分享", systemImage: "doc.text")
                        Label("检查更新只读取 GitHub 公开的发布信息", systemImage: "arrow.down.circle")
                    }.listRowBackground(ArcTheme.surfaceCard)
                }
                .scrollContentBackground(.hidden).background(ArcPalette.background)
                .navigationTitle("隐私")
            } label: {
                settingLabel("隐私", symbol: "lock", tint: ArcTheme.warning)
            }
            NavigationLink {
                LicensesView()
            } label: {
                settingLabel("开源许可", symbol: "doc.plaintext", tint: ArcTheme.watched)
            }
            if let commit = Bundle.main.object(forInfoDictionaryKey: "ViewArcGitCommit") as? String {
                LabeledContent("Git 提交", value: commit).monospacedDigit().textSelection(.enabled)
            }
        }
    }

    private func settingLabel(_ title: String, symbol: String, tint: Color, summary: String? = nil) -> some View {
        HStack(spacing: 10) {
            ArcSettingRowIcon(symbol: symbol, tint: tint)
            Text(title).layoutPriority(1)
            if let summary {
                Spacer(minLength: 6)
                Text(summary).font(.subheadline).foregroundStyle(.secondary).lineLimit(2).multilineTextAlignment(.trailing)
            }
        }
    }

    private func logout() async {
        guard let account = model.active, !signingOut else { return }
        signingOut = true
        defer { signingOut = false }
        try? await model.client.logout(account: account)
        if model.active?.profile.id != account.profile.id || model.isCurrent(account) { model.forget(account.profile) }
    }
}

@MainActor
private struct AccountSelectionView: View {
    let model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var pendingHTTP: AccountProfile?
    @State private var toRemove: AccountProfile?

    var body: some View {
        List {
            ForEach(model.profiles.filter { $0.id != model.active?.profile.id }) { profile in
                Button {
                    if model.requiresHTTPConsent(for: profile.server) { pendingHTTP = profile }
                    else { select(profile) }
                } label: {
                    AccountCardLabel(profile: profile, showsChevron: true)
                }
                .swipeActions {
                    Button("移除", systemImage: "trash", role: .destructive) { toRemove = profile }
                }
                .listRowBackground(ArcTheme.surfaceCard)
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden).background(ArcPalette.background)
        .navigationTitle("切换账号")
        .confirmUnencryptedHTTP($pendingHTTP) { profile in
            model.allowHTTP(to: profile.server)
            select(profile)
        }
        .confirmationDialog("移除此账号？", isPresented: .init(
            get: { toRemove != nil }, set: { if !$0 { toRemove = nil } }
        ), titleVisibility: .visible, presenting: toRemove) { profile in
            Button("移除", role: .destructive) { model.forget(profile) }
        }
    }

    private func select(_ profile: AccountProfile) {
        model.select(profile)
        dismiss()
    }
}

private struct LicensesView: View {
    var body: some View {
        List {
            Section("ViewArc") {
                Text("MIT License").foregroundStyle(ArcTheme.textSecondary)
                link("源代码与构建脚本", "https://github.com/\(AppUpdater.repository)")
            }
            .listRowBackground(ArcTheme.surfaceCard)
            Section("播放组件") {
                Text("MPVKit（libmpv、FFmpeg 及其依赖），LGPL-3.0")
                link("MPVKit 源代码", "https://github.com/mpvkit/MPVKit/tree/1.0.0")
                link("组件清单与替换方式",
                     "https://github.com/\(AppUpdater.repository)/blob/main/docs/THIRD-PARTY.md")
            }
            .listRowBackground(ArcTheme.surfaceCard)
        }
        .scrollContentBackground(.hidden).background(ArcPalette.background)
        .navigationTitle("开源许可")
    }

    @ViewBuilder private func link(_ title: String, _ address: String) -> some View {
        if let url = URL(string: address) { Link(title, destination: url) }
    }
}

private struct SavedDiagnosticsView: View {
    @State private var reports: [URL] = []
    @State private var issue: String?

    var body: some View {
        List {
            if let issue { Text(issue).foregroundStyle(ArcTheme.warning) }
            if reports.isEmpty, issue == nil { ContentUnavailableView("暂无已保存的诊断", systemImage: "doc.text") }
            ForEach(reports, id: \.self) { url in
                ShareLink(item: url) { Label(url.deletingPathExtension().lastPathComponent, systemImage: "square.and.arrow.up") }
                    .listRowBackground(ArcTheme.surfaceCard)
            }
        }
        .scrollContentBackground(.hidden).background(ArcPalette.background)
        .navigationTitle("已保存的诊断")
        .task {
            do { reports = try await DiagnosticsRecorder.shared.savedReports() }
            catch { issue = "无法读取保存的诊断。" }
        }
    }
}

extension View {
    @MainActor
    func confirmUnencryptedHTTP<Action>(_ pending: Binding<Action?>, perform: @escaping (Action) -> Void) -> some View {
        alert("使用未加密的 HTTP 连接？", isPresented: Binding(
            get: { pending.wrappedValue != nil }, set: { if !$0 { pending.wrappedValue = nil } }
        ), presenting: pending.wrappedValue) { action in
            Button("接受风险并继续", role: .destructive) { perform(action) }
            Button("取消", role: .cancel) {}
        } message: { _ in
            Text("密码和访问令牌可能被同一网络上的其他人读取。优先使用 HTTPS。")
        }
    }
}
