import Foundation
import ViewArcCore

struct CatalogPageRequest: Hashable, Sendable {
    let parentID: String?
    let term: String?
    let sort: MediaSort
    let filter: MediaFilter

    init(parentID: String? = nil, term: String? = nil, sort: MediaSort, filter: MediaFilter) {
        self.parentID = parentID
        self.term = term
        self.sort = sort
        self.filter = filter
    }
}

struct CatalogPageResult: Sendable {
    let index: Int
    let result: Result<MediaPage, any Error>
}

func fetchCatalogPages(
    client: JellyfinClient, account: JellyfinAccount, requests: [CatalogPageRequest], offsets: [Int?], limit: Int
) async -> [CatalogPageResult] {
    await withTaskGroup(of: CatalogPageResult.self, returning: [CatalogPageResult].self) { group in
        for (index, request) in requests.enumerated() {
            guard let offset = offsets[index] else { continue }
            group.addTask {
                do {
                    let page = try await client.items(for: account, parentID: request.parentID, query: request.term,
                                                      sort: request.sort, filter: request.filter, offset: offset, limit: limit)
                    return CatalogPageResult(index: index, result: .success(page))
                } catch {
                    return CatalogPageResult(index: index, result: .failure(error))
                }
            }
        }
        var results: [CatalogPageResult] = []
        for await result in group { results.append(result) }
        return results.sorted { $0.index < $1.index }
    }
}

struct CatalogVideoFilter: Equatable, Hashable, Sendable {
    var vr = false
    var highResolution = false
    var subtitles = false
    var unwatched = false
    var favorite = false

    func mediaFilter(_ base: MediaFilter = .init(recursive: true)) -> MediaFilter {
        var filter = base
        if highResolution { filter.is4K = true }
        if subtitles { filter.hasSubtitles = true }
        if unwatched { filter.playState = .unplayed }
        if favorite { filter.isFavorite = true }
        return filter
    }
}

extension MediaSort {
    var searchTitle: String {
        switch self {
        case .serverDefault: "相关度"
        case .nameAscending: "名称升序"
        case .nameDescending: "名称降序"
        case .releaseDateDescending: "最新发行"
        case .recent: "最近添加"
        case .communityRatingDescending: "观众评分"
        case .random: "随机"
        default: rawValue
        }
    }

    static let catalogChoices: [Self] = [.releaseDateDescending, .recent, .nameAscending, .nameDescending, .communityRatingDescending]
}

extension MediaItem {
    var catalogBadges: [String] {
        var badges: [String] = []
        if CatalogSearchMatching.isVR(self) { badges.append("VR") }
        let source = mediaSources?.first
        let pixelWidth = source?.videoStream?.width ?? width ?? 0
        if pixelWidth >= 7_680 { badges.append("8K") }
        else if pixelWidth >= 3_840 { badges.append("4K") }
        if let partCount, partCount > 1 { badges.append("\(partCount) 段") }
        if source?.subtitleStreams.contains(where: { CatalogSearchMatching.isChinese($0.language) }) == true
            || tags?.contains(where: { $0.contains("中字") || $0.contains("中文字幕") }) == true {
            badges.append("中字")
        }
        return badges
    }

    var catalogDuration: String? {
        guard let runtimeTicks, runtimeTicks >= 600_000_000 else { return nil }
        return "\(runtimeTicks / 600_000_000) 分钟"
    }

    var catalogRating: String? {
        guard let communityRating, communityRating.isFinite, communityRating > 0 else { return nil }
        return communityRating.formatted(.number.precision(.fractionLength(1)))
    }
}

/// 每次查询单独维护集合，分页时无需重新遍历全部已加载条目。
@MainActor
final class CatalogPageIDs {
    private var ids = Set<String>()
    func insert(_ id: String) -> Bool { ids.insert(id).inserted }
    func reset(to items: [MediaItem] = []) { ids = Set(items.map(\.id)) }
}

func appendMedia(_ page: [MediaItem], to items: inout [MediaItem], by sort: MediaSort) {
    guard !page.isEmpty else { return }
    if sort == .serverDefault || sort == .random {
        items.append(contentsOf: page)
    } else {
        items = sortedMedia(page, by: sort, after: items)
    }
}

func sortedMedia(_ entries: [MediaItem], by sort: MediaSort, after existing: [MediaItem] = []) -> [MediaItem] {
    guard sort != .serverDefault, sort != .random else { return existing + entries }
    var lastPlayed: [String: Date] = [:]
    if sort == .datePlayedDescending {
        let precise = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
        let wholeSeconds = Date.ISO8601FormatStyle()
        for item in [existing, entries].joined() {
            if let raw = item.userData?.lastPlayedDate {
                lastPlayed[item.id] = (try? precise.parse(raw)) ?? (try? wholeSeconds.parse(raw))
            }
        }
    }
    func earlier(_ lhs: MediaItem, _ rhs: MediaItem) -> Bool {
        switch sort {
        case .releaseDateAscending, .releaseDateDescending:
            let left = lhs.premiereDate ?? ""
            let right = rhs.premiereDate ?? ""
            if left != right { return sort == .releaseDateAscending ? left < right : left > right }
        case .recent, .dateAddedAscending:
            let left = lhs.dateCreated ?? ""
            let right = rhs.dateCreated ?? ""
            if left != right { return sort == .dateAddedAscending ? left < right : left > right }
        case .datePlayedDescending:
            let left = lastPlayed[lhs.id] ?? .distantPast
            let right = lastPlayed[rhs.id] ?? .distantPast
            if left != right { return left > right }
        case .communityRatingDescending:
            let left = lhs.communityRating ?? 0
            let right = rhs.communityRating ?? 0
            if left != right { return left > right }
        case .criticRatingDescending:
            let left = lhs.criticRating ?? 0
            let right = rhs.criticRating ?? 0
            if left != right { return left > right }
        case .runtimeAscending, .runtimeDescending:
            let left = lhs.runtimeTicks ?? 0
            let right = rhs.runtimeTicks ?? 0
            if left != right { return sort == .runtimeAscending ? left < right : left > right }
        default: break
        }
        let comparison = lhs.name.localizedStandardCompare(rhs.name)
        if comparison == .orderedSame { return lhs.id < rhs.id }
        return sort == .nameDescending ? comparison == .orderedDescending : comparison == .orderedAscending
    }
    let page = entries.sorted(by: earlier)
    guard !existing.isEmpty else { return page }
    var merged: [MediaItem] = []
    merged.reserveCapacity(existing.count + page.count)
    var i = 0, j = 0
    while i < existing.count && j < page.count {
        if earlier(page[j], existing[i]) { merged.append(page[j]); j += 1 }
        else { merged.append(existing[i]); i += 1 }
    }
    merged.append(contentsOf: existing[i...])
    merged.append(contentsOf: page[j...])
    return merged
}
