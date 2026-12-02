import Foundation
import ViewArcCore

enum CatalogSearchMatching {
    static let videoKinds = ["Movie", "Episode", "Video", "MusicVideo", "Trailer"]
    static let collectionKinds = ["Series", "BoxSet", "Playlist"]
    static let browseKinds = videoKinds + collectionKinds
    static let vrIndexTags = ["VR", "VR180", "VR360", "VR全景"]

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
        let fields = label.split(maxSplits: 1, whereSeparator: { $0.isWhitespace || ":：_-=＝|｜.·[]【】".contains($0) })
        guard let prefix = fields.first?.lowercased(), ["py", "pinyin"].contains(prefix) else { return nil }
        return fields.count == 2 ? String(fields[1]) : ""
    }

    static func isVR(_ item: MediaItem) -> Bool {
        if let packing = item.video3DFormat, !packing.isEmpty { return true }
        let corpus = [item.name] + (item.tags ?? []) + item.genres
        return corpus.contains { value in
            let tokens = value.uppercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            return tokens.contains("VR") || tokens.contains("VR180") || tokens.contains("VR360")
                || value.localizedCaseInsensitiveContains("全景")
        }
    }

    static func vrVariants(_ filter: MediaFilter, enabled: Bool) -> [MediaFilter] {
        guard enabled else { return [filter] }
        var stereo = filter
        stereo.is3D = true
        if !filter.tags.isEmpty { return [stereo, filter] }
        var tagged = filter
        tagged.tags = vrIndexTags
        return [stereo, tagged]
    }

    static func isChinese(_ language: String?) -> Bool {
        guard let first = language?.lowercased().split(whereSeparator: { $0 == "-" || $0 == "_" }).first else { return false }
        return ["zh", "zho", "chi", "cmn"].contains(first)
    }

    static func is4KUHD(_ item: MediaItem) -> Bool {
        let videoWidth = item.mediaSources?.first?.videoStream?.width
        return (videoWidth ?? item.width ?? 0) >= 3_840
    }
}
