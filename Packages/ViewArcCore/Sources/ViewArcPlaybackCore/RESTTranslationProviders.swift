import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public struct DirectAudioTranslationProvider: LiveTranslationProvider {
    public enum ProtocolKind: String, Codable, Sendable { case gemini, openAI }

    private let endpoint: LiveTranslationEndpoint
    private let protocolKind: ProtocolKind
    private let options: TranslationRequestOptions
    private let thinking = GeminiThinkingCapability()

    public init(endpoint: LiveTranslationEndpoint, protocolKind: ProtocolKind, options: TranslationRequestOptions = .defaultOptions) {
        self.endpoint = endpoint
        self.protocolKind = protocolKind
        self.options = options
    }

    public func translate(_ request: LiveTranslationRequest) async throws -> LiveTranslationResult? {
        try await translate(request, retries: 2)
    }

    public func testConnection() async throws {
        _ = try await translate(LiveTranslationRequest(wav: TranslationPrompt.probeWAV(), targetLanguage: "en"), retries: 0)
    }

    private func translate(_ request: LiveTranslationRequest, retries: Int) async throws -> LiveTranslationResult? {
        try TranslationPrompt.validateWAV(request.wav)
        let prompt = try TranslationPrompt.contextualInstruction(targetLanguage: request.targetLanguage, context: request.context,
                                                                   vocabulary: request.vocabulary, hasAudio: true)
        let audio = request.wav.base64EncodedString()
        let result: LiveTranslationResult
        switch protocolKind {
        case .gemini:
            result = try await gemini(prompt: prompt, audio: audio, retries: retries)
        case .openAI:
            let content: [[String: Any]] = [["type": "input_audio", "input_audio": ["format": "wav", "data": audio]]]
            let text = try await OpenAITranslationChat.request(endpoint: endpoint, prompt: prompt, content: content,
                                                               audioInput: true, options: options, retries: retries)
            result = try TranslationOutput.decode(text)
        }
        let source = result.source.trimmingCharacters(in: .whitespacesAndNewlines)
        let translated = result.translated.trimmingCharacters(in: .whitespacesAndNewlines)
        guard TranslationPrompt.useful(source), TranslationPrompt.useful(translated) else { return nil }
        return LiveTranslationResult(source: source, translated: translated)
    }

    private func gemini(prompt: String, audio: String, retries: Int) async throws -> LiveTranslationResult {
        let model = try endpoint.geminiModel()
        let url = try endpoint.restURL(version: "v1beta", resource: "models/\(model):generateContent")
        let parts: [[String: Any]] = [["text": prompt], ["inlineData": ["mimeType": "audio/wav", "data": audio]]]
        let stringSchema = ["type": "STRING"]
        let responseSchema: [String: Any] = ["type": "OBJECT", "properties": ["source": stringSchema, "translated": stringSchema],
                                             "required": ["source", "translated"]]
        let custom = try options.validated(for: .directGemini).fields["generationConfig"]?.object ?? [:]
        let chosenThinking = custom["thinkingConfig"]
        func send(includeThinking: Bool, retries: Int) async throws -> LiveTranslationResult {
            var generation: [String: Any] = ["responseMimeType": "application/json", "responseSchema": responseSchema, "maxOutputTokens": 2_048]
            for (key, value) in custom where key != "thinkingConfig" { generation[key] = value.wireValue }
            if case .object(let configuration)? = chosenThinking {
                generation["thinkingConfig"] = configuration.mapValues(\.wireValue)
            } else if chosenThinking == nil, includeThinking {
                generation["thinkingConfig"] = ["thinkingLevel": "LOW"]
            }
            let payload: [String: Any] = ["contents": [["role": "user", "parts": parts]], "generationConfig": generation]
            let request = try TranslationTransport.jsonRequest(url, header: "x-goog-api-key", key: endpoint.apiKey, body: payload)
            let data = try await TranslationTransport.send(request, retries: retries)
            let reply = try TranslationOutput.decode(GeminiGenerateContentReply.self, data: data)
            if let block = reply.promptFeedback?.blockReason, !block.isEmpty, block != "BLOCK_REASON_UNSPECIFIED" {
                throw LiveTranslationError.filtered
            }
            guard let choice = reply.candidates?.first else { throw LiveTranslationError.invalidResponse }
            if ["SAFETY", "BLOCKLIST", "PROHIBITED_CONTENT", "SPII", "RECITATION"].contains(choice.finishReason ?? "") {
                throw LiveTranslationError.filtered
            }
            let text = (choice.content?.parts ?? []).filter { $0.thought != true }.compactMap(\.text).joined()
            do { return try TranslationOutput.decode(text) }
            catch LiveTranslationError.invalidResponse where choice.finishReason == "MAX_TOKENS" {
                throw LiveTranslationError.outputLimit
            }
        }
        let includeThinking = await thinking.enabled
        do {
            do { return try await send(includeThinking: includeThinking, retries: retries) }
            catch let rejection as TranslationHTTPFailure where chosenThinking == nil && includeThinking && rejection.rejectsThinking {
                await thinking.disable()
                return try await send(includeThinking: false, retries: max(0, retries - rejection.completedRetries))
            }
        } catch let failure as TranslationHTTPFailure {
            throw LiveTranslationError.httpStatus(failure.status)
        }
    }
}

private actor GeminiThinkingCapability {
    private(set) var enabled = true

    func disable() { enabled = false }
}

public struct TwoStageTranslationProvider: LiveTranslationProvider {
    private let asr: LiveTranslationEndpoint
    private let translator: LiveTranslationEndpoint
    private let asrOptions: TranslationRequestOptions
    private let translationOptions: TranslationRequestOptions

    public init(asr: LiveTranslationEndpoint, translator: LiveTranslationEndpoint,
                asrOptions: TranslationRequestOptions = .defaultOptions, translationOptions: TranslationRequestOptions = .defaultOptions) {
        self.asr = asr
        self.translator = translator
        self.asrOptions = asrOptions
        self.translationOptions = translationOptions
    }

    public func translate(_ request: LiveTranslationRequest) async throws -> LiveTranslationResult? {
        let targetLanguage = try TranslationPrompt.language(request.targetLanguage)
        let source = try await transcribe(request.wav, retries: 2)
        guard TranslationPrompt.useful(source) else { return nil }
        let text = try await translateText(source, targetLanguage: targetLanguage, context: request.context,
                                           vocabulary: request.vocabulary, retries: 2)
        guard TranslationPrompt.useful(text) else { return nil }
        return LiveTranslationResult(source: source, translated: text)
    }

    public func testConnection() async throws {
        _ = try await transcribe(TranslationPrompt.probeWAV(), retries: 0)
        _ = try await translateText("连接", targetLanguage: "en", context: [], vocabulary: [], retries: 0)
    }

    private func transcribe(_ wav: Data, retries: Int) async throws -> String {
        try TranslationPrompt.validateWAV(wav)
        let url = try asr.restURL(version: "v1", resource: "audio/transcriptions")
        let boundary = "ViewArc-\(UUID().uuidString)"
        let fields = try asrOptions.validated(for: .speechRecognition).fields
        var body = Data()
        func append(_ value: String, name: String) {
            body.append(contentsOf: "--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".utf8)
        }
        append(asr.model, name: "model")
        for (name, value) in fields { append(String(describing: value.wireValue), name: name) }
        body.append(contentsOf: "--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"clip.wav\"\r\nContent-Type: audio/wav\r\n\r\n".utf8)
        body.append(wav)
        body.append(contentsOf: "\r\n--\(boundary)--\r\n".utf8)
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("Bearer \(asr.apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        do {
            let data = try await TranslationTransport.send(request, retries: retries)
            let transcription = try TranslationOutput.decode(Transcription.self, data: data)
            return String(transcription.text.prefix(4_000)).trimmingCharacters(in: .whitespacesAndNewlines)
        } catch let failure as TranslationHTTPFailure {
            throw LiveTranslationError.httpStatus(failure.status)
        }
    }

    private func translateText(_ source: String, targetLanguage: String, context: [LiveTranslationResult], vocabulary: [String],
                               retries: Int) async throws -> String {
        try await SubtitleTextTranslator(endpoint: translator, options: translationOptions)
            .translate(source, targetLanguage: targetLanguage, context: context, vocabulary: vocabulary, retries: retries)
    }

    private struct Transcription: Decodable { let text: String }
}

public struct SubtitleTextTranslator: Sendable {
    private let endpoint: LiveTranslationEndpoint
    private let options: TranslationRequestOptions

    public init(endpoint: LiveTranslationEndpoint, options: TranslationRequestOptions) {
        self.endpoint = endpoint
        self.options = options
    }

    public func translate(_ source: String, targetLanguage: String, context: [LiveTranslationResult],
                          vocabulary: [String]) async throws -> String {
        guard source.utf8.count <= 32_768 else { throw LiveTranslationError.outputLimit }
        return try await translate(source, targetLanguage: targetLanguage, context: context, vocabulary: vocabulary, retries: 0)
    }

    fileprivate func translate(_ source: String, targetLanguage: String, context: [LiveTranslationResult],
                               vocabulary: [String], retries: Int) async throws -> String {

        let prompt = try TranslationPrompt.contextualInstruction(targetLanguage: targetLanguage, context: context,
                                                                 vocabulary: vocabulary, hasAudio: false)
        let text = try await OpenAITranslationChat.request(endpoint: endpoint, prompt: prompt, content: source,
                                                          audioInput: false, options: options, retries: retries)
        let result: TranslatedText = try TranslationOutput.decode(text)
        return result.translated.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private struct TranslatedText: Decodable { let translated: String }
}

private enum OpenAITranslationChat {
    static func request(endpoint: LiveTranslationEndpoint, prompt: String, content: Any, audioInput: Bool,
                        options: TranslationRequestOptions, retries: Int) async throws -> String {
        let url = try endpoint.restURL(version: "v1", resource: "chat/completions")
        let messages: [[String: Any]] = [["role": "system", "content": prompt], ["role": "user", "content": content]]
        var payload: [String: Any] = ["model": endpoint.model, "messages": messages, "stream": false]
        if url.host?.lowercased() == "api.openai.com" { payload["store"] = false }
        if audioInput {
            payload["modalities"] = ["text"]
        } else {
            payload["response_format"] = ["type": "json_object"]
        }
        let fields = try options.validated(for: audioInput ? .directOpenAI : .textTranslation).fields
        for (key, value) in fields { payload[key] = value.wireValue }
        let request = try TranslationTransport.jsonRequest(url, header: "Authorization", key: "Bearer \(endpoint.apiKey)", body: payload)
        do {
            let data = try await TranslationTransport.send(request, retries: retries)
            let response = try TranslationOutput.decode(ChatReply.self, data: data)
            guard let choice = response.choices.first else { throw LiveTranslationError.invalidResponse }
            if choice.finishReason == "content_filter" || choice.message.refusal?.isEmpty == false {
                throw LiveTranslationError.filtered
            }
            guard let content = choice.message.content, !content.isEmpty else { throw LiveTranslationError.invalidResponse }
            return content
        } catch let failure as TranslationHTTPFailure {
            throw LiveTranslationError.httpStatus(failure.status)
        }
    }

    private struct ChatReply: Decodable {
        let choices: [Choice]

        struct Choice: Decodable {
            let message: Message
            let finishReason: String?

            enum CodingKeys: String, CodingKey { case message; case finishReason = "finish_reason" }
        }

        struct Message: Decodable {
            let content: String?
            let refusal: String?
        }
    }
}

private enum TranslationOutput {
    static func decode<T: Decodable>(_ type: T.Type, data: Data) throws -> T {
        do { return try JSONDecoder().decode(type, from: data) }
        catch { throw LiveTranslationError.invalidResponse }
    }

    static func decode<T: Decodable>(_ output: String) throws -> T {
        let response = output.trimmingCharacters(in: .whitespacesAndNewlines)
        let lines = response.components(separatedBy: .newlines)
        let text: String
        let first = lines.first?.trimmingCharacters(in: .whitespaces).lowercased()
        if (first == "```json" || first == "```"), lines.last?.trimmingCharacters(in: .whitespaces) == "```", lines.count >= 3 {
            text = lines.dropFirst().dropLast().joined(separator: "\n")
        } else {
            text = response
        }
        if let value = try? decode(T.self, data: Data(text.utf8)) { return value }

        var start: String.Index?
        var depth = 0
        var quoted = false
        var escaped = false
        for index in text.indices {
            let character = text[index]
            if quoted {
                if escaped { escaped = false }
                else if character == "\\" { escaped = true }
                else if character == "\"" { quoted = false }
            } else if character == "{" {
                if depth == 0 { start = index }
                depth += 1
            } else if depth > 0 {
                if character == "\"" { quoted = true }
                if character == "}" {
                    depth -= 1
                    if depth == 0, let start, let value = try? decode(T.self, data: Data(text[start...index].utf8)) {
                        return value
                    }
                }
            }
        }
        throw LiveTranslationError.invalidResponse
    }
}

private struct GeminiGenerateContentReply: Decodable {
    let promptFeedback: Feedback?
    let candidates: [Candidate]?

    struct Feedback: Decodable { let blockReason: String? }
    struct Candidate: Decodable {
        let content: Content?
        let finishReason: String?
    }
    struct Content: Decodable { let parts: [Part]? }
    struct Part: Decodable {
        let text: String?
        let thought: Bool?
    }
}
