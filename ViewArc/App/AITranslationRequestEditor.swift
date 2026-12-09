import Foundation
import SwiftUI
import UniformTypeIdentifiers
import ViewArcPlaybackCore

struct AITranslationProfileDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.json] }
    let data: Data

    init(data: Data) { self.data = data }

    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else { throw AITranslationProfile.Failure.inaccessibleFile }
        guard data.count <= AITranslationProfile.maximumBytes else { throw AITranslationProfile.Failure.tooLarge }
        self.data = data
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper { .init(regularFileWithContents: data) }

    static func wasCancelled(_ error: any Error) -> Bool {
        (error as? CocoaError)?.code == .userCancelled || error is CancellationError
    }
}

struct AITranslationRequestEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State private var draft: String
    @State private var originalOptions: TranslationRequestOptions
    @State private var showingImporter = false
    @State private var issue: String?
    let slot: AITranslationPreferences.Slot
    let apply: (TranslationRequestOptions, TranslationRequestOptions) throws -> Void

    init(slot: AITranslationPreferences.Slot, options: TranslationRequestOptions,
         apply: @escaping (TranslationRequestOptions, TranslationRequestOptions) throws -> Void) {
        self.slot = slot
        self.apply = apply
        _originalOptions = State(initialValue: options)
        let data = (try? AITranslationProfile.encodeRequest(options)) ?? Data("{}".utf8)
        _draft = State(initialValue: String(decoding: data, as: UTF8.self))
    }

    var body: some View {
        Form {
            Section("JSON") {
                TextEditor(text: $draft)
                    .keyboardType(.asciiCapable)
                    .font(.system(.body, design: .monospaced))
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .frame(minHeight: 200)
                    .scrollContentBackground(.hidden)
                    .accessibilityLabel("请求参数 JSON")
                if let issue {
                    Label(issue, systemImage: "exclamationmark.triangle")
                        .font(.footnote)
                        .foregroundStyle(ArcTheme.warning)
                }
            }
            .listRowBackground(ArcTheme.surfaceCard)
            Section {
                Button { showingImporter = true } label: {
                    Label {
                        Text("导入请求 JSON")
                    } icon: {
                        ArcSettingRowIcon(symbol: "square.and.arrow.down", tint: ArcTheme.accent)
                    }
                }
                Button("填入示例") { replaceDraft(with: example) }
                Button("恢复默认参数") { replaceDraft(with: "{}") }
            } footer: {
                Text(fieldGuide)
            }
            .listRowBackground(ArcTheme.surfaceCard)
        }
        .scrollContentBackground(.hidden).background(ArcPalette.background)
        .navigationTitle("请求参数")
        .navigationBarTitleDisplayMode(.inline)
        .scrollDismissesKeyboard(.interactively)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) { Button("应用", action: save) }
        }
        .onChange(of: draft) { _, _ in issue = nil }
        .fileImporter(isPresented: $showingImporter, allowedContentTypes: [.json], onCompletion: importRequest)
    }

    private func replaceDraft(with value: String) {
        draft = value
        issue = nil
    }

    private func save() {
        do {
            let options = try AITranslationProfile.decodeRequest(Data(draft.utf8), for: slot)
            try apply(options, originalOptions)
            dismiss()
        } catch {
            issue = translationErrorMessage(error)
        }
    }

    private func importRequest(_ result: Result<URL, any Error>) {
        Task {
            do {
                let url = try result.get()
                let slot = slot
                let text = try await Task.detached(priority: .userInitiated) {
                    let data = try AITranslationProfile.read(at: url)
                    let options = try AITranslationProfile.decodeRequest(data, for: slot)
                    return String(decoding: try AITranslationProfile.encodeRequest(options), as: UTF8.self)
                }.value
                replaceDraft(with: text)
            } catch {
                if !AITranslationProfileDocument.wasCancelled(error) { issue = translationErrorMessage(error) }
            }
        }
    }

    private var fieldGuide: String {
        switch slot {
        case .directGemini:
            "generationConfig 可设 temperature、topP、topK、seed、maxOutputTokens 和 thinkingConfig。thinkingConfig 可填写 thinkingLevel 或 thinkingBudget，填 null 会省略该字段。"
        case .directOpenAI, .textTranslation:
            "可设 temperature、top_p、max_completion_tokens、presence_penalty 和 frequency_penalty。支持推理的模型也可设 reasoning_effort，例如 low、medium 或 high。"
        case .speechRecognition:
            "可设 temperature 和 ISO 639-1 源语言代码 language。"
        case .liveGemini:
            "可设 generationConfig.translationConfig.echoTargetLanguage，决定是否复述已是目标语言的语音。"
        }
    }

    private var example: String {
        switch slot {
        case .directGemini:
            """
            {
              "generationConfig": {
                "thinkingConfig": { "thinkingLevel": "LOW" },
                "maxOutputTokens": 2048
              }
            }
            """
        case .directOpenAI:
            """
            {
              "temperature": 0.3
            }
            """
        case .speechRecognition:
            """
            {
              "language": "en",
              "temperature": 0
            }
            """
        case .textTranslation:
            """
            {
              "max_completion_tokens": 2048
            }
            """
        case .liveGemini:
            """
            {
              "generationConfig": {
                "translationConfig": { "echoTargetLanguage": false }
              }
            }
            """
        }
    }
}
