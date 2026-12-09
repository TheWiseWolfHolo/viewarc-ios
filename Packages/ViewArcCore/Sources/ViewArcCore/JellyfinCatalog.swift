import Foundation

public struct MediaFilter: Hashable, Sendable {
    public enum PlayState: String, Hashable, Sendable, CaseIterable {
        case unplayed = "IsUnplayed", played = "IsPlayed", resumable = "IsResumable"
    }

    public var playState: PlayState?
    public var isFavorite: Bool?
    public var is4K: Bool?
    public var is3D: Bool?
    public var hasSubtitles: Bool?
    public var genres: [String]
    public var tags: [String]
    public var years: [Int]
    public var studios: [String]
    public var officialRatings: [String]
    public var includeItemTypes: [String]
    public var personIDs: [String]
    public var recursive: Bool?
    public var nameStartsWithOrGreater: String?

    public init(playState: PlayState? = nil, isFavorite: Bool? = nil, is4K: Bool? = nil, is3D: Bool? = nil,
                hasSubtitles: Bool? = nil, genres: [String] = [], tags: [String] = [], years: [Int] = [],
                studios: [String] = [], officialRatings: [String] = [], includeItemTypes: [String] = [],
                personIDs: [String] = [], recursive: Bool? = nil, nameStartsWithOrGreater: String? = nil) {
        self.playState = playState
        self.isFavorite = isFavorite
        self.is4K = is4K
        self.is3D = is3D
        self.hasSubtitles = hasSubtitles
        self.genres = genres
        self.tags = tags
        self.years = years
        self.studios = studios
        self.officialRatings = officialRatings
        self.includeItemTypes = includeItemTypes
        self.personIDs = personIDs
        self.recursive = recursive
        self.nameStartsWithOrGreater = nameStartsWithOrGreater
    }

    var query: [URLQueryItem] {
        var result: [URLQueryItem] = []
        func add(_ name: String, _ value: String?) {
            if let value, !value.isEmpty { result.append(.init(name: name, value: value)) }
        }
        add("filters", playState?.rawValue)
        add("isFavorite", isFavorite.map { String($0) })
        add("is4K", is4K.map { String($0) })
        add("is3D", is3D.map { String($0) })
        add("hasSubtitles", hasSubtitles.map { String($0) })
        add("genres", genres.joined(separator: "|"))
        add("tags", tags.joined(separator: "|"))
        add("years", years.map(String.init).joined(separator: ","))
        add("studios", studios.joined(separator: "|"))
        add("officialRatings", officialRatings.joined(separator: "|"))
        add("includeItemTypes", includeItemTypes.joined(separator: ","))
        add("personIds", personIDs.joined(separator: ","))
        add("nameStartsWithOrGreater", nameStartsWithOrGreater)
        return result
    }
}

public struct LibraryFilters: Decodable, Hashable, Sendable {
    public let genres: [MediaNamedItem]
    public var tags: [String] { facets.tags ?? [] }
    public var years: [Int] { facets.years ?? [] }
    public var officialRatings: [String] { facets.officialRatings ?? [] }
    fileprivate var facets: LibraryFilterFacets
    private enum CodingKeys: String, CodingKey { case genres = "Genres", tags = "Tags", years = "Years", officialRatings = "OfficialRatings" }

    public init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        genres = try fields.decodeIfPresent([MediaNamedItem].self, forKey: .genres) ?? []
        facets = try LibraryFilterFacets(from: decoder)
    }
}

fileprivate struct LibraryFilterFacets: Decodable, Hashable, Sendable {
    var tags: [String]?
    var years: [Int]?
    var officialRatings: [String]?
    private enum CodingKeys: String, CodingKey { case tags = "Tags", years = "Years", officialRatings = "OfficialRatings" }

    var isComplete: Bool { tags != nil && years != nil && officialRatings != nil }
}

public struct SearchHint: Decodable, Identifiable, Hashable, Sendable {
    public let id: String
    public let name: String
    public let kind: String
    public let productionYear: Int?
    public let isFolder: Bool?
    public let primaryImageTag: String?
    public let seriesName: String?
    public let matchedTerm: String?

    private enum CodingKeys: String, CodingKey {
        case id = "Id", itemID = "ItemId", name = "Name", kind = "Type", productionYear = "ProductionYear"
        case isFolder = "IsFolder", primaryImageTag = "PrimaryImageTag", seriesName = "Series", matchedTerm = "MatchedTerm"
    }

    public init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        // ItemId is the legacy name. New Jellyfin releases return Id.
        id = try fields.decodeIfPresent(String.self, forKey: .id) ?? fields.decode(String.self, forKey: .itemID)
        name = try fields.decode(String.self, forKey: .name)
        kind = try fields.decodeIfPresent(String.self, forKey: .kind) ?? "Unknown"
        productionYear = try fields.decodeIfPresent(Int.self, forKey: .productionYear)
        isFolder = try fields.decodeIfPresent(Bool.self, forKey: .isFolder)
        primaryImageTag = try fields.decodeIfPresent(String.self, forKey: .primaryImageTag)
        seriesName = try fields.decodeIfPresent(String.self, forKey: .seriesName)
        matchedTerm = try fields.decodeIfPresent(String.self, forKey: .matchedTerm)
    }
}

public struct MediaSegment: Decodable, Identifiable, Hashable, Sendable {
    public let id: String
    public let kind: String
    public let startTicks: Int64
    public let endTicks: Int64

    private enum CodingKeys: String, CodingKey {
        case id = "Id", kind = "Type", startTicks = "StartTicks", endTicks = "EndTicks"
    }
}

private struct MediaSegmentList: Decodable {
    let items: [MediaSegment]
    private enum CodingKeys: String, CodingKey { case items = "Items" }
}

private struct SearchHintList: Decodable {
    let hints: [SearchHint]
    private enum CodingKeys: String, CodingKey { case hints = "SearchHints" }
}

public extension JellyfinClient {
    func nextUp(for account: JellyfinAccount, seriesID: String? = nil, limit: Int = 24) async throws -> [MediaItem] {
        var query = Self.itemFields + [
            try Self.limitParameter(limit), .init(name: "enableTotalRecordCount", value: "false"),
        ]
        if let seriesID, !seriesID.isEmpty {
            query.append(.init(name: "seriesId", value: seriesID))
        }
        let response: ItemList = try await groupedCall(["Shows", "NextUp"], account: account, query: query)
        return response.items
    }

    func favorites(for account: JellyfinAccount, limit: Int = 24) async throws -> [MediaItem] {
        try await items(for: account, sort: .nameAscending, filter: .init(isFavorite: true, recursive: true), limit: limit).items
    }

    func recentlyPlayed(for account: JellyfinAccount, limit: Int = 24) async throws -> [MediaItem] {
        try await items(for: account, sort: .datePlayedDescending,
                        filter: .init(playState: .played, includeItemTypes: ["Movie", "Episode", "Video", "MusicVideo"],
                                      recursive: true), limit: limit).items
    }

    @discardableResult
    func setPlayed(for account: JellyfinAccount, itemID: String, isPlayed: Bool) async throws -> UserItemData {
        try await groupedCall(["UserPlayedItems", itemID], account: account,
                              method: isPlayed ? "POST" : "DELETE", byteLimit: 64 * 1024)
    }

    @discardableResult
    func setFavorite(for account: JellyfinAccount, itemID: String, isFavorite: Bool) async throws -> UserItemData {
        try await groupedCall(["UserFavoriteItems", itemID], account: account,
                              method: isFavorite ? "POST" : "DELETE", byteLimit: 64 * 1024)
    }

    func additionalParts(for account: JellyfinAccount, itemID: String) async throws -> [MediaItem] {
        // Some Jellyfin versions use fixed DTO fields here. The player inherits the parent's
        // projection/catalog context when a server omits these fields from a part.
        let query = Self.itemFields.map { parameter in
            parameter.name == "fields"
                ? URLQueryItem(name: parameter.name, value: (parameter.value ?? "") + ",Path")
                : parameter
        }
        let response: ItemList = try await groupedCall(["Videos", itemID, "AdditionalParts"], account: account, query: query)
        return response.items
    }

    func seasons(for account: JellyfinAccount, seriesID: String) async throws -> [MediaItem] {
        let response: ItemList = try await groupedCall(["Shows", seriesID, "Seasons"], account: account, query: Self.itemFields)
        return response.items
    }

    func episodes(for account: JellyfinAccount, seriesID: String, seasonID: String? = nil) async throws -> [MediaItem] {
        var query = Self.itemFields
        if let seasonID { query.append(.init(name: "seasonId", value: seasonID)) }
        let response: ItemList = try await groupedCall(["Shows", seriesID, "Episodes"], account: account,
                                                        query: query, byteLimit: 8 * 1024 * 1024)
        return response.items
    }

    func similar(for account: JellyfinAccount, itemID: String, limit: Int = 16) async throws -> [MediaItem] {
        let response: ItemList = try await groupedCall(["Items", itemID, "Similar"], account: account,
                                                        query: Self.itemFields + [try Self.limitParameter(limit)])
        return response.items
    }

    func specialFeatures(for account: JellyfinAccount, itemID: String) async throws -> [MediaItem] {
        let response: [ItemEntry] = try await groupedCall(["Items", itemID, "SpecialFeatures"], account: account)
        return response.compactMap(\.item)
    }

    func mediaSegments(for account: JellyfinAccount, itemID: String) async throws -> [MediaSegment] {
        do {
            let response: MediaSegmentList = try await groupedCall(["MediaSegments", itemID], account: account)
            return response.items.filter { $0.startTicks >= 0 && $0.endTicks > $0.startTicks }
        } catch JellyfinError.notFound {
            // Older Jellyfin servers do not expose MediaSegments.
            return []
        }
    }

    func filters(for account: JellyfinAccount, parentID: String? = nil) async throws -> LibraryFilters {
        let query = parentID.map { [URLQueryItem(name: "parentId", value: $0)] } ?? []
        var filters: LibraryFilters = try await groupedCall(["Items", "Filters2"], account: account, query: query)
        // Jellyfin 10.11 serves genres with IDs in Filters2 and the other facets in Filters.
        if !filters.facets.isComplete {
            do {
                let extra: LibraryFilterFacets = try await groupedCall(["Items", "Filters"], account: account, query: query)
                filters.facets.tags = filters.facets.tags ?? extra.tags
                filters.facets.years = filters.facets.years ?? extra.years
                filters.facets.officialRatings = filters.facets.officialRatings ?? extra.officialRatings
            } catch is CancellationError {
                throw CancellationError()
            } catch JellyfinError.sessionExpired {
                throw JellyfinError.sessionExpired
            } catch {
                try Task.checkCancellation()
            }
        }
        return filters
    }

    func genres(for account: JellyfinAccount, parentID: String? = nil) async throws -> [MediaItem] {
        try await itemCategories(["Genres"], account: account, parentID: parentID)
    }

    func studios(for account: JellyfinAccount, parentID: String? = nil) async throws -> [MediaItem] {
        try await itemCategories(["Studios"], account: account, parentID: parentID)
    }

    func persons(for account: JellyfinAccount, query: String, limit: Int = 24) async throws -> [MediaItem] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { return [] }
        guard term.utf8.count <= 1_024 else { throw JellyfinError.invalidResponse }
        let response: ItemList = try await groupedCall(["Persons"], account: account, query: Self.itemFields + [
            .init(name: "searchTerm", value: term), try Self.limitParameter(limit),
        ])
        return response.items
    }

    func personPage(for account: JellyfinAccount, query: String = "", parentID: String? = nil,
                    actorsOnly: Bool = true, favoritesOnly: Bool = false, fromLetter: String? = nil,
                    sort: MediaSort = .nameAscending, offset: Int = 0, limit: Int = 48,
                    supportsScopedPaging: Bool) async throws -> MediaPage {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard offset >= 0, (1...200).contains(limit), term.utf8.count <= 1_024 else { throw JellyfinError.invalidResponse }
        let (end, overflow) = offset.addingReportingOverflow(limit)
        guard !overflow else { throw JellyfinError.invalidResponse }
        var parameters = Self.itemFields
        if !term.isEmpty { parameters.append(.init(name: "searchTerm", value: term)) }
        if actorsOnly { parameters.append(.init(name: "personTypes", value: "Actor")) }
        if favoritesOnly { parameters.append(.init(name: "isFavorite", value: "true")) }
        if supportsScopedPaging {
            if let parentID { parameters.append(.init(name: "parentId", value: parentID)) }
            if let fromLetter { parameters.append(.init(name: "nameStartsWithOrGreater", value: fromLetter)) }
            parameters += [
                .init(name: "startIndex", value: String(offset)),
                .init(name: "limit", value: String(limit)),
                .init(name: "enableTotalRecordCount", value: "true"),
            ]
            parameters += sort.query
            let raw: ItemList = try await groupedCall(["Persons"], account: account, query: parameters, byteLimit: 8 * 1024 * 1024)
            let page = try MediaPage(raw, offset: offset, limit: limit)
            if sort == .random { return MediaPage(items: page.items.shuffled(), nextOffset: nil, totalCount: page.totalCount) }
            return page
        }
        // Jellyfin 10.11 does not apply an offset to /Persons. A growing prefix preserves actor-role filtering.
        guard parentID == nil else { throw JellyfinError.invalidResponse }
        guard offset < 2_000 else { return MediaPage(items: [], nextOffset: nil, totalCount: nil) }
        let needsNameSelection = fromLetter != nil || sort == .nameDescending || sort == .random
        var requested = needsNameSelection ? 2_000 : min(2_000, end)
        var entries: [MediaItem]
        var exhausted: Bool
        repeat {
            let query = parameters + [.init(name: "limit", value: String(requested))]
            let raw: ItemList = try await groupedCall(["Persons"], account: account, query: query, byteLimit: 8 * 1024 * 1024)
            entries = raw.items
            exhausted = raw.entries.count < requested
            // Offsets count valid unique people. Grow the raw prefix when rows were discarded.
            if exhausted || entries.count >= end || requested == 2_000 { break }
            requested = min(2_000, requested * 2)
        } while true
        entries = entries.filter { person in
            guard let fromLetter else { return true }
            return person.name.localizedStandardCompare(fromLetter) != .orderedAscending
        }
        let ordered: [MediaItem]
        switch sort {
        case .nameDescending: ordered = entries.sorted {
            let order = $0.name.localizedStandardCompare($1.name)
            return order == .orderedSame ? $0.id < $1.id : order == .orderedDescending
        }
        case .random: ordered = entries.shuffled()
        default: ordered = entries
        }
        let page = Array(ordered.dropFirst(offset).prefix(limit))
        let consumed = offset + page.count
        let hasMore = consumed < ordered.count || (!exhausted && requested < 2_000)
        let next = sort != .random && !page.isEmpty && hasMore ? consumed : nil
        return MediaPage(items: page, nextOffset: next, totalCount: exhausted ? ordered.count : nil)
    }

    func searchHints(for account: JellyfinAccount, query: String, limit: Int = 16) async throws -> [SearchHint] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { return [] }
        guard term.utf8.count <= 1_024 else { throw JellyfinError.invalidResponse }
        let response: SearchHintList = try await groupedCall(["Search", "Hints"], account: account, query: [
            .init(name: "searchTerm", value: term), try Self.limitParameter(limit),
        ], byteLimit: 512 * 1024)
        var seen: Set<String> = []
        return response.hints.filter { !$0.id.isEmpty && seen.insert($0.id).inserted }
    }

    func logout(account: JellyfinAccount) async throws {
        try await perform(["Sessions", "Logout"], account: account, method: "POST")
    }
}

extension JellyfinClient {
    static func limitParameter(_ limit: Int) throws -> URLQueryItem {
        guard (1...200).contains(limit) else { throw JellyfinError.invalidResponse }
        return .init(name: "limit", value: String(limit))
    }

    private func itemCategories(_ path: [String], account: JellyfinAccount, parentID: String?) async throws -> [MediaItem] {
        var query = Self.itemFields
        if let parentID { query.append(.init(name: "parentId", value: parentID)) }
        let response: ItemList = try await groupedCall(path, account: account, query: query)
        return response.items
    }
}
