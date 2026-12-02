import SwiftUI
import UniformTypeIdentifiers

struct AITranslationSyncSettingsView: View {
    @Binding var preferences: AITranslationPreferences
    @State private var sync = AITranslationProfileSync.shared
    @State private var choosingFolder = false
    @State private var showingWebDAV = false
    @State private var confirming = false
    @State private var choice: Choice?
    @State private var folderIssue: String?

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

    var body: some View {
        Section("配置同步") {
            if let destination = sync.destination {
                LabeledContent("同步位置", value: displayName(destination))
                if sync.hasSharedVersion {
                    Toggle("前台自动同步", isOn: Binding(get: { sync.isAutomatic }, set: sync.setAutomatic))
                    Button("立即同步") { Task { await sync.synchronize(.reconcile) } }
                }
                Menu {
                    Button(Choice.upload.title) { confirm(.upload) }
                    Button(Choice.download.title) { confirm(.download) }
                    Button(Choice.unlink.title, role: .destructive) { confirm(.unlink) }
                } label: {
                    Text(sync.hasSharedVersion ? "管理同步" : "选择首次同步方向")
                }
                Text(sync.status.title).font(.footnote).foregroundStyle(.secondary)
            } else {
                Button("关联 iCloud Drive 文件夹", systemImage: "icloud") {
                    folderIssue = nil
                    choosingFolder = true
                }
                Button("关联 WebDAV", systemImage: "server.rack") {
                    folderIssue = nil
                    showingWebDAV = true
                }
                if case .error = sync.status {
                    Text(sync.status.title).font(.footnote).foregroundStyle(ArcTheme.warning)
                }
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
        .sheet(isPresented: $showingWebDAV) { NavigationStack { AITranslationWebDAVSetup() } }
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
        .onChange(of: sync.appliedVersion) { _, _ in preferences = AITranslationPreferences.load() }
    }

    private func confirm(_ action: Choice) {
        choice = action
        confirming = true
    }

    private func displayName(_ destination: AITranslationSyncDestination) -> String {
        switch destination {
        case .files: AITranslationSyncDestination.filename
        case .webDAV(let address): address.host() ?? "WebDAV"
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
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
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
