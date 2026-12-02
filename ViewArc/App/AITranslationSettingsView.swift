import SwiftUI
import UniformTypeIdentifiers
import ViewArcPlaybackCore

struct AITranslationSettingsView: View {
    @State private var preferences = AITranslationPreferences.load()
    @State private var connectionTask: Task<Void, Never>?
    @State private var connectionStatus: String?
    @State private var cacheSize: Int64?
    @State private var cacheIssue: String?
    @State private var confirmingClear = false
    @State private var clearing = false
    @State private var importingProfile = false
    @State private var exportingProfile = false
    @State private var exportedProfile: AITranslationProfileDocument?
    @State private var profileStatus: String?

    var body: some View {
        Form {
            Section {
                Picker("模式", selection: $preferences.mode) {
                    ForEach(AITranslationPreferences.Mode.allCases) { Text($0.title).tag($0) }
                }
                if preferences.mode == .direct {
                    Picker("协议", selection: $preferences.directProtocol) {
                        ForEach(AITranslationPreferences.DirectProtocol.allCases) { Text($0.title).tag($0) }
                    }
                }
            }
            ForEach(preferences.slots) { endpointSection(for: $0) }
            Section("字幕") {
                TextField("目标语言", text: $preferences.targetLanguage, prompt: Text("zh-CN"))
                    .autocorrectionDisabled().textInputAutocapitalization(.never)
                Toggle("默认显示双语", isOn: $preferences.bilingual)
                Toggle("跳过静音", isOn: $preferences.skipSilence)
                Toggle("发送影片词表", isOn: $preferences.includeMediaVocabulary)
            }
            if preferences.mode == .live {
                Section("同传配音") {
                    Toggle("默认开启配音", isOn: $preferences.dubbing)
                    ArcLabeledSlider("保留原声", value: $preferences.originalAudioGain, in: 0...1) {
                        $0.formatted(.percent.precision(.fractionLength(0)))
                    }
                    LabeledContent("声线") {
                        TextField("声线名称", text: Binding(
                            get: { preferences.liveVoiceName ?? "" }, set: { preferences.liveVoiceName = $0.isEmpty ? nil : $0 }
                        ), prompt: Text("沿用原声"))
                            .autocorrectionDisabled().textInputAutocapitalization(.never)
                            .multilineTextAlignment(.trailing)
                    }
                }
            }
            Section("接口连接") {
                Button("测试连接", action: testConnection).disabled(connectionTask != nil)
                if connectionTask != nil { ProgressView().accessibilityLabel("正在测试连接") }
                if let connectionStatus { Text(connectionStatus).font(.footnote).foregroundStyle(.secondary) }
            }
            Section("字幕缓存") {
                if let cacheSize {
                    LabeledContent("缓存大小", value: ByteCountFormatter.string(fromByteCount: cacheSize, countStyle: .file))
                }
                Button("清理已译字幕", role: .destructive) { confirmingClear = true }.disabled(clearing)
                if let cacheIssue { Text(cacheIssue).font(.footnote).foregroundStyle(ArcTheme.warning) }
            }
            profileSection
            AITranslationSyncSettingsView(preferences: $preferences)
        }
        .navigationTitle("AI 实时翻译")
        .task { await refreshCacheSize() }
        .onChange(of: preferences) { _, saved in
            saved.save()
            AITranslationProfileSync.shared.preferencesDidChange()
            connectionTask?.cancel()
            connectionTask = nil
            connectionStatus = nil
        }
        .onDisappear { connectionTask?.cancel(); connectionTask = nil }
        .confirmationDialog("清理已译字幕？", isPresented: $confirmingClear, titleVisibility: .visible) {
            Button("清理", role: .destructive) { Task { await clearCache() } }
        }
    }

    private func endpointSection(for slot: AITranslationPreferences.Slot) -> some View {
        Section(slot.title) {
            AITranslationEndpointEditor(slot: slot, endpoint: Binding(
                get: { preferences[slot] }, set: { preferences[slot] = $0 }
            ))
            NavigationLink {
                AITranslationRequestEditor(slot: slot, options: preferences.requestOptions(for: slot)) { options in
                    try preferences.setRequestOptions(options, for: slot)
                }
            } label: {
                LabeledContent("请求参数", value: preferences.requestOptions(for: slot).isEmpty ? "默认" : "自定义")
            }
        }
    }

    private var profileSection: some View {
        Section("JSON 配置") {
            Button("导入翻译配置", systemImage: "square.and.arrow.down") { importingProfile = true }
                .fileImporter(isPresented: $importingProfile, allowedContentTypes: [.json], onCompletion: importProfile)
            Button("导出翻译配置", systemImage: "square.and.arrow.up") { prepareExport() }
                .fileExporter(isPresented: $exportingProfile, document: exportedProfile,
                              contentType: .json, defaultFilename: "ViewArc-AI", onCompletion: finishExport)
            if let profileStatus { Text(profileStatus).font(.footnote).foregroundStyle(.secondary) }
        }
    }

    private func importProfile(_ result: Result<URL, any Error>) {
        Task {
            do {
                let url = try result.get()
                let imported = try await Task.detached(priority: .userInitiated) {
                    try AITranslationProfile.decode(AITranslationProfile.read(at: url))
                }.value
                preferences = imported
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
            exportedProfile = AITranslationProfileDocument(data: try AITranslationProfile.encode(preferences))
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

    private func testConnection() {
        guard connectionTask == nil else { return }
        let unchanged = preferences
        connectionStatus = nil
        connectionTask = Task {
            do {
                try await unchanged.testConnection()
                try Task.checkCancellation()
                connectionStatus = "接口连接正常。"
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                connectionStatus = translationErrorMessage(error)
            }
            connectionTask = nil
        }
    }

    private func refreshCacheSize() async {
        do { cacheSize = try await AITranslationStorage.store.cacheSize() }
        catch { cacheIssue = "无法读取字幕缓存。" }
    }

    private func clearCache() async {
        guard !clearing else { return }
        clearing = true
        cacheIssue = nil
        defer { clearing = false }
        do {
            try await AITranslationStorage.store.clear()
            await refreshCacheSize()
        } catch { cacheIssue = "无法清理字幕缓存。" }
    }
}

private struct AITranslationEndpointEditor: View {
    let slot: AITranslationPreferences.Slot
    @Binding var endpoint: AITranslationPreferences.Endpoint
    @State private var keyDraft = ""
    @State private var saved = false
    @State private var writing = false
    @State private var issue: String?

    var body: some View {
        LabeledContent("接口地址") {
            TextField("HTTPS 地址", text: $endpoint.address)
                .keyboardType(.URL).autocorrectionDisabled().textInputAutocapitalization(.never)
                .multilineTextAlignment(.trailing)
        }
        LabeledContent("模型") {
            TextField("模型名称", text: $endpoint.model)
                .autocorrectionDisabled().textInputAutocapitalization(.never)
                .multilineTextAlignment(.trailing)
        }
        LabeledContent("API Key") {
            SecureField(saved ? "已保存" : "未配置", text: $keyDraft)
                .autocorrectionDisabled().textInputAutocapitalization(.never)
                .multilineTextAlignment(.trailing)
        }
        .task(id: endpoint.address) { await refreshKey() }
        if !keyDraft.isEmpty {
            Button("保存 Key") { Task { await writeKey() } }.disabled(writing)
        } else if saved {
            Button("移除 Key", role: .destructive) { Task { await writeKey() } }.disabled(writing)
        }
        if let issue { Text(issue).font(.footnote).foregroundStyle(ArcTheme.warning) }
    }

    private func checkedAddress(_ draft: AITranslationPreferences.Endpoint) throws -> URL {
        try draft.validatedAddress(allowWebSocket: slot == .liveGemini)
    }

    private func refreshKey() async {
        let input = endpoint.address
        saved = false
        issue = nil
        guard let url = try? checkedAddress(endpoint) else { return }
        do {
            let exists = try await AITranslationKeychain.shared.key(for: slot, at: url) != nil
            if !Task.isCancelled, endpoint.address == input { saved = exists }
        } catch {
            if !Task.isCancelled, endpoint.address == input { issue = translationErrorMessage(error) }
        }
    }

    private func writeKey() async {
        guard !writing else { return }
        writing = true
        defer { writing = false }
        let input = endpoint.address
        let value = keyDraft
        do {
            let url = try checkedAddress(endpoint)
            if value.isEmpty { try await AITranslationKeychain.shared.remove(for: slot, at: url) }
            else { try await AITranslationKeychain.shared.store(value, for: slot, at: url) }
            if endpoint.address == input {
                saved = !value.isEmpty
                if keyDraft == value { keyDraft = "" }
                issue = nil
            }
        } catch {
            if endpoint.address == input { issue = translationErrorMessage(error) }
        }
    }
}

func translationErrorMessage(_ error: any Error) -> String {
    if let error = error as? AITranslationConfigurationError { return error.errorDescription ?? "翻译配置无效。" }
    if let error = error as? LiveTranslationError { return error.errorDescription ?? "翻译接口请求失败。" }
    if let error = error as? AITranslationProfile.Failure { return error.localizedDescription }
    if let error = error as? TranslationRequestOptions.InvalidField { return error.localizedDescription }
    return "翻译暂不可用。"
}
