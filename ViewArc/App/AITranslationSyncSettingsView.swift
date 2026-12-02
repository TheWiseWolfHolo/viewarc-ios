import SwiftUI
import UniformTypeIdentifiers

struct AITranslationSyncSettingsView: View {
    @State private var sync = AITranslationProfileSync.shared
    @State private var choosingFolder = false
    @State private var setup: Setup?
    @State private var confirming = false
    @State private var choice: Choice?
    @State private var folderIssue: String?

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
        Section("配置同步") {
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
                Button("关联 iCloud Drive 文件夹", systemImage: "icloud") {
                    folderIssue = nil
                    choosingFolder = true
                }
                Button("关联 WebDAV", systemImage: "server.rack") {
                    folderIssue = nil
                    setup = .webDAV
                }
                Button("关联 S3 兼容存储", systemImage: "externaldrive.connected.to.line.below") {
                    folderIssue = nil
                    setup = .s3
                }
                if case .error = sync.status { statusText }
                if let folderIssue { Text(folderIssue).font(.footnote).foregroundStyle(ArcTheme.warning) }
            }
            if sync.busy { ProgressView().accessibilityLabel("正在同步配置") }
        }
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

    private enum Provider: CaseIterable, Identifiable {
        case s3, r2
        var id: Self { self }
        var title: String { self == .s3 ? "S3 兼容" : "Cloudflare R2" }
    }

    var body: some View {
        Form {
            destinationSection
            credentialSection
            if case .error = sync.status {
                Text(sync.status.title).font(.footnote).foregroundStyle(ArcTheme.warning)
            }
        }
        .navigationTitle("关联 S3 兼容存储")
        .interactiveDismissDisabled(sync.busy)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("取消") { dismiss() }.disabled(sync.busy)
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("关联", action: connect)
                    .disabled(sync.busy || endpoint.isEmpty || bucket.isEmpty || accessKeyID.isEmpty || secretAccessKey.isEmpty)
            }
        }
    }

    private var destinationSection: some View {
        Section {
            Picker("服务", selection: $provider) {
                ForEach(Provider.allCases) { Text($0.title).tag($0) }
            }
            let example = provider == .r2 ? "https://<账户 ID>.r2.cloudflarestorage.com" : "https://s3.us-east-1.amazonaws.com"
            TextField("HTTPS 端点", text: $endpoint, prompt: Text(example))
                .autocorrectionDisabled().textInputAutocapitalization(.never).keyboardType(.URL)
            TextField("桶名", text: $bucket)
                .autocorrectionDisabled().textInputAutocapitalization(.never)
            if provider == .s3 {
                TextField("区域", text: $region)
                    .autocorrectionDisabled().textInputAutocapitalization(.never)
            }
            TextField("对象键", text: $objectKey)
                .autocorrectionDisabled().textInputAutocapitalization(.never)
        }
    }

    private var credentialSection: some View {
        Section("存储凭据") {
            TextField("Access Key ID", text: $accessKeyID)
                .autocorrectionDisabled().textInputAutocapitalization(.never)
            SecureField("Secret Access Key", text: $secretAccessKey)
            SecureField("Session Token（可选）", text: $sessionToken)
        }
    }

    private func connect() {
        Task {
            if await sync.linkS3(endpoint: endpoint, bucket: bucket, region: provider == .r2 ? "auto" : region,
                                 objectKey: objectKey, accessKeyID: accessKeyID, secretAccessKey: secretAccessKey,
                                 sessionToken: sessionToken.isEmpty ? nil : sessionToken) {
                secretAccessKey = ""
                sessionToken = ""
                dismiss()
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

    var body: some View {
        Form {
            Section {
                TextField("HTTPS JSON 文件地址", text: $address, prompt: Text("https://example.org/dav/ViewArc-AI.json"))
                    .autocorrectionDisabled().textInputAutocapitalization(.never).keyboardType(.URL)
                TextField("用户名", text: $username)
                    .autocorrectionDisabled().textInputAutocapitalization(.never)
                SecureField("密码", text: $password)
            } footer: {
                Text("匿名 WebDAV 可将用户名和密码留空。")
            }
            if case .error = sync.status {
                Text(sync.status.title).font(.footnote).foregroundStyle(ArcTheme.warning)
            }
        }
        .navigationTitle("关联 WebDAV")
        .interactiveDismissDisabled(sync.busy)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("取消") { dismiss() }.disabled(sync.busy)
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("关联") {
                    Task {
                        if await sync.linkWebDAV(address: address, username: username, password: password) {
                            password = ""
                            dismiss()
                        }
                    }
                }.disabled(address.isEmpty || sync.busy)
            }
        }
    }
}

struct AITranslationSyncLifecycle: ViewModifier {
    @Environment(\.scenePhase) private var scenePhase
    @State private var sync = AITranslationProfileSync.shared

    private struct LocalChange: Equatable {
        let enabled: Bool
        let version: UInt64
    }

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
            .task(id: LocalChange(enabled: enabled, version: sync.preferenceVersion)) {
                guard enabled, sync.preferenceVersion > 0 else { return }
                do { try await Task.sleep(for: .seconds(2)) }
                catch { return }
                await sync.synchronize(.reconcile)
            }
    }
}
