import Foundation
import ViewArcCore

enum CatalogSearchMatching {
    static let videoKinds = ["Movie", "Episode", "Video", "MusicVideo", "Trailer"]
    static let collectionKinds = ["Series", "BoxSet", "Playlist"]
    static let browseKinds = videoKinds + collectionKinds
    static let vrIndexTags = ["VR", "VR180", "VR360", "VR全景", "全景", "鱼眼", "魚眼", "Fisheye", "360°", "180°", "EAC", "Cubemap"]

    static func compact(_ value: String) -> String {
        String(value.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .filter { $0.isLetter || $0.isNumber })
    }

    static func matches(_ word: String, query: String) -> Bool {
        let needle = compact(query)
        guard !needle.isEmpty else { return false }
        if compact(word).contains(needle) { return true }
        guard let latin = word.applyingTransform(.toLatin, reverse: false) else { return false }
        if compact(latin).contains(needle) { return true }
        let initials = latin.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).compactMap(\.first)
        return compact(String(initials)).contains(needle)
    }

    static func pinyinTagValue(_ label: String) -> String? {
        let fields = pinyinTagFields(label)
        guard isPinyinPrefix(fields.first), fields.count == 2, !compact(String(fields[1])).isEmpty else { return nil }
        return String(fields[1].drop(while: isTagSeparator))
    }

    static func isPinyinTag(_ label: String) -> Bool {
        isPinyinPrefix(pinyinTagFields(label).first)
    }

    static func matchesTag(_ label: String, query: String) -> Bool {
        if isPinyinTag(label) { return pinyinTagValue(label).map { matches($0, query: query) } ?? false }
        return matches(label, query: query)
    }

    private static func pinyinTagFields(_ label: String) -> [Substring] {
        label.split(maxSplits: 1, whereSeparator: isTagSeparator)
    }

    private static func isTagSeparator(_ character: Character) -> Bool {
        character.isWhitespace || ":：_-=＝|｜.·[]【】".contains(character)
    }

    private static func isPinyinPrefix(_ prefix: Substring?) -> Bool {
        prefix.map { ["py", "pinyin"].contains($0.lowercased()) } == true
    }

    private static let vrPattern = try! NSRegularExpression(
        pattern: #"(?<![A-Z0-9])(?:VR(?:180|360)?|(?:dual[-_ ]?)?fisheye|equirectangular|cubemap|EAC|(?:180|360)°)(?![A-Z0-9])|全景(?!声|聲|音)|[鱼魚]眼"#,
        options: [.caseInsensitive]
    )

    static func isVR(_ item: MediaItem) -> Bool {
        if let packing = item.video3DFormat, !packing.isEmpty { return true }
        let sources = (item.mediaSources ?? []).flatMap { [$0.name, $0.fileName].compactMap { $0 } }
        let corpus = [item.name] + (item.tags ?? []) + item.genres + sources
        return corpus.contains { value in
            let range = NSRange(value.startIndex..., in: value)
            return vrPattern.firstMatch(in: value, options: [], range: range) != nil
        }
    }

    static func vrVariants(_ filter: MediaFilter, enabled: Bool) -> [MediaFilter] {
        guard enabled else { return [filter] }
        guard filter.is3D != true, filter.tags.isEmpty else { return [filter] }
        var stereo = filter
        stereo.is3D = true
        var tagged = filter
        tagged.tags = vrIndexTags
        return [stereo, tagged]
    }

    static func isChinese(_ language: String?) -> Bool {
        guard let first = language?.lowercased().split(whereSeparator: { $0 == "-" || $0 == "_" }).first else { return false }
        return ["zh", "zho", "chi", "cmn"].contains(first)
    }
}
