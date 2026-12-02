import SwiftUI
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
                VStack(alignment: .leading, spacing: 10) {
                    Image(systemName: "viewfinder.circle")
                        .font(.system(size: 38, weight: .medium))
                        .foregroundStyle(ArcPalette.accent)
                        .accessibilityHidden(true)
                    Text("ViewArc")
                        .font(.system(.largeTitle, design: .serif, weight: .semibold))
                    Text("连接 Jellyfin")
                        .font(.title3)
                        .foregroundStyle(.secondary)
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
                        .font(.footnote).foregroundStyle(.red)
                }

                VStack(spacing: 12) {
                    Button { start(quick: false) } label: {
                        Text("登录").frame(maxWidth: .infinity, minHeight: 30)
                    }
                    .buttonStyle(.borderedProminent).disabled(!canSignIn)

                    if let code {
                        VStack(spacing: 8) {
                            Text("在已登录的 Jellyfin 客户端中输入此代码")
                                .font(.subheadline).foregroundStyle(.secondary)
                            Text(code).font(.system(.title2, design: .monospaced, weight: .semibold))
                                .textSelection(.enabled)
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
        .onDisappear { cancel() }
    }

    private var canSignIn: Bool {
        operation == nil && !address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
            !username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func loginField<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(title).font(.subheadline.weight(.medium))
            content()
                .padding(13)
                .background(ArcPalette.surface, in: RoundedRectangle(cornerRadius: 11))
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
                }
            }
            do {
                let account: JellyfinAccount
                if quick {
                    let challenge = try await model.client.startQuickConnect(server: server)
                    try Task.checkCancellation()
                    code = challenge.code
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
        password = ""
    }
}

@MainActor
struct SettingsView: View {
    let model: AppModel
    let addAccount: () -> Void
    @State private var toRemove: AccountProfile?
    @State private var pendingHTTP: AccountProfile?
    @State private var clearingCache = false
    @State private var cacheClearResult: Bool?

    var body: some View {
        List {
            Section("服务器") {
                ForEach(model.profiles, id: \.id) { profile in
                    Button {
                        if model.requiresHTTPConsent(for: profile.server) {
                            pendingHTTP = profile
                        } else if model.active?.profile.id != profile.id {
                            model.select(profile)
                        }
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(profile.serverName).foregroundStyle(.primary)
                                Text(profile.username).font(.footnote).foregroundStyle(.secondary)
                            }
                            Spacer()
                            if model.active?.profile.id == profile.id {
                                Image(systemName: "checkmark.circle.fill")
                                    .accessibilityLabel("当前账号")
                            }
                        }
                    }
                    .swipeActions {
                        Button("移除", systemImage: "trash", role: .destructive) { toRemove = profile }
                    }
                }
                Button("添加服务器或账号", systemImage: "plus", action: addAccount)
            }
            Section("存储与隐私") {
                Button("清除图片缓存", systemImage: "photo") {
                    clearingCache = true
                    let operation = model.thumbnails.clear()
                    Task {
                        cacheClearResult = await operation.value
                        clearingCache = false
                    }
                }
                .disabled(clearingCache)
                NavigationLink("隐私") {
                    List {
                        Label("服务器账号保存在本机钥匙串中", systemImage: "lock")
                        Label("Jellyfin 凭据仅发送给已配置的服务器", systemImage: "server.rack")
                        Label("诊断仅在本机生成，可手动分享", systemImage: "doc.text")
                    }.navigationTitle("隐私")
                }
            }
            if let server = model.active?.profile.server {
                Section {
                    Toggle("允许外部媒体直放", isOn: Binding(
                        get: { model.allowsExternalMediaRedirects(for: server) },
                        set: { model.setAllowsExternalMediaRedirects($0, for: server) }
                    ))
                } header: {
                    Text("当前服务器")
                } footer: {
                    Text("直放时可跟随 Jellyfin 提供的外部 HTTPS 媒体地址。Jellyfin 凭据只发送给当前服务器。")
                }
            }
            Section("播放诊断") {
                if let diagnostic = model.latestPlaybackDiagnostic {
                    Text(diagnostic).font(.footnote.monospaced()).textSelection(.enabled)
                    ShareLink(item: diagnostic) { Label("分享诊断", systemImage: "square.and.arrow.up") }
                } else {
                    Text("本次启动后暂无播放记录").foregroundStyle(.secondary)
                }
            }
        }
        .navigationTitle("设置")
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
    }
}

private extension View {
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
