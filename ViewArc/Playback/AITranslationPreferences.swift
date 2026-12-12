import Foundation
import ViewArcPlaybackCore

struct AITranslationPreferences: Codable, Equatable, Sendable {
    enum Mode: String, CaseIterable, Codable, Identifiable, Sendable {
        case direct, twoStage, live
        var id: Self { self }
        var title: String {
            switch self {
            case .direct: "一步直译"
            case .twoStage: "ASR + 翻译"
            case .live: "Gemini Live 同传"
            }
        }
        var lookahead: Double { self == .live ? 3 : 12 }
    }

    enum DirectProtocol: String, CaseIterable, Codable, Identifiable, Sendable {
        case gemini, openAI
        var id: Self { self }
        var title: String { self == .gemini ? "Gemini" : "OpenAI 兼容" }
    }

    enum Slot: String, CaseIterable, Identifiable, Sendable {
        case directGemini, directOpenAI, speechRecognition, textTranslation, liveGemini
        var id: Self { self }
        var title: String {
            switch self {
            case .directGemini, .directOpenAI: "直译接口"
            case .speechRecognition: "转写接口"
            case .textTranslation: "翻译接口"
            case .liveGemini: "Gemini Live 接口"
            }
        }

        var requestScope: TranslationRequestScope {
            switch self {
            case .directGemini: .directGemini
            case .directOpenAI: .directOpenAI
            case .speechRecognition: .speechRecognition
            case .textTranslation: .textTranslation
            case .liveGemini: .liveGemini
            }
        }
    }

    struct Endpoint: Codable, Equatable, Sendable {
        var address: String
        var model: String

        func validatedAddress(allowWebSocket: Bool = false) throws -> URL {
            let value = address.trimmingCharacters(in: .whitespacesAndNewlines)
            guard value.utf8.count <= 2_048, var url = URLComponents(string: value), let scheme = url.scheme?.lowercased(),
                  scheme == "https" || (allowWebSocket && scheme == "wss"), let host = url.host, !host.isEmpty,
                  url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
                  url.port.map({ (1...65_535).contains($0) }) ?? true else {
                throw AITranslationConfigurationError.invalidAddress
            }
            url.scheme = "https"
            url.host = host.lowercased()
            if url.port == 443 { url.port = nil }
            guard let resolved = url.url else { throw AITranslationConfigurationError.invalidAddress }
            return resolved
        }
    }

    private static let persistenceKey = "viewarc.ai-translation.v1"
    private static let geminiAddress = "https://generativelanguage.googleapis.com"
    private static let openAIAddress = "https://api.openai.com"

    var mode: Mode = .direct
    var directProtocol: DirectProtocol = .gemini
    var geminiDirect = Endpoint(address: AITranslationPreferences.geminiAddress, model: "gemini-4-hydrogen")
    var openAIDirect = Endpoint(address: AITranslationPreferences.openAIAddress, model: "gpt-audio-1.5")
    var speechRecognition = Endpoint(address: AITranslationPreferences.openAIAddress, model: "gpt-transcribe")
    var textTranslation = Endpoint(address: AITranslationPreferences.openAIAddress, model: "gpt-4.1-mini")
    var geminiLive = Endpoint(address: AITranslationPreferences.geminiAddress, model: "gemini-4-live-translate")
    var targetLanguage = "zh-CN"
    var bilingual = false
    var skipSilence = true
    var includeMediaVocabulary = false
    var dubbing = false
    var liveVoiceName: String?
    var originalAudioGain = 0.2
    var requestOptions: [String: TranslationRequestOptions]?

    enum CodingKeys: String, CodingKey {
        case mode, directProtocol, geminiDirect, openAIDirect, speechRecognition, textTranslation, geminiLive
        case targetLanguage, bilingual, skipSilence, includeMediaVocabulary, dubbing, liveVoiceName, originalAudioGain
        case requestOptions
    }

    var slots: [Slot] {
        switch mode {
        case .direct: [directProtocol == .gemini ? .directGemini : .directOpenAI]
        case .twoStage: [.speechRecognition, .textTranslation]
        case .live: [.liveGemini]
        }
    }

    subscript(slot: Slot) -> Endpoint {
        get {
            switch slot {
            case .directGemini: geminiDirect
            case .directOpenAI: openAIDirect
            case .speechRecognition: speechRecognition
            case .textTranslation: textTranslation
            case .liveGemini: geminiLive
            }
        }
        set {
            switch slot {
            case .directGemini: geminiDirect = newValue
            case .directOpenAI: openAIDirect = newValue
            case .speechRecognition: speechRecognition = newValue
            case .textTranslation: textTranslation = newValue
            case .liveGemini: geminiLive = newValue
            }
        }
    }

    static func load() -> Self {
        guard let data = UserDefaults.standard.data(forKey: persistenceKey),
              let stored = try? JSONDecoder().decode(Self.self, from: data) else { return Self() }
        return stored
    }

    func save() throws -> Bool {
        let previous = Self.load()
        guard self != previous else { return false }
        let validated = try AITranslationProfile.validated(self)
        guard validated != previous else { return false }
        let data = try JSONEncoder().encode(validated)
        UserDefaults.standard.set(data, forKey: Self.persistenceKey)
        return true
    }

    func requestOptions(for slot: Slot) -> TranslationRequestOptions {
        requestOptions?[slot.rawValue] ?? .defaultOptions
    }

    mutating func setRequestOptions(_ options: TranslationRequestOptions, for slot: Slot) throws {
        var overrides = requestOptions ?? [:]
        let safe = try options.validated(for: slot.requestScope)
        overrides[slot.rawValue] = safe.isEmpty ? nil : safe
        requestOptions = overrides.isEmpty ? nil : overrides
    }

    func languageCode() throws -> String {
        let value = targetLanguage.trimmingCharacters(in: .whitespacesAndNewlines)
        let segments = value.split(separator: "-", omittingEmptySubsequences: false)
        guard value.utf8.count <= 35, let first = segments.first, (2...8).contains(first.count),
              first.utf8.allSatisfy(Self.isASCIILetter),
              segments.dropFirst().allSatisfy({ (1...8).contains($0.count) && $0.utf8.allSatisfy { Self.isASCIILetter($0) || (48...57).contains($0) } })
        else { throw AITranslationConfigurationError.invalidLanguage }
        return value
    }

    private static func isASCIILetter(_ byte: UInt8) -> Bool { (65...90).contains(byte) || (97...122).contains(byte) }

    func makeEngine(vocabulary: [String] = []) async throws -> AITranslationEngine {
        switch mode {
        case .direct:
            let slot: Slot = directProtocol == .gemini ? .directGemini : .directOpenAI
            let endpoint = try await resolved(slot)
            let provider = DirectAudioTranslationProvider(endpoint: endpoint, protocolKind: directProtocol == .gemini ? .gemini : .openAI,
                                                          options: requestOptions(for: slot))
            return .rest(provider)
        case .twoStage:
            let asr = try await resolved(.speechRecognition)
            let translator = try await resolved(.textTranslation)
            let provider = TwoStageTranslationProvider(asr: asr, translator: translator,
                                                       asrOptions: requestOptions(for: .speechRecognition),
                                                       translationOptions: requestOptions(for: .textTranslation))
            return .rest(provider)
        case .live:
            let endpoint = try await resolved(.liveGemini)
            return .geminiLive(GeminiLiveTranslateProvider(endpoint: endpoint, targetLanguage: try languageCode(),
                                                           voiceName: liveVoiceName, vocabulary: vocabulary,
                                                           options: requestOptions(for: .liveGemini)))
        }
    }

    func subtitleTranslator() async throws -> SubtitleTextTranslator {
        let endpoint = try await resolved(.textTranslation)
        return SubtitleTextTranslator(endpoint: endpoint, options: requestOptions(for: .textTranslation))
    }

    func testConnection() async throws {
        _ = try languageCode()
        switch try await makeEngine() {
        case let .rest(engine): try await engine.testConnection()
        case let .geminiLive(engine): try await engine.testConnection()
        }
    }

    private func resolved(_ slot: Slot) async throws -> LiveTranslationEndpoint {
        let selected = self[slot]
        let address = try selected.validatedAddress(allowWebSocket: slot == .liveGemini)
        let model = try Self.validatedModel(selected.model)
        guard let key = try await AITranslationKeychain.shared.key(for: slot, at: address) else {
            throw AITranslationConfigurationError.missingKey
        }
        return LiveTranslationEndpoint(baseURL: address, model: model, apiKey: key)
    }

    static func validatedModel(_ value: String) throws -> String {
        let model = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !model.isEmpty, model.utf8.count <= 128,
              !model.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            throw AITranslationConfigurationError.invalidModel
        }
        return model
    }
}

enum AITranslationConfigurationError: LocalizedError {
    case invalidAddress, invalidKey, missingKey, keychainUnavailable, invalidModel, invalidLanguage

    var errorDescription: String? {
        switch self {
        case .invalidAddress: "请输入 HTTPS 接口地址，地址中请勿附带凭据或查询参数。"
        case .invalidKey: "API Key 格式无效。"
        case .missingKey: "请在设置中保存所选接口的 API Key。"
        case .keychainUnavailable: "无法读取或保存此设备的钥匙串。"
        case .invalidModel: "请输入模型名称。"
        case .invalidLanguage: "请输入目标语言代码，例如 zh-CN。"
        }
    }
}

enum AITranslationStorage {
    static let store = AITranslationTimelineStore(directory: URL.cachesDirectory.appending(path: "ViewArc-TranslatedSubtitles", directoryHint: .isDirectory))
}
