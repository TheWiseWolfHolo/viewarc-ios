import SwiftUI
import UniformTypeIdentifiers

struct AITranslationSyncSettingsView: View {
    let profileDidImport: () -> Void

    @State private var sync = AITranslationProfileSync.shared
    @State private var choosingFolder = false
    @State private var setup: Setup?
    @State private var confirming = false
    @State private var choice: Choice?
    @State private var folderIssue: String?
    @State private var importingProfile = false
    @State private var exportingProfile = false
    @State private var exportedProfile: AITranslationProfileDocument?
    @State private var profileStatus: String?

    private enum Setup: CaseIterable, Identifiable {
        case webDAV, s3
        var id: Self { self }
    }

    private enum Choice {
        case upload, download, unlink

        var title: String {
            switch self {
            case .upload: "上传本机配置"
            case .download: "使用同步位置的配置"
            case .unlink: "断开同步"
            }
        }

        var explanation: String {
            switch self {
            case .upload: "同步位置现有的 ViewArc 配置将被本机版本替换。"
            case .download: "本机 AI 设置将替换为同步位置的版本。"
            case .unlink: "配置文件会留在原处。"
            }
        }
    }

    private var requiresChoice: Bool { !sync.hasSharedVersion || sync.needsResolution }

    var body: some View {
        Form {
            syncSection.listRowBackground(ArcTheme.surfaceCard)
            Section("配置文件") { profileActions }
                .listRowBackground(ArcTheme.surfaceCard)
        }
        .scrollContentBackground(.hidden).background(ArcPalette.background)
        .navigationTitle("同步与备份")
        .navigationBarTitleDisplayMode(.inline)
        .disabled(sync.busy)
        .fileImporter(isPresented: $choosingFolder, allowedContentTypes: [.folder]) { result in
            switch result {
            case .success(let folder):
                Task { await sync.linkFiles(folder) }
            case .failure(let error) where (error as? CocoaError)?.code == .userCancelled:
                break
            case .failure:
                folderIssue = "无法打开所选文件夹。"
            }
        }
        .sheet(item: $setup) { destination in
            NavigationStack {
                switch destination {
                case .webDAV: AITranslationWebDAVSetup()
                case .s3: AITranslationS3Setup()
                }
            }
            .presentationBackground(ArcPalette.background)
        }
        .confirmationDialog("配置同步", isPresented: $confirming, titleVisibility: .visible, presenting: choice) { action in
            Button(action.title, role: .destructive) {
                Task {
                    switch action {
                    case .upload: await sync.synchronize(.upload)
                    case .download: await sync.synchronize(.download)
                    case .unlink: await sync.unlink()
                    }
                }
            }
        } message: { action in
            Text(action.explanation)
        }
    }

    private var syncSection: some View {
        Section("同步") {
            if let destination = sync.destination {
                LabeledContent("同步位置", value: displayName(destination))
                if requiresChoice {
                    Button(Choice.upload.title) { confirm(.upload) }.disabled(sync.hasPendingPreferences)
                    Button(Choice.download.title) { confirm(.download) }.disabled(sync.hasPendingPreferences)
                    Button(Choice.unlink.title, role: .destructive) { confirm(.unlink) }
                } else {
                    Toggle("前台自动同步", isOn: Binding(get: { sync.isAutomatic }, set: sync.setAutomatic))
                    Button("立即同步") { Task { await sync.synchronize(.reconcile) } }.disabled(sync.hasPendingPreferences)
                    Menu("管理同步") {
                        Button(Choice.upload.title) { confirm(.upload) }.disabled(sync.hasPendingPreferences)
                        Button(Choice.download.title) { confirm(.download) }.disabled(sync.hasPendingPreferences)
                        Button(Choice.unlink.title, role: .destructive) { confirm(.unlink) }
                    }
                }
                statusText
            } else {
                Button {
                    folderIssue = nil
                    choosingFolder = true
                } label: {
                    actionLabel("关联 iCloud Drive 文件夹", symbol: "icloud")
                }
                Button {
                    folderIssue = nil
                    setup = .webDAV
                } label: {
                    actionLabel("关联 WebDAV", symbol: "server.rack")
                }
                Button {
                    folderIssue = nil
                    setup = .s3
                } label: {
                    actionLabel("关联 S3 兼容存储", symbol: "externaldrive.connected.to.line.below")
                }
                if case .error = sync.status { statusText }
                if let folderIssue { Text(folderIssue).font(.footnote).foregroundStyle(ArcTheme.warning) }
            }
            if sync.busy { ProgressView().accessibilityLabel("正在同步配置") }
        }
    }

    @ViewBuilder private var profileActions: some View {
        Button { importingProfile = true } label: {
            actionLabel("导入翻译配置", symbol: "square.and.arrow.down")
        }
        .disabled(sync.hasPendingPreferences)
        .fileImporter(isPresented: $importingProfile, allowedContentTypes: [.json], onCompletion: importProfile)
        Button(action: prepareExport) {
            actionLabel("导出翻译配置", symbol: "square.and.arrow.up")
        }
        .fileExporter(isPresented: $exportingProfile, document: exportedProfile,
                      contentType: .json, defaultFilename: "ViewArc-AI", onCompletion: finishExport)
        if let profileStatus { Text(profileStatus).font(.footnote).foregroundStyle(.secondary) }
    }

    private func importProfile(_ result: Result<URL, any Error>) {
        let starting = AITranslationPreferences.load()
        Task {
            do {
                let url = try result.get()
                let imported = try await Task.detached(priority: .userInitiated) {
                    try AITranslationProfile.decode(AITranslationProfile.read(at: url))
                }.value
                guard !sync.hasPendingPreferences, AITranslationPreferences.load() == starting else {
                    profileStatus = "本机配置已变化，请重新导入。"
                    return
                }
                if try imported.save() { sync.preferencesDidChange() }
                profileDidImport()
                profileStatus = "已导入翻译配置。"
            } catch {
                if !AITranslationProfileDocument.wasCancelled(error) {
                    profileStatus = translationErrorMessage(error)
                }
            }
        }
    }

    private func prepareExport() {
        do {
            exportedProfile = AITranslationProfileDocument(data: try AITranslationProfile.encode(AITranslationPreferences.load()))
            exportingProfile = true
        } catch {
            profileStatus = translationErrorMessage(error)
        }
    }

    private func finishExport(_ result: Result<URL, any Error>) {
        exportedProfile = nil
        switch result {
        case .success: profileStatus = "已导出翻译配置。"
        case .failure(let error):
            if !AITranslationProfileDocument.wasCancelled(error) { profileStatus = "无法导出翻译配置。" }
        }
    }

    private func actionLabel(_ title: String, symbol: String) -> some View {
        Label {
            Text(title)
        } icon: {
            ArcSettingRowIcon(symbol: symbol, tint: ArcTheme.accent)
        }
    }

    private func confirm(_ action: Choice) {
        choice = action
        confirming = true
    }

    private var hasSyncIssue: Bool {
        switch sync.status {
        case .conflict, .error: true
        case .firstChoice, .ready: false
        }
    }

    @ViewBuilder private var statusText: some View {
        if hasSyncIssue {
            Label(sync.status.title, systemImage: "exclamationmark.triangle")
                .font(.footnote)
                .foregroundStyle(ArcTheme.warning)
        } else {
            Text(sync.status.title).font(.footnote).foregroundStyle(.secondary)
        }
    }

    private func displayName(_ destination: AITranslationSyncDestination) -> String {
        switch destination {
        case .files: AITranslationSyncDestination.filename
        case .webDAV(let address): address.absoluteString
        case .s3(let location): location.bucket + "/" + location.objectKey
        }
    }
}

private struct AITranslationS3Setup: View {
    @Environment(\.dismiss) private var dismiss
    @State private var sync = AITranslationProfileSync.shared
    @State private var provider: Provider = .s3
    @State private var endpoint = ""
    @State private var bucket = ""
    @State private var region = "us-east-1"
    @State private var objectKey = AITranslationSyncDestination.filename
    @State private var accessKeyID = ""
    @State private var secretAccessKey = ""
    @State private var sessionToken = ""
    @State private var issue: String?

    private enum Provider: CaseIterable, Identifiable {
        case s3, r2
        var id: Self { self }
        var title: String { self == .s3 ? "S3 兼容" : "Cloudflare R2" }
    }

    var body: some View {
        Form {
            destinationSection
            credentialSection
            if let issue {
                Text(issue).font(.footnote).foregroundStyle(ArcTheme.warning).listRowBackground(ArcTheme.surfaceCard)
            }
        }
        .scrollContentBackground(.hidden).background(ArcPalette.background)
        .navigationTitle("关联 S3 兼容存储")
        .navigationBarTitleDisplayMode(.inline)
        .scrollDismissesKeyboard(.interactively)
        .interactiveDismissDisabled(sync.busy)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("取消") { dismiss() }.disabled(sync.busy)
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("关联", action: connect)
                    .disabled(sync.busy || requiredFields.contains(where: { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }))
            }
        }
    }

    private var destinationSection: some View {
        Section {
            Picker("服务", selection: $provider) {
                ForEach(Provider.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            let example = provider == .r2 ? "https://<账户 ID>.r2.cloudflarestorage.com" : "https://s3.us-east-1.amazonaws.com"
            LabeledContent("端点") {
                TextField("HTTPS 端点", text: $endpoint, prompt: Text(example))
                    .autocorrectionDisabled().textInputAutocapitalization(.never).keyboardType(.URL)
            }
            LabeledContent("桶名") {
                TextField("桶名", text: $bucket).autocorrectionDisabled().textInputAutocapitalization(.never)
            }
            if provider == .s3 {
                LabeledContent("区域") {
                    TextField("区域", text: $region).autocorrectionDisabled().textInputAutocapitalization(.never)
                }
            }
            LabeledContent("对象键") {
                TextField("对象键", text: $objectKey).autocorrectionDisabled().textInputAutocapitalization(.never)
            }
        }
        .multilineTextAlignment(.trailing)
        .listRowBackground(ArcTheme.surfaceCard)
    }

    private var credentialSection: some View {
        Section("存储凭据") {
            LabeledContent("Access Key ID") {
                TextField("Access Key ID", text: $accessKeyID).autocorrectionDisabled().textInputAutocapitalization(.never)
            }
            LabeledContent("Secret Access Key") { SecureField("Secret Access Key", text: $secretAccessKey) }
            LabeledContent("Session Token") { SecureField("可选", text: $sessionToken) }
        }
        .multilineTextAlignment(.trailing)
        .listRowBackground(ArcTheme.surfaceCard)
    }

    private var requiredFields: [String] {
        [endpoint, bucket, objectKey, accessKeyID, secretAccessKey] + (provider == .s3 ? [region] : [])
    }

    private func connect() {
        issue = nil
        Task {
            do {
                guard try await sync.linkS3(endpoint: endpoint, bucket: bucket, region: provider == .r2 ? "auto" : region,
                                          objectKey: objectKey, accessKeyID: accessKeyID, secretAccessKey: secretAccessKey,
                                          sessionToken: sessionToken.isEmpty ? nil : sessionToken) else {
                    issue = "已有同步位置或正在同步。"
                    return
                }
                secretAccessKey = ""
                sessionToken = ""
                dismiss()
            } catch is CancellationError { return }
            catch {
                issue = (error as? AITranslationS3Failure)?.localizedDescription
                    ?? (error as? AITranslationSyncFailure)?.localizedDescription ?? AITranslationSyncFailure.network.localizedDescription
            }
        }
    }
}

private struct AITranslationWebDAVSetup: View {
    @Environment(\.dismiss) private var dismiss
    @State private var sync = AITranslationProfileSync.shared
    @State private var address = ""
    @State private var username = ""
    @State private var password = ""
    @State private var issue: String?

    var body: some View {
        Form {
            Section {
                LabeledContent("地址") {
                    TextField("HTTPS JSON 文件地址", text: $address, prompt: Text("https://example.org/dav/ViewArc-AI.json"))
                        .autocorrectionDisabled().textInputAutocapitalization(.never).keyboardType(.URL)
                }
                LabeledContent("用户名") {
                    TextField("用户名", text: $username).autocorrectionDisabled().textInputAutocapitalization(.never)
                }
                LabeledContent("密码") { SecureField("密码", text: $password) }
            } footer: {
                Text("匿名 WebDAV 可将用户名和密码留空。")
            }
            .multilineTextAlignment(.trailing)
            .listRowBackground(ArcTheme.surfaceCard)
            if let issue {
                Text(issue).font(.footnote).foregroundStyle(ArcTheme.warning).listRowBackground(ArcTheme.surfaceCard)
            }
        }
        .scrollContentBackground(.hidden).background(ArcPalette.background)
        .navigationTitle("关联 WebDAV")
        .navigationBarTitleDisplayMode(.inline)
        .scrollDismissesKeyboard(.interactively)
        .interactiveDismissDisabled(sync.busy)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("取消") { dismiss() }.disabled(sync.busy)
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("关联") {
                    issue = nil
                    Task {
                        do {
                            guard try await sync.linkWebDAV(address: address, username: username, password: password) else {
                                issue = "已有同步位置或正在同步。"
                                return
                            }
                            password = ""
                            dismiss()
                        } catch is CancellationError { return }
                        catch {
                            issue = (error as? AITranslationSyncFailure)?.localizedDescription
                                ?? AITranslationSyncFailure.network.localizedDescription
                        }
                    }
                }.disabled(address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || sync.busy)
            }
        }
    }
}

struct AITranslationSyncLifecycle: ViewModifier {
    @Environment(\.scenePhase) private var scenePhase
    @State private var sync = AITranslationProfileSync.shared
    @State private var pendingVersion: UInt64?

    func body(content: Content) -> some View {
        let enabled = scenePhase == .active && sync.shouldWatch
        content
            .task(id: enabled) {
                guard enabled else { return }
                while !Task.isCancelled {
                    await sync.synchronize(.reconcile)
                    do { try await Task.sleep(for: .seconds(45)) }
                    catch { return }
                }
            }
            .onChange(of: enabled) { _, value in if !value { pendingVersion = nil } }
            .onChange(of: sync.preferenceVersion) { _, version in
                if enabled { pendingVersion = version }
            }
            .task(id: pendingVersion) {
                guard enabled, let version = pendingVersion else { return }
                do { try await Task.sleep(for: .seconds(2)) }
                catch { return }
                await sync.synchronize(.reconcile)
                if pendingVersion == version { pendingVersion = nil }
            }
    }
}
