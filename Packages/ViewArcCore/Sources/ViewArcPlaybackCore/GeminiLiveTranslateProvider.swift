import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public struct GeminiLiveTranslateProvider: Sendable {
    private let endpoint: LiveTranslationEndpoint
    private let targetLanguage: String
    private let voiceName: String?
    private let vocabulary: [String]
    private let options: TranslationRequestOptions

    public init(endpoint: LiveTranslationEndpoint, targetLanguage: String, voiceName: String? = nil, vocabulary: [String] = [],
                options: TranslationRequestOptions = .defaultOptions) {
        self.endpoint = endpoint
        self.targetLanguage = targetLanguage
        self.voiceName = voiceName?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.vocabulary = vocabulary
        self.options = options
    }

    public func connect() async throws -> GeminiLiveTranslationSession {
        var components = try endpoint.components(webSocket: true)
        let socketPath = "/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent"
        var prefix = components.percentEncodedPath
        while prefix.hasSuffix("/") { prefix.removeLast() }
        if !prefix.hasSuffix(socketPath) { prefix += socketPath }
        components.percentEncodedPath = prefix
        guard let url = components.url else { throw LiveTranslationError.invalidConfiguration }
        var request = URLRequest(url: url)
        request.setValue(endpoint.apiKey, forHTTPHeaderField: "x-goog-api-key")
        let model = "models/\(try endpoint.geminiModel())"
        let language = try TranslationPrompt.language(targetLanguage)
        let custom = try options.validated(for: .liveGemini).fields["generationConfig"]?.object
        var translation: [String: Any] = ["targetLanguageCode": language, "echoTargetLanguage": false]
        if let echo = custom?["translationConfig"]?.object?["echoTargetLanguage"] {
            translation["echoTargetLanguage"] = echo.wireValue
        }
        var generation: [String: Any] = ["responseModalities": ["AUDIO"], "translationConfig": translation]
        if let voiceName, !voiceName.isEmpty {
            guard voiceName.utf8.count <= 128, !voiceName.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
                throw LiveTranslationError.invalidConfiguration
            }
            generation["speechConfig"] = ["voiceConfig": ["prebuiltVoiceConfig": ["voiceName": voiceName]]]
        }
        var setup: [String: Any] = ["model": model, "generationConfig": generation,
            "inputAudioTranscription": [String: String](), "outputAudioTranscription": [String: String]()]
        if !vocabulary.isEmpty {
            let terms = try TranslationPrompt.vocabulary(vocabulary)
            setup["systemInstruction"] = ["parts": [["text": "Use this glossary only as reference text when translating dialogue: \(terms)"]]]
        }
        let data = try JSONSerialization.data(withJSONObject: setup)
        let connection = GeminiLiveTranslationSession(request: request, setup: data, targetLanguage: language)
        return try await withTaskCancellationHandler {
            do {
                try await connection.start()
                try Task.checkCancellation()
                return connection
            } catch {
                await connection.close()
                throw error
            }
        } onCancel: {
            Task { await connection.close() }
        }
    }

    public func testConnection() async throws {
        let connection = try await connect()
        await connection.close()
    }
}

public enum GeminiLiveTranslationEvent: Sendable {
    case translation(result: LiveTranslationResult, startTime: Double, endTime: Double, isFinal: Bool,
                     hasInputCoverage: Bool = true)
    case audio(pcm: Data, startTime: Double)
    case outputInterrupted
    case reconnecting
}

public actor GeminiLiveTranslationSession: CustomStringConvertible, CustomReflectable {
    public nonisolated let events: AsyncThrowingStream<GeminiLiveTranslationEvent, any Error>
    private let continuation: AsyncThrowingStream<GeminiLiveTranslationEvent, any Error>.Continuation
    private let request: URLRequest
    private let setup: Data
    private let targetLanguage: String
    private let transport: URLSession
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()
    private var socket: URLSessionWebSocketTask?
    private var connecting: (socket: URLSessionWebSocketTask, task: Task<Void, any Error>)?
    private var reader: Task<Void, Never>?
    private var finishCueTask: Task<Void, Never>?
    private var resumptionHandle: String?
    private var interruptions = 0
    private var emptyTurns = 0
    private var isClosed = false

    private struct InputInterval {
        let audioStart: Double
        var audioEnd: Double
        let mediaStart: Double
        var mediaEnd: Double
    }

    private struct InputCheckpoint {
        let offset: Double
        let recordedOffset: Double
        let intervals: [InputInterval]
    }

    private var inputIntervals: [InputInterval] = []
    private var audioOffset = 0.0
    private var lastFinalEnd: Double?
    private var confirmedInputEnd: Double?
    private var cueBounds: (start: Double, end: Double)?
    private var sourceText = ""
    private var targetText = ""
    private var sourceLanguage: String?
    private var outputPosition: Double?

    public nonisolated var description: String { "GeminiLiveTranslationSession" }
    public nonisolated var customMirror: Mirror { Mirror(self, children: [:]) }

    init(request: URLRequest, setup: Data, targetLanguage: String) {
        self.request = request
        self.setup = setup
        self.targetLanguage = targetLanguage
        let (events, continuation) = AsyncThrowingStream<GeminiLiveTranslationEvent, any Error>.makeStream(
            bufferingPolicy: .bufferingNewest(96))
        self.events = events
        self.continuation = continuation
        let config = TranslationRedirectBlocker.configuration()
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 24 * 60 * 60
        transport = URLSession(configuration: config, delegate: TranslationRedirectBlocker(), delegateQueue: nil)
        continuation.onTermination = { [weak self] _ in Task { await self?.close() } }
    }

    deinit { transport.invalidateAndCancel() }

    func start() async throws { try await openSocket() }

    public func sendAudio(_ pcm: Data, startTime: Double, duration: Double) async throws {
        guard (2...16_000).contains(pcm.count), pcm.count.isMultiple(of: 2), startTime.isFinite, startTime >= 0,
              duration.isFinite, duration > 0, duration <= 0.5 else { throw LiveTranslationError.invalidAudio }
        let fields = ["audio": ["mimeType": "audio/pcm;rate=16000", "data": pcm.base64EncodedString()]]
        let data = try encoder.encode(["realtimeInput": fields])
        try await send(.string(String(decoding: data, as: UTF8.self)),
                       audio: (startTime, duration, Double(pcm.count) / 32_000))
    }

    public func endAudioStream() async throws {
        try await send(.string(#"{"realtimeInput":{"audioStreamEnd":true}}"#))
    }

    public func close() { stop(error: nil) }

    private func stop(error: LiveTranslationError?) {
        guard !isClosed else { return }
        isClosed = true
        finishCueTask?.cancel()
        finishCueTask = nil
        reader?.cancel()
        reader = nil
        connecting?.task.cancel()
        connecting?.socket.cancel(with: .goingAway, reason: nil)
        connecting = nil
        socket?.cancel(with: .goingAway, reason: nil)
        socket = nil
        transport.invalidateAndCancel()
        if let error { continuation.finish(throwing: error) }
        else { continuation.finish() }
    }

    private func availableSocket() async throws -> URLSessionWebSocketTask {
        try Task.checkCancellation()
        if let socket { return socket }
        if let connecting {
            try await connecting.task.value
            try Task.checkCancellation()
            if let socket { return socket }
        }
        if isClosed { throw CancellationError() }
        throw LiveTranslationError.interrupted
    }

    private func send(_ message: URLSessionWebSocketTask.Message,
                      audio: (start: Double, duration: Double, wireDuration: Double)? = nil) async throws {
        for attempt in 0...1 {
            let socket = try await availableSocket()
            let checkpoint = audio.map {
                InputCheckpoint(offset: audioOffset, recordedOffset: audioOffset + $0.wireDuration, intervals: inputIntervals)
            }
            // A transcription can arrive while the send is suspended.
            if let audio { noteInput(start: audio.start, duration: audio.duration, audioDuration: audio.wireDuration) }
            do {
                try await socket.send(message)
                return
            } catch {
                if Task.isCancelled { throw CancellationError() }
                if let checkpoint, audioOffset == checkpoint.recordedOffset {
                    audioOffset = checkpoint.offset
                    inputIntervals = checkpoint.intervals
                }
                if attempt == 1 {
                    if self.socket === socket { stop(error: .interrupted) }
                    throw error
                }
                if isClosed { throw error }
                if self.socket === socket { await disconnected(socket, planned: false) }
            }
        }
    }

    private func openSocket() async throws {
        guard !isClosed else { throw CancellationError() }
        let data = try setupMessage()
        let task = transport.webSocketTask(with: request)
        task.maximumMessageSize = 512 * 1_024
        let handshake = Task { [weak self] in
            guard let self else { throw CancellationError() }
            try await self.handshake(task, setup: data)
        }
        connecting = (task, handshake)
        do {
            try await handshake.value
        } catch {
            if connecting?.socket === task { connecting = nil }
            task.cancel(with: .goingAway, reason: nil)
            throw error
        }
    }

    private func finishHandshake(_ task: URLSessionWebSocketTask) throws {
        guard !isClosed, connecting?.socket === task else { throw CancellationError() }
        connecting = nil
        socket = task
        startReader(task)
    }

    private func setupMessage() throws -> Data {
        guard var settings = try JSONSerialization.jsonObject(with: setup) as? [String: Any] else {
            throw LiveTranslationError.invalidConfiguration
        }
        var resumption: [String: String] = [:]
        if let resumptionHandle { resumption["handle"] = resumptionHandle }
        settings["sessionResumption"] = resumption
        settings["contextWindowCompression"] = ["slidingWindow": [String: String]()]
        return try JSONSerialization.data(withJSONObject: ["setup": settings])
    }

    private func handshake(_ socket: URLSessionWebSocketTask, setup: Data) async throws {
        socket.resume()
        let timeout = Task {
            do { try await Task.sleep(for: .seconds(8)) } catch { return false }
            socket.cancel(with: .goingAway, reason: nil)
            return true
        }
        defer { timeout.cancel() }
        do {
            try await socket.send(.string(String(decoding: setup, as: UTF8.self)))
            while true {
                try Task.checkCancellation()
                let packet = try decode(try await socket.receive())
                if let error = packet.error { throw error.userFacing }
                if packet.setupComplete != nil {
                    try finishHandshake(socket)
                    return
                }
                if packet.goAway != nil { throw LiveTranslationError.interrupted }
            }
        } catch {
            timeout.cancel()
            if Task.isCancelled { throw CancellationError() }
            let didTimeOut = await timeout.value
            if didTimeOut { throw LiveTranslationError.timedOut }
            if let response = socket.response as? HTTPURLResponse {
                let status = response.statusCode
                if status != 101 && !(200...299).contains(status) {
                    if (300...399).contains(status) { throw LiveTranslationError.redirected }
                    throw LiveTranslationError.httpStatus(status)
                }
            }
            if let error = error as? LiveTranslationError { throw error }
            throw LiveTranslationError.network
        }
    }

    private func startReader(_ socket: URLSessionWebSocketTask) {
        reader = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    let message = try await socket.receive()
                    if try await self?.receive(message, from: socket) != true { return }
                } catch let error as LiveTranslationError {
                    await self?.terminate(socket, with: error)
                    return
                } catch {
                    if !Task.isCancelled { await self?.disconnected(socket, planned: false) }
                    return
                }
            }
        }
    }

    private func terminate(_ socket: URLSessionWebSocketTask, with error: LiveTranslationError) {
        if self.socket === socket { stop(error: error) }
    }

    private func receive(_ message: URLSessionWebSocketTask.Message, from socket: URLSessionWebSocketTask) async throws -> Bool {
        guard !isClosed, self.socket === socket else { return false }
        let packet = try decode(message)
        if let error = packet.error {
            if error.userFacing == .filtered {
                emptyTurns += 1
                if emptyTurns < 2 {
                    interruptOutput()
                    return true
                }
            }
            stop(error: error.userFacing)
            return false
        }
        if let resumption = packet.sessionResumptionUpdate, resumption.resumable == true,
           let handle = resumption.newHandle, !handle.isEmpty, handle.utf8.count <= 8_192 { resumptionHandle = handle }
        if packet.goAway != nil {
            await disconnected(socket, planned: true)
            return false
        }
        if let content = packet.serverContent { handleContent(content) }
        return !isClosed
    }

    private func disconnected(_ socket: URLSessionWebSocketTask, planned: Bool) async {
        guard !isClosed, self.socket === socket else { return }
        self.socket = nil
        reader = nil
        socket.cancel(with: .goingAway, reason: nil)
        interruptions += 1
        guard interruptions < 2 else { stop(error: .interrupted); return }
        continuation.yield(.reconnecting)
        if !planned || resumptionHandle == nil { interruptOutput() }
        if resumptionHandle == nil {
            inputIntervals.removeAll()
            audioOffset = 0
        }
        do { try await openSocket() }
        catch is CancellationError { if !isClosed { stop(error: .interrupted) } }
        catch let error as LiveTranslationError { stop(error: error) }
        catch { stop(error: .interrupted) }
    }

    private func noteInput(start: Double, duration: Double, audioDuration: Double) {
        let end = start + duration
        let wireEnd = audioOffset + audioDuration
        if let last = inputIntervals.indices.last, abs(inputIntervals[last].mediaEnd - start) < 0.01 {
            inputIntervals[last].audioEnd = wireEnd
            inputIntervals[last].mediaEnd = end
        } else {
            inputIntervals.append(InputInterval(audioStart: audioOffset, audioEnd: wireEnd, mediaStart: start, mediaEnd: end))
            if inputIntervals.count > 160 { inputIntervals.removeFirst() }
        }
        audioOffset = wireEnd
    }

    private func mediaTime(at seconds: Double, isBoundaryEnd: Bool = false) -> Double? {
        let candidates = isBoundaryEnd ? inputIntervals : Array(inputIntervals.reversed())
        guard let interval = candidates.first(where: { $0.audioStart <= seconds && seconds <= $0.audioEnd }),
              interval.audioEnd > interval.audioStart else { return nil }
        let progress = (seconds - interval.audioStart) / (interval.audioEnd - interval.audioStart)
        return interval.mediaStart + progress * (interval.mediaEnd - interval.mediaStart)
    }

    private func currentBounds() -> (start: Double, end: Double)? {
        if let cueBounds { return cueBounds }
        guard let interval = inputIntervals.first(where: { $0.mediaEnd > (lastFinalEnd ?? 0) }) else { return nil }
        let start = max(interval.mediaStart, lastFinalEnd ?? interval.mediaStart)
        return (min(start, interval.mediaEnd - 0.02), interval.mediaEnd)
    }

    private func handleContent(_ content: GeminiLiveServerMessage.Content) {
        if content.interrupted == true {
            interruptOutput()
            return
        }
        if let input = content.inputTranscription {
            sourceLanguage = input.languageCode ?? sourceLanguage
            if let text = input.text { sourceText = Self.merging(sourceText, text) }
            if let start = input.startOffset?.seconds.flatMap({ mediaTime(at: $0) }),
               let end = input.endOffset?.seconds.flatMap({ mediaTime(at: $0, isBoundaryEnd: true) }), end > start {
                cueBounds = (cueBounds.map { min($0.start, start) } ?? start, cueBounds.map { max($0.end, end) } ?? end)
                confirmedInputEnd = max(confirmedInputEnd ?? end, end)
            }
        }
        if let translated = content.outputTranscription?.text, !translated.isEmpty {
            targetText = Self.merging(targetText, translated)
            interruptions = 0
            emptyTurns = 0
            if targetText.count < 100 {
                publishCue(final: false)
                scheduleCueFinish()
            }
        }
        for part in content.modelTurn?.parts ?? [] {
            guard let pcm = part.inlineData?.audio, let start = outputPosition ?? currentBounds()?.start else { continue }
            interruptions = 0
            continuation.yield(.audio(pcm: pcm, startTime: max(0, start)))
            outputPosition = start + Double(pcm.count) / 48_000
        }
        if content.turnComplete == true || content.generationComplete == true {
            if !targetText.isEmpty { finishCue(turnComplete: content.turnComplete == true) }
            else {
                if TranslationPrompt.useful(sourceText), let sourceLanguage,
                   Self.primaryLanguage(sourceLanguage) != Self.primaryLanguage(targetLanguage) { emptyTurns += 1 }
                if emptyTurns >= 2 { stop(error: .filtered) } else { clearCue() }
            }
            if content.turnComplete == true {
                if let confirmedInputEnd { lastFinalEnd = max(lastFinalEnd ?? 0, confirmedInputEnd) }
                self.confirmedInputEnd = nil
                outputPosition = nil
            }
        } else if targetText.count >= 100 {
            finishCue()
        }
    }

    private func interruptOutput() {
        clearCue()
        confirmedInputEnd = nil
        outputPosition = nil
        continuation.yield(.outputInterrupted)
    }

    private func scheduleCueFinish() {
        finishCueTask?.cancel()
        finishCueTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(700)) } catch { return }
            guard !Task.isCancelled else { return }
            await self?.finishCue()
        }
    }

    @discardableResult
    private func publishCue(final: Bool, turnComplete: Bool = false) -> Bool {
        let lastBounds = turnComplete ? inputIntervals.last.map { (start: $0.mediaStart, end: $0.mediaEnd) } : nil
        guard let bounds = currentBounds() ?? lastBounds, TranslationPrompt.useful(targetText),
              let range = Self.cueRange(bounds: bounds, lastFinalEnd: lastFinalEnd, confirmedInputEnd: confirmedInputEnd,
                                        outputPosition: outputPosition, textCount: targetText.count,
                                        turnComplete: turnComplete) else { return false }
        let hasInputCoverage = range.start < bounds.end
        continuation.yield(.translation(result: LiveTranslationResult(source: sourceText, translated: targetText),
                                        startTime: range.start, endTime: range.end, isFinal: final,
                                        hasInputCoverage: hasInputCoverage))
        // Display time for a tail must not advance the input boundary past the next sentence.
        if final { lastFinalEnd = hasInputCoverage ? range.end : range.start.nextUp }
        return true
    }

    static func cueRange(bounds: (start: Double, end: Double), lastFinalEnd: Double?, confirmedInputEnd: Double?,
                         outputPosition: Double?, textCount: Int, turnComplete: Bool) -> AITranslationTimeRange? {
        let start = max(0, bounds.start, lastFinalEnd ?? 0)
        let span = bounds.end - start
        let end: Double
        if span <= 0 {
            guard turnComplete else { return nil }
            end = max(start.nextUp, start + max(1.2, Double(textCount) / 14.0))
        } else if turnComplete, let confirmedInputEnd, confirmedInputEnd > start {
            end = confirmedInputEnd
        } else {
            let remaining = min(0.25, span / 3)
            let estimate = max(outputPosition ?? start, start + max(0.35, Double(textCount) / 14))
            end = min(bounds.end - remaining, estimate)
        }
        let range = AITranslationTimeRange(start: start, end: end)
        return range.isValid ? range : nil
    }

    private func finishCue(turnComplete: Bool = false) {
        if publishCue(final: true, turnComplete: turnComplete) || turnComplete || !TranslationPrompt.useful(targetText) {
            clearCue()
        }
    }

    private func clearCue() {
        finishCueTask?.cancel()
        finishCueTask = nil
        sourceText = ""
        targetText = ""
        sourceLanguage = nil
        cueBounds = nil
    }

    private static func merging(_ existing: String, _ next: String) -> String {
        if next.hasPrefix(existing) { return String(next.prefix(1_000)) }
        return String((existing + next).prefix(1_000))
    }

    private static func primaryLanguage(_ code: String) -> Substring? { code.lowercased().split(separator: "-").first }

    private func decode(_ message: URLSessionWebSocketTask.Message) throws -> GeminiLiveServerMessage {
        let data: Data
        switch message {
        case let .data(payload): data = payload
        case let .string(text): data = Data(text.utf8)
        @unknown default: throw LiveTranslationError.invalidResponse
        }
        guard data.count <= 512 * 1_024 else { throw LiveTranslationError.invalidResponse }
        do { return try decoder.decode(GeminiLiveServerMessage.self, from: data) }
        catch { throw LiveTranslationError.invalidResponse }
    }
}

private struct GeminiLiveServerMessage: Decodable, Sendable {
    let setupComplete: Marker?
    let goAway: Marker?
    let sessionResumptionUpdate: Resumption?
    let serverContent: Content?
    let error: ServerError?

    struct Marker: Decodable, Sendable {}
    struct Resumption: Decodable, Sendable {
        let newHandle: String?
        let resumable: Bool?
    }

    struct ServerError: Decodable, Sendable {
        let code: Int?
        let status: String?

        var userFacing: LiveTranslationError {
            if status == "SAFETY" || status == "PROHIBITED_CONTENT" { return .filtered }
            if let code, (400...599).contains(code) { return .httpStatus(code) }
            return .interrupted
        }
    }

    struct Content: Decodable, Sendable {
        let inputTranscription: Transcript?
        let outputTranscription: Transcript?
        let modelTurn: Turn?
        let turnComplete: Bool?
        let generationComplete: Bool?
        let interrupted: Bool?
    }

    struct Transcript: Decodable, Sendable {
        let text: String?
        let languageCode: String?
        let startOffset: AudioOffset?
        let endOffset: AudioOffset?
    }

    struct AudioOffset: Decodable, Sendable {
        let seconds: Double?

        init(from decoder: any Decoder) throws {
            let raw = try? decoder.singleValueContainer().decode(String.self)
            if let raw, raw.hasSuffix("s"), let value = Double(raw.dropLast()), value.isFinite, value >= 0 { seconds = value }
            else { seconds = nil }
        }
    }

    struct Turn: Decodable, Sendable { let parts: [Part]? }
    struct Part: Decodable, Sendable {
        let inlineData: Audio?
    }

    struct Audio: Decodable, Sendable {
        let mimeType: String?
        let data: String?

        var audio: Data? {
            guard let mimeType, mimeType.lowercased().hasPrefix("audio/pcm"), let data, data.utf8.count <= 256 * 1_024,
                  let decoded = Data(base64Encoded: data), !decoded.isEmpty, decoded.count.isMultiple(of: 2) else { return nil }
            return decoded
        }
    }
}
