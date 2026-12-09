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
                    Image(systemName: "viewfinder.circle")
                        .font(.largeTitle.weight(.medium))
                        .foregroundStyle(ArcTheme.accent)
                        .accessibilityHidden(true)
                    Text("ViewArc")
                        .font(.largeTitle.bold())
                    Text("连接 Jellyfin")
                        .font(.title3)
                        .foregroundStyle(ArcTheme.textSecondary)
                }

                VStack(alignment: .leading, spacing: 14) {
                    loginField("服务器地址") {
                        TextField("https://media.example.com/jellyfin", text: $address)
                            .keyboardType(.URL).textContentType(.URL)
                            .textInputAutocapitalization(.never).autocorrectionDisabled()
                            .focused($focused, equals: .address)
                            .submitLabel(.next).onSubmit { focused = .username }
                    }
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

                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        ArcSectionHeader(title: "局域网服务器")
                        Spacer()
                        Button("查找", systemImage: "wifi") { searchLAN() }
                            .disabled(discoveryTask != nil || operation != nil).frame(minHeight: 44)
                    }
                    if discoveryTask != nil { ProgressView("正在查找") }
                    if let discoveryIssue { Text(discoveryIssue).font(.caption).foregroundStyle(ArcTheme.textSecondary) }
                    ForEach(discovery) { server in
                        Button {
                            address = server.address.url.absoluteString
                            focused = .username
                        } label: {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(server.name.isEmpty ? "Jellyfin" : server.name).font(.subheadline.weight(.semibold))
                                Text(server.address.url.absoluteString).font(.caption).foregroundStyle(ArcTheme.textSecondary).lineLimit(1)
                            }.frame(maxWidth: .infinity, minHeight: 44, alignment: .leading).contentShape(Rectangle())
                        }.buttonStyle(.plain).disabled(operation != nil)
                    }
                }

                if showAccounts, !model.profiles.isEmpty {
                    VStack(alignment: .leading, spacing: 12) {
                        Text("已保存的账号").font(.headline)
                        if let preset, model.requiresHTTPConsent(for: preset.server) {
                            Button { restore(preset) } label: {
                                Label("使用已保存的账号继续", systemImage: "person.crop.circle")
                            }
                        }
                        ForEach(model.profiles, id: \.id) { profile in
                            if profile.id != preset?.id {
                                Button { restore(profile) } label: {
                                    Label(profile.username + " · " + profile.serverName, systemImage: "person.crop.circle")
                                }
                            }
                        }
                        if let preset {
                            Button("移除此账号", role: .destructive) { model.forget(preset) }
                        }
                    }
                    .disabled(operation != nil)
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

@MainActor
struct SettingsView: View {
    let model: AppModel
    var showsDismissButton = false
    let addAccount: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var toRemove: AccountProfile?
    @State private var pendingHTTP: AccountProfile?
    @State private var clearingCache = false
    @State private var cacheClearResult: Bool?
    @State private var cacheBytes: Int = 0
    @State private var signingOut = false
    @State private var confirmLogout = false
    @State private var issue: String?
    @State private var vrDefaults = GlobalVRPreferences.load()
    @State private var subtitleDefaults = SubtitlePreferences.load()
    @State private var translationMode = AITranslationPreferences.load().mode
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
        translationMode = AITranslationPreferences.load().mode
    }

    var body: some View {
        List {
            Section("服务器与账号") {
                ForEach(model.profiles, id: \.id) { profile in
                    Button {
                        if model.requiresHTTPConsent(for: profile.server) {
                            pendingHTTP = profile
                        } else if model.active?.profile.id != profile.id {
                            model.select(profile)
                        }
                    } label: {
                        HStack(spacing: 10) {
                            ArcSettingRowIcon(symbol: "server.rack", tint: ArcTheme.accent)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(profile.serverName).foregroundStyle(.primary)
                                Text(profile.username).font(.footnote).foregroundStyle(.secondary)
                            }
                            Spacer()
                            if model.active?.profile.id == profile.id {
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundStyle(ArcTheme.accent)
                                    .accessibilityLabel("当前账号")
                            }
                        }
                    }
                    .swipeActions {
                        Button("移除", systemImage: "trash", role: .destructive) { toRemove = profile }
                    }
                }
                Button("添加服务器或账号", systemImage: "plus", action: addAccount)
                if model.active?.profile != nil {
                    Button("退出当前 Jellyfin 会话", systemImage: "rectangle.portrait.and.arrow.right", role: .destructive) { confirmLogout = true }
                        .disabled(signingOut)
                }
            }.listRowBackground(ArcTheme.surfaceCard)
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
                    Toggle("VR 双击中心归中", isOn: $doubleTapReset)
                    Picker("双击跳转间隔", selection: $doubleTapSeconds) {
                        Text("10 秒").tag(10)
                        Text("15 秒").tag(15)
                    }
                }
                Toggle("后台播放音频", isOn: $backgroundAudio)
                if let server = model.active?.profile.server {
                    Toggle("允许外部媒体直放", isOn: Binding(
                        get: { model.allowsExternalMediaRedirects(for: server) },
                        set: { model.setAllowsExternalMediaRedirects($0, for: server) }
                    ))
                }
            }.listRowBackground(ArcTheme.surfaceCard)
            Section("VR 与字幕默认") {
                NavigationLink {
                    AITranslationSettingsView()
                } label: {
                    settingLabel("AI 实时翻译", symbol: "waveform.badge.mic", tint: ArcTheme.accent,
                                 summary: translationMode.title)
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
                                    let key = AppModel.preferenceID(library.id)
                                    Picker(library.name, selection: Binding(get: { vrDefaults.libraryProjection[key] },
                                                                          set: { vrPreferences.wrappedValue.libraryProjection[key] = $0 })) {
                                        Text("自动识别").tag(nil as VRProjection?)
                                        ForEach(VRProjection.allCases) { Text($0.title).tag(Optional($0)) }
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
                NavigationLink {
                    List {
                        Section("优先语言") {
                            PreferredLanguagePicker(title: "音轨", language: subtitlePreferences.preferredAudioLanguage)
                            PreferredLanguagePicker(title: "字幕", language: subtitlePreferences.preferredSubtitleLanguage)
                        }.listRowBackground(ArcTheme.surfaceCard)
                        Section("字幕样式") { SubtitleOptionsView(preferences: subtitlePreferences) }
                            .listRowBackground(ArcTheme.surfaceCard)
                    }
                    .scrollContentBackground(.hidden).background(ArcPalette.background)
                    .navigationTitle("字幕默认设置")
                } label: {
                    let language = subtitleDefaults.preferredSubtitleLanguage
                    settingLabel("字幕默认设置", symbol: "captions.bubble", tint: ArcTheme.accent,
                                 summary: language.isEmpty ? "自动" : (Locale.current.localizedString(forLanguageCode: language) ?? language))
                }
            }.listRowBackground(ArcTheme.surfaceCard)
            Section("外观与存储") {
                Picker("外观", selection: $appearance) {
                    ForEach(ArcAppearance.allCases) { Text($0.title).tag($0) }
                }
                LabeledContent("图片缓存", value: ByteCountFormatter.string(fromByteCount: Int64(cacheBytes), countStyle: .file)).monospacedDigit()
                Picker("磁盘缓存上限", selection: $diskMiB) {
                    ForEach([128, 256, 512, 1024], id: \.self) { size in
                        Text(size == 1024 ? "1 GB" : "\(size) MB").monospacedDigit().tag(size)
                    }
                }
                Button("清除图片缓存", systemImage: "photo") {
                    clearingCache = true
                    let operation = model.thumbnails.clear()
                    Task {
                        cacheClearResult = await operation.value
                        cacheBytes = await model.thumbnails.totalBytes()
                        clearingCache = false
                    }
                }
                .disabled(clearingCache)
            }.listRowBackground(ArcTheme.surfaceCard)
            Section("诊断与关于") {
                NavigationLink {
                    DiagnosticsDetailView(diagnostic: model.latestPlaybackDiagnostic ?? "", notice: model.playbackReportIssue, canSave: true)
                } label: {
                    settingLabel("播放诊断", symbol: "waveform.path.ecg", tint: ArcTheme.watched)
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
                        }.listRowBackground(ArcTheme.surfaceCard)
                    }
                    .scrollContentBackground(.hidden).background(ArcPalette.background)
                    .navigationTitle("隐私")
                } label: {
                    settingLabel("隐私", symbol: "lock", tint: ArcTheme.warning)
                }
                let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
                let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""
                LabeledContent("版本", value: "\(version) (\(build))").monospacedDigit()
                if let commit = Bundle.main.object(forInfoDictionaryKey: "ViewArcGitCommit") as? String {
                    LabeledContent("Git 提交", value: commit).monospacedDigit().textSelection(.enabled)
                }
            }.listRowBackground(ArcTheme.surfaceCard)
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
        .confirmUnencryptedHTTP($pendingHTTP) { profile in
            model.allowHTTP(to: profile.server)
            model.select(profile)
        }
        .alert(cacheClearResult == false ? "未能清除图片缓存" : "图片缓存已清除", isPresented: Binding(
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

    private func settingLabel(_ title: String, symbol: String, tint: Color, summary: String? = nil) -> some View {
        HStack(spacing: 10) {
            ArcSettingRowIcon(symbol: symbol, tint: tint)
            Text(title)
            if let summary {
                Spacer(minLength: 6)
                Text(summary).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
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

private struct PreferredLanguagePicker: View {
    let title: String
    @Binding var language: String
    @State private var editingCode = false
    private let codes = ["", "zh", "en", "ja", "ko", "fr", "de", "es", "ru"]

    var body: some View {
        let selected: String? = editingCode || !codes.contains(language) ? nil : language
        Picker(title, selection: Binding(get: { selected }, set: { value in
            editingCode = value == nil
            if let value { language = value }
        })) {
            ForEach(codes, id: \.self) { code in
                Text(code.isEmpty ? "自动" : (Locale.current.localizedString(forLanguageCode: code) ?? code)).tag(Optional(code))
            }
            Text("自定义语言代码").tag(nil as String?)
        }
        if selected == nil {
            TextField("\(title)语言代码", text: $language)
                .autocorrectionDisabled().textInputAutocapitalization(.never)
        }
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
