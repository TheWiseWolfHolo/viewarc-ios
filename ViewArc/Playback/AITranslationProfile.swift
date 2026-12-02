import Foundation
import ViewArcPlaybackCore

enum AITranslationProfile {
    static let maximumBytes = 128 * 1_024
    private static let format = "viewarc.ai-translation"
    private static let version = 1

    enum Failure: LocalizedError {
        case tooLarge, invalidJSON, unsupportedVersion, invalidValue, inaccessibleFile, requestChanged

        var errorDescription: String? {
            switch self {
            case .tooLarge: "JSON 配置不能超过 128 KiB。"
            case .invalidJSON: "JSON 格式无效，请检查文件内容。"
            case .unsupportedVersion: "此版本的 ViewArc 无法读取该翻译配置。"
            case .invalidValue: "翻译配置含有无效的选项。"
            case .inaccessibleFile: "无法读取所选的 JSON 文件。"
            case .requestChanged: "此接口的请求参数已更新，请返回后重新打开编辑器。"
            }
        }
    }

    private struct Document: Codable {
        let format: String
        let version: Int
        let preferences: AITranslationPreferences
    }

    private struct Header: Decodable {
        let format: String
        let version: Int
    }

    static func encode(_ preferences: AITranslationPreferences) throws -> Data {
        let portable = try validated(preferences)
        let data = try encoder().encode(Document(format: format, version: version, preferences: portable))
        try checkSize(data)
        return data
    }

    static func decode(_ data: Data) throws -> AITranslationPreferences {
        try checkSize(data)
        let decoder = JSONDecoder()
        guard let header = try? decoder.decode(Header.self, from: data) else { throw Failure.invalidJSON }
        guard header.format == format, header.version == version else { throw Failure.unsupportedVersion }
        guard let document = try? decoder.decode(Document.self, from: data) else { throw Failure.invalidJSON }
        return try validated(document.preferences)
    }

    static func read(at url: URL) throws -> Data {
        guard url.isFileURL else { throw Failure.inaccessibleFile }
        let accessing = url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }
        var result: Result<Data, any Error>?
        var coordinationError: NSError?
        NSFileCoordinator().coordinate(readingItemAt: url, options: [.withoutChanges], error: &coordinationError) { fileURL in
            result = Result { try readContents(at: fileURL) }
        }
        guard coordinationError == nil, let result else { throw Failure.inaccessibleFile }
        switch result {
        case .success(let data): return data
        case .failure(let failure as Failure): throw failure
        case .failure: throw Failure.inaccessibleFile
        }
    }

    static func readContents(at url: URL) throws -> Data {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var data = Data()
        while let chunk = try file.read(upToCount: maximumBytes + 1 - data.count), !chunk.isEmpty {
            data.append(chunk)
            try checkSize(data)
        }
        return data
    }

    static func decodeRequest(_ data: Data, for slot: AITranslationPreferences.Slot) throws -> TranslationRequestOptions {
        try checkSize(data)
        guard let options = try? JSONDecoder().decode(TranslationRequestOptions.self, from: data) else { throw Failure.invalidJSON }
        return try options.validated(for: slot.requestScope)
    }

    static func encodeRequest(_ options: TranslationRequestOptions) throws -> Data {
        try encoder().encode(options)
    }

    private static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return encoder
    }

    private static func checkSize(_ data: Data) throws {
        guard data.count <= maximumBytes else { throw Failure.tooLarge }
    }

    static func validated(_ preferences: AITranslationPreferences) throws -> AITranslationPreferences {
        var portable = preferences
        portable.targetLanguage = try preferences.languageCode()
        guard portable.originalAudioGain.isFinite, (0...1).contains(portable.originalAudioGain) else { throw Failure.invalidValue }
        if let voice = portable.liveVoiceName?.trimmingCharacters(in: .whitespacesAndNewlines) {
            guard voice.utf8.count <= 128,
                  !voice.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { throw Failure.invalidValue }
            portable.liveVoiceName = voice.isEmpty ? nil : voice
        }
        for slot in AITranslationPreferences.Slot.allCases {
            let endpoint = preferences[slot]
            let address = try endpoint.validatedAddress(allowWebSocket: slot == .liveGemini)
            portable[slot] = .init(address: address.absoluteString, model: try AITranslationPreferences.validatedModel(endpoint.model))
        }
        portable.requestOptions = nil
        for (key, options) in preferences.requestOptions ?? [:] {
            guard let slot = AITranslationPreferences.Slot(rawValue: key) else { throw Failure.invalidValue }
            try portable.setRequestOptions(options, for: slot)
        }
        return portable
    }
}
