import Observation
import SwiftUI
import ViewArcPlaybackCore

struct AITranslationSettingsView: View {
    @State private var editor = AITranslationPreferencesEditor()
    @FocusState private var editingVoice: Bool
    @State private var editingTargetLanguage = false
    @State private var keyRevision = 0
    @State private var cacheSize: Int64?
    @State private var cacheIssue: String?
    @State private var confirmingClear = false
    @State private var clearing = false

    private let languageCodes = ["zh-CN", "zh-TW", "en", "ja", "ko", "fr", "de", "es", "ru"]

    private var targetLanguage: Binding<String> {
        Binding(
            get: { editor.preferences.targetLanguage },
            set: { value in
                if !languageCodes.contains(value) { editingTargetLanguage = true }
                editor.preferences.targetLanguage = value
            }
        )
    }

    var body: some View {
        Form {
            modeSection.listRowBackground(ArcTheme.surfaceCard)
            subtitleSection.listRowBackground(ArcTheme.surfaceCard)
            if editor.preferences.mode == .live {
                dubbingSection.listRowBackground(ArcTheme.surfaceCard)
            }
            Section {
                let slots = editor.preferences.slots
                ForEach(slots.contains(.textTranslation) ? slots : slots + [.textTranslation]) { slot in
                    NavigationLink {
                        AITranslationEndpointSettingsView(slot: slot) { keyRevision += 1 }
                    } label: {
                        AITranslationEndpointRow(slot: slot, endpoint: editor.preferences[slot], keyRevision: keyRevision)
                    }
                }
            } header: { Text("接口") } footer: {
                Text("翻译外挂字幕只使用翻译接口。只有在播放页确认后才发送字幕文本。")
            }
            .listRowBackground(ArcTheme.surfaceCard)
            .disabled(editingVoice || editingTargetLanguage || editor.saveIssue != nil)
            Section {
                NavigationLink {
                    AITranslationSyncSettingsView(profileDidImport: editor.reload)
                } label: {
                    Label {
                        Text("同步与备份")
                    } icon: {
                        ArcSettingRowIcon(symbol: "arrow.triangle.2.circlepath", tint: ArcTheme.accent)
                    }
                }
                .disabled(editingVoice || editingTargetLanguage || editor.saveIssue != nil)
            }
            .listRowBackground(ArcTheme.surfaceCard)
            cacheSection.listRowBackground(ArcTheme.surfaceCard)
        }
        .scrollContentBackground(.hidden).background(ArcPalette.background)
        .navigationTitle("AI 实时翻译")
        .scrollDismissesKeyboard(.interactively)
        .onSubmit {
            editingTargetLanguage = false
            editingVoice = false
        }
        .modifier(AITranslationPreferenceLifecycle(editor: editor, editing: editingVoice || editingTargetLanguage))
        .onDisappear {
            editingVoice = false
            editingTargetLanguage = false
        }
        .task { await refreshCacheSize() }
        .confirmationDialog("清理已译字幕？", isPresented: $confirmingClear, titleVisibility: .visible) {
            Button("清理", role: .destructive) { Task { await clearCache() } }
        }
    }

    private var modeSection: some View {
        Section("翻译模式") {
            Picker("模式", selection: $editor.preferences.mode) {
                ForEach(AITranslationPreferences.Mode.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            if editor.preferences.mode == .direct {
                Picker("协议", selection: $editor.preferences.directProtocol) {
                    ForEach(AITranslationPreferences.DirectProtocol.allCases) { Text($0.title).tag($0) }
                }
            }
        }
    }

    private var subtitleSection: some View {
        Section("字幕") {
            ArcLanguagePicker(title: "目标语言", language: targetLanguage, codes: languageCodes,
                              emptyLabel: "默认", customPlaceholder: "目标语言代码")
            if editingTargetLanguage {
                Button("应用目标语言") { editingTargetLanguage = false }
            }
            Toggle("默认显示双语", isOn: $editor.preferences.bilingual)
            Toggle("跳过静音", isOn: $editor.preferences.skipSilence)
            Toggle("发送影片词表", isOn: $editor.preferences.includeMediaVocabulary)
        }
    }

    private var dubbingSection: some View {
        Section("同传配音") {
            Toggle("默认开启配音", isOn: $editor.preferences.dubbing)
            ArcLabeledSlider("保留原声", value: $editor.preferences.originalAudioGain, in: 0...1) {
                $0.formatted(.percent.precision(.fractionLength(0)))
            }
            LabeledContent("声线") {
                TextField("声线名称", text: Binding(
                    get: { editor.preferences.liveVoiceName ?? "" },
                    set: { editor.preferences.liveVoiceName = $0.isEmpty ? nil : $0 }
                ), prompt: Text("沿用原声"))
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .multilineTextAlignment(.trailing)
                .focused($editingVoice)
                .submitLabel(.done)
            }
        }
    }

    private var cacheSection: some View {
        Section("字幕缓存") {
            if let cacheSize {
                let size = ByteCountFormatter.string(fromByteCount: cacheSize, countStyle: .file)
                LabeledContent("缓存大小", value: size)
            }
            Button("清理已译字幕", role: .destructive) { confirmingClear = true }.disabled(clearing)
            if let cacheIssue {
                Text(cacheIssue).font(.footnote).foregroundStyle(ArcTheme.warning)
            }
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

private struct AITranslationEndpointRow: View {
    let slot: AITranslationPreferences.Slot
    let endpoint: AITranslationPreferences.Endpoint
    let keyRevision: Int
    @State private var keyStatus: KeyStatus?

    private enum KeyStatus { case saved, missing, unavailable }

    private struct KeyLookup: Equatable {
        let url: URL?
        let revision: Int
    }

    var body: some View {
        let lookup = KeyLookup(url: try? endpoint.validatedAddress(allowWebSocket: slot == .liveGemini), revision: keyRevision)
        HStack(spacing: 10) {
            ArcSettingRowIcon(symbol: "network", tint: ArcTheme.accent)
            Text(slot.title).layoutPriority(1)
            Spacer(minLength: 4)
            VStack(alignment: .trailing, spacing: 2) {
                Text(endpoint.model).font(.subheadline).lineLimit(1)
                switch keyStatus {
                case .saved:
                    Image(systemName: "checkmark").accessibilityLabel("Key 已配置")
                case .missing:
                    Text("Key 未配置")
                case .unavailable:
                    Text("无法读取 Key")
                case nil:
                    Text("正在读取 Key")
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .task(id: lookup) {
            guard let url = lookup.url else {
                keyStatus = .missing
                return
            }
            keyStatus = nil
            do {
                let exists = try await AITranslationKeychain.shared.key(for: slot, at: url) != nil
                if !Task.isCancelled { keyStatus = exists ? .saved : .missing }
            } catch {
                if !Task.isCancelled { keyStatus = .unavailable }
            }
        }
    }
}

private struct AITranslationEndpointSettingsView: View {
    enum Field: Hashable { case address, model }

    let slot: AITranslationPreferences.Slot
    let keyDidChange: () -> Void

    @State private var editor = AITranslationPreferencesEditor()
    @FocusState private var focusedField: Field?
    @State private var connectionTask: Task<Void, Never>?
    @State private var connectionRequest: UUID?
    @State private var connectionStatus: ConnectionStatus?

    private enum ConnectionStatus {
        case success
        case failure(String)
    }

    var body: some View {
        Form {
            Section {
                AITranslationEndpointEditor(slot: slot, endpoint: Binding(
                    get: { editor.preferences[slot] }, set: { editor.preferences[slot] = $0 }
                ), focusedField: $focusedField, keyDidChange: {
                    resetConnectionTest()
                    keyDidChange()
                })
            }
            .listRowBackground(ArcTheme.surfaceCard)
            Section {
                NavigationLink {
                    AITranslationRequestEditor(slot: slot, options: editor.preferences.requestOptions(for: slot)) { options, original in
                        var updated = AITranslationPreferences.load()
                        guard updated.requestOptions(for: slot) == original else { throw AITranslationProfile.Failure.requestChanged }
                        try updated.setRequestOptions(options, for: slot)
                        if try updated.save() { editor.sync.preferencesDidChange() }
                        editor.preferences = updated
                    }
                } label: {
                    HStack(spacing: 10) {
                        ArcSettingRowIcon(symbol: "slider.horizontal.3", tint: ArcTheme.accent)
                        LabeledContent("请求参数", value: editor.preferences.requestOptions(for: slot).isEmpty ? "默认" : "自定义")
                    }
                }
                .disabled(focusedField != nil || editor.saveIssue != nil)
            }
            .listRowBackground(ArcTheme.surfaceCard)
            connectionSection.listRowBackground(ArcTheme.surfaceCard)
        }
        .scrollContentBackground(.hidden).background(ArcPalette.background)
        .navigationTitle(slot.title)
        .navigationBarTitleDisplayMode(.inline)
        .scrollDismissesKeyboard(.interactively)
        .onSubmit { focusedField = nil }
        .modifier(AITranslationPreferenceLifecycle(editor: editor, editing: focusedField != nil))
        .onChange(of: editor.preferences) { _, _ in resetConnectionTest() }
        .onDisappear {
            focusedField = nil
            resetConnectionTest()
        }
    }

    private var connectionSection: some View {
        let twoStage = slot == .speechRecognition
        return Section {
            HStack {
                let title = slot == .textTranslation ? "测试文字翻译" : (twoStage ? "测试转写与翻译连接" : "测试连接")
                Button(title, action: testConnection)
                    .disabled(connectionTask != nil || editor.saveIssue != nil ||
                              (slot != .textTranslation && !editor.preferences.slots.contains(slot)))
                Spacer()
                if connectionTask != nil {
                    ProgressView().accessibilityLabel("正在测试连接")
                }
            }
            switch connectionStatus {
            case .success:
                Label(twoStage ? "转写与翻译连接正常" : "连接正常", systemImage: "checkmark.circle.fill")
                    .font(.footnote)
                    .foregroundStyle(.green)
            case .failure(let message):
                Label(message, systemImage: "xmark.circle.fill")
                    .font(.footnote)
                    .foregroundStyle(ArcTheme.error)
            case nil:
                EmptyView()
            }
        }
    }

    private func testConnection() {
        guard connectionTask == nil else { return }
        focusedField = nil
        let unchanged = editor.preferences
        let request = UUID()
        connectionRequest = request
        connectionStatus = nil
        connectionTask = Task {
            defer {
                if connectionRequest == request {
                    connectionTask = nil
                    connectionRequest = nil
                }
            }
            do {
                if slot == .textTranslation {
                    let translator = try await unchanged.subtitleTranslator()
                    _ = try await translator.translate("连接", targetLanguage: "en", context: [], vocabulary: [])
                } else {
                    try await unchanged.testConnection()
                }
                try Task.checkCancellation()
                connectionStatus = .success
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                connectionStatus = .failure(translationErrorMessage(error))
            }
        }
    }

    private func resetConnectionTest() {
        connectionRequest = nil
        connectionTask?.cancel()
        connectionTask = nil
        connectionStatus = nil
    }
}

@MainActor @Observable
private final class AITranslationPreferencesEditor {
    let sync = AITranslationProfileSync.shared
    var preferences = AITranslationPreferences.load()
    private(set) var saveIssue: String?
    private let id = UUID()
    private var visible = false
    private var editing = false

    func appear(editing: Bool) {
        visible = true
        self.editing = editing
        if saveIssue == nil, !editing { preferences = AITranslationPreferences.load() }
        updatePendingState()
    }

    func disappear() {
        if editing { persist() }
        visible = false
        editing = false
        updatePendingState()
    }

    func editingDidChange(_ editing: Bool) {
        self.editing = editing
        guard visible else { return }
        if editing { updatePendingState() }
        else { persist() }
    }

    func reload() {
        preferences = AITranslationPreferences.load()
        saveIssue = nil
        updatePendingState()
    }

    func persistIfVisible() {
        if visible { persist() }
    }

    private func persist() {
        do {
            if try preferences.save() { sync.preferencesDidChange() }
            saveIssue = nil
        } catch {
            saveIssue = "配置未保存。\(translationErrorMessage(error))"
        }
        updatePendingState()
    }

    private func updatePendingState() {
        sync.setPendingPreferences(visible && (editing || saveIssue != nil), editor: id)
    }
}

@MainActor
private struct AITranslationPreferenceLifecycle: ViewModifier {
    @Environment(\.scenePhase) private var scenePhase
    let editor: AITranslationPreferencesEditor
    let editing: Bool

    func body(content: Content) -> some View {
        content
            .onAppear { editor.appear(editing: editing) }
            .onChange(of: editing) { _, editing in editor.editingDidChange(editing) }
            .onChange(of: editor.preferences) { _, _ in
                if !editing { editor.persistIfVisible() }
            }
            .onChange(of: editor.sync.appliedVersion) { _, _ in editor.reload() }
            .onChange(of: scenePhase) { _, phase in
                if phase != .active { editor.persistIfVisible() }
            }
            .onDisappear { editor.disappear() }
            .safeAreaInset(edge: .bottom) {
                if let saveIssue = editor.saveIssue, !editing {
                    VStack(alignment: .leading, spacing: 4) {
                        Label(saveIssue, systemImage: "exclamationmark.triangle")
                            .font(.footnote)
                            .foregroundStyle(ArcTheme.warning)
                        Button("撤销修改", action: editor.reload)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding()
                    .background(.regularMaterial)
                }
            }
    }
}

private struct AITranslationEndpointEditor: View {
    let slot: AITranslationPreferences.Slot
    @Binding var endpoint: AITranslationPreferences.Endpoint
    let focusedField: FocusState<AITranslationEndpointSettingsView.Field?>.Binding
    let keyDidChange: () -> Void
    @State private var keyDraft = ""
    @State private var saved = false
    @State private var writing = false
    @State private var issue: String?

    private var credentialURL: URL? { try? endpoint.validatedAddress(allowWebSocket: slot == .liveGemini) }
    private var credentialOrigin: String? { credentialURL.map(AITranslationKeychain.origin(for:)) }

    var body: some View {
        LabeledContent("接口地址") {
            TextField("HTTPS 地址", text: $endpoint.address)
                .keyboardType(.URL).autocorrectionDisabled().textInputAutocapitalization(.never)
                .multilineTextAlignment(.trailing)
                .focused(focusedField, equals: .address).submitLabel(.done)
        }
        LabeledContent("模型") {
            TextField("模型名称", text: $endpoint.model)
                .autocorrectionDisabled().textInputAutocapitalization(.never)
                .multilineTextAlignment(.trailing)
                .focused(focusedField, equals: .model).submitLabel(.done)
        }
        LabeledContent("API Key") {
            SecureField(saved ? "已保存" : "未配置", text: $keyDraft)
                .autocorrectionDisabled().textInputAutocapitalization(.never)
                .multilineTextAlignment(.trailing)
                .disabled(credentialURL == nil)
        }
        .onChange(of: credentialOrigin) { _, _ in
            keyDraft = ""
            saved = false
            issue = nil
        }
        .task(id: credentialOrigin) { await refreshKey() }
        if !keyDraft.isEmpty {
            Button("保存 Key") { Task { await writeKey() } }.disabled(writing)
        } else if saved {
            Button("移除 Key", role: .destructive) { Task { await writeKey() } }.disabled(writing)
        }
        if let issue { Text(issue).font(.footnote).foregroundStyle(ArcTheme.warning) }
    }

    private func refreshKey() async {
        guard let url = credentialURL else { return }
        let origin = AITranslationKeychain.origin(for: url)
        do {
            let exists = try await AITranslationKeychain.shared.key(for: slot, at: url) != nil
            if !Task.isCancelled, credentialOrigin == origin { saved = exists }
        } catch {
            if !Task.isCancelled, credentialOrigin == origin { issue = translationErrorMessage(error) }
        }
    }

    private func writeKey() async {
        guard !writing, let url = credentialURL else { return }
        writing = true
        defer { writing = false }
        let origin = AITranslationKeychain.origin(for: url)
        let value = keyDraft
        do {
            if value.isEmpty { try await AITranslationKeychain.shared.remove(for: slot, at: url) }
            else { try await AITranslationKeychain.shared.store(value, for: slot, at: url) }
            keyDidChange()
            if credentialOrigin == origin {
                saved = !value.isEmpty
                if keyDraft == value { keyDraft = "" }
                issue = nil
            }
        } catch {
            if credentialOrigin == origin { issue = translationErrorMessage(error) }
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
