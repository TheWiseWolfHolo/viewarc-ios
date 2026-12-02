import Foundation

public enum TranslationRequestScope: Sendable {
    case directGemini, directOpenAI, speechRecognition, textTranslation, liveGemini
}

indirect enum TranslationJSONValue: Codable, Equatable, Sendable {
    case null
    case boolean(Bool)
    case number(Double)
    case string(String)
    case object([String: TranslationJSONValue])

    init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() { self = .null }
        else if let value = try? container.decode(Bool.self) { self = .boolean(value) }
        else if let value = try? container.decode(Double.self) { self = .number(value) }
        else if let value = try? container.decode(String.self) { self = .string(value) }
        else { self = .object(try container.decode([String: TranslationJSONValue].self)) }
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case .boolean(let value): try container.encode(value)
        case .number(let value): try container.encode(value)
        case .string(let value): try container.encode(value)
        case .object(let value): try container.encode(value)
        }
    }

    var wireValue: Any {
        switch self {
        case .null: NSNull()
        case .boolean(let value): value
        case .number(let value): value
        case .string(let value): value
        case .object(let value): value.mapValues(\.wireValue)
        }
    }

    var object: [String: TranslationJSONValue]? {
        guard case .object(let object) = self else { return nil }
        return object
    }
}

public struct TranslationRequestOptions: Codable, Equatable, Sendable {
    public struct InvalidField: LocalizedError, Sendable {
        public var errorDescription: String? { "当前接口的请求参数含有不支持的字段或数值。" }
    }

    public static let defaultOptions = TranslationRequestOptions(fields: [:])
    let fields: [String: TranslationJSONValue]
    public var isEmpty: Bool { fields.isEmpty }

    private init(fields: [String: TranslationJSONValue]) { self.fields = fields }

    public init(from decoder: any Decoder) throws {
        fields = try decoder.singleValueContainer().decode([String: TranslationJSONValue].self)
    }

    public func encode(to encoder: any Encoder) throws {
        var value = encoder.singleValueContainer()
        try value.encode(fields)
    }

    public func validated(for scope: TranslationRequestScope) throws -> Self {
        switch scope {
        case .directGemini:
            try Self.validate(fields, using: ["generationConfig": .object([
                "temperature": .decimal(0...2), "topP": .decimal(0...1), "topK": .integer(1...100),
                "maxOutputTokens": .integer(1...65_536), "seed": .integer(-2_147_483_648...2_147_483_647),
                "thinkingConfig": .thinking,
            ])])
        case .directOpenAI, .textTranslation:
            try Self.validate(fields, using: [
                "temperature": .decimal(0...2), "top_p": .decimal(0...1), "max_completion_tokens": .integer(1...65_536),
                "presence_penalty": .decimal(-2...2), "frequency_penalty": .decimal(-2...2),
                "reasoning_effort": .choice(["none", "minimal", "low", "medium", "high", "xhigh", "max"]),
            ])
        case .speechRecognition:
            try Self.validate(fields, using: ["temperature": .decimal(0...1), "language": .iso639Language])
        case .liveGemini:
            try Self.validate(fields, using: ["generationConfig": .object(["translationConfig": .object([
                "echoTargetLanguage": .boolean,
            ])])])
        }
        return self
    }

    private indirect enum Rule {
        case boolean, thinking, iso639Language
        case decimal(ClosedRange<Double>), integer(ClosedRange<Double>)
        case choice(Set<String>), object([String: Rule])

        func accepts(_ value: TranslationJSONValue) -> Bool {
            switch (self, value) {
            case (.boolean, .boolean), (.thinking, .null):
                return true
            case (.decimal(let range), .number(let number)):
                return number.isFinite && range.contains(number)
            case (.integer(let range), .number(let number)):
                return number.isFinite && range.contains(number) && number.rounded() == number
            case (.choice(let values), .string(let string)):
                return values.contains(string)
            case (.iso639Language, .string(let string)):
                return string.utf8.count == 2 && string.utf8.allSatisfy { (97...122).contains($0) }
            case (.object(let rules), .object(let fields)):
                return (try? TranslationRequestOptions.validate(fields, using: rules)) != nil
            case (.thinking, .object(let fields)):
                let rules: [String: Rule] = [
                    "thinkingLevel": .choice(["THINKING_LEVEL_UNSPECIFIED", "MINIMAL", "LOW", "MEDIUM", "HIGH", "XHIGH"]),
                    "thinkingBudget": .integer(-1...32_768),
                ]
                return fields.count == 1 && (try? TranslationRequestOptions.validate(fields, using: rules)) != nil
            default:
                return false
            }
        }
    }

    private static func validate(_ fields: [String: TranslationJSONValue], using rules: [String: Rule]) throws {
        guard fields.allSatisfy({ rules[$0.key]?.accepts($0.value) == true }) else { throw InvalidField() }
    }
}
