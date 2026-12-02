import Foundation

struct NativeTrackIdentity: Equatable, Sendable {
    let title: String?
    let language: String?
    let isForced: Bool?

    func matches(_ other: Self) -> Bool {
        if let isForced, let otherForced = other.isForced, isForced != otherForced { return false }
        // If both sides supply a title, a nonmatching title disambiguates same-language commentaries.
        let leftTitle = Self.normalizedTitle(title)
        let rightTitle = Self.normalizedTitle(other.title)
        let leftLanguage = Self.normalizedLanguage(language)
        let rightLanguage = Self.normalizedLanguage(other.language)
        if let leftLanguage, let rightLanguage, leftLanguage != rightLanguage { return false }
        if let leftTitle, let rightTitle { return leftTitle == rightTitle }
        if let leftLanguage, let rightLanguage { return leftLanguage == rightLanguage }
        return false
    }

    static func uniqueMatch(in items: [Self], matching identity: Self) -> Int? {
        let matches = items.indices.filter { items[$0].matches(identity) }
        return matches.count == 1 ? matches.first : nil
    }

    private static func normalizedTitle(_ title: String?) -> String? {
        guard let title else { return nil }
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed.lowercased()
    }

    private static func normalizedLanguage(_ language: String?) -> String? {
        guard let language else { return nil }
        let trimmed = language.trimmingCharacters(in: .whitespacesAndNewlines)
        let tag = Locale.canonicalLanguageIdentifier(from: trimmed.replacingOccurrences(of: "_", with: "-")).lowercased()
        return tag.isEmpty || ["und", "mul", "zxx"].contains(tag) ? nil : tag
    }
}
