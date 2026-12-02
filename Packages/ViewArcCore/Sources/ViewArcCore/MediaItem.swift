import Foundation

public struct MediaItem: Decodable, Identifiable, Hashable, Sendable {
    public let id: String
    public let name: String
    public let parentID: String?
    public let overview: String?
    public let productionYear: Int?
    public let runtimeTicks: Int64?
    public let video3DFormat: String?
    public let tags: [String]?
    public let primaryImageAspectRatio: Double?
    public let subtitle: String?
    public let kind: String
    public let isFolder: Bool
    public let isPlayable: Bool
    public let isFavorite: Bool
    public let isPlayed: Bool
    public let positionTicks: Int64?
    public let hasPrimaryImage: Bool
    public let primaryImageTag: String?
    public let mediaSources: [MediaSourceInfo]?

    private enum CodingKeys: String, CodingKey {
        case id = "Id", name = "Name", parentID = "ParentId", overview = "Overview"
        case productionYear = "ProductionYear", runtimeTicks = "RunTimeTicks", video3DFormat = "Video3DFormat", tags = "Tags"
        case primaryImageAspectRatio = "PrimaryImageAspectRatio", seriesName = "SeriesName"
        case type = "Type", mediaType = "MediaType", locationType = "LocationType", isFolder = "IsFolder"
        case imageTags = "ImageTags", userData = "UserData", mediaSources = "MediaSources"
    }

    public init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        id = try fields.decode(String.self, forKey: .id)
        guard !id.isEmpty, id.utf8.count <= 128 else { throw JellyfinError.invalidResponse }
        name = try fields.decodeIfPresent(String.self, forKey: .name)?.trimmingCharacters(in: .whitespacesAndNewlines)
            .nonEmpty ?? "Untitled"
        parentID = try fields.decodeIfPresent(String.self, forKey: .parentID)
        overview = try fields.decodeIfPresent(String.self, forKey: .overview)
        productionYear = try fields.decodeIfPresent(Int.self, forKey: .productionYear)
        runtimeTicks = try fields.decodeIfPresent(Int64.self, forKey: .runtimeTicks)
        video3DFormat = try fields.decodeIfPresent(String.self, forKey: .video3DFormat)
        tags = try fields.decodeIfPresent([String].self, forKey: .tags)
        primaryImageAspectRatio = try fields.decodeIfPresent(Double.self, forKey: .primaryImageAspectRatio)
        subtitle = try fields.decodeIfPresent(String.self, forKey: .seriesName)
        kind = try fields.decodeIfPresent(String.self, forKey: .type) ?? "Unknown"
        let folderKinds: Set<String> = [
            "CollectionFolder", "Folder", "UserView", "BoxSet", "Series", "Season",
            "Playlist", "PhotoAlbum", "MusicAlbum", "MusicArtist", "AggregateFolder",
        ]
        let nonVideoKinds: Set<String> = [
            "Audio", "AudioBook", "Book", "Photo", "Person", "Studio", "Genre", "MusicGenre",
            "Year", "Game", "Program", "LiveTvChannel",
        ]
        isFolder = try fields.decodeIfPresent(Bool.self, forKey: .isFolder) ?? folderKinds.contains(kind)
        let mediaType = try fields.decodeIfPresent(String.self, forKey: .mediaType)?.lowercased()
        let location = try fields.decodeIfPresent(String.self, forKey: .locationType)
        // Unknown types remain reachable. Jellyfin can omit MediaType on valid personal videos.
        let potentialVideo = mediaType == "video" || ((mediaType == nil || mediaType == "unknown" || mediaType == "")
            && !nonVideoKinds.contains(kind))
        isPlayable = !isFolder && location != "Virtual" && potentialVideo
        let userData = try fields.decodeIfPresent(UserItemData.self, forKey: .userData)
        let images = try fields.decodeIfPresent([String: String].self, forKey: .imageTags)
        primaryImageTag = (images?["Primary"]).flatMap { !$0.isEmpty && $0.utf8.count <= 256 ? $0 : nil }
        isFavorite = userData?.isFavorite ?? false
        isPlayed = userData?.played ?? false
        positionTicks = userData?.positionTicks
        hasPrimaryImage = images?["Primary"]?.isEmpty == false
        // Older or partial detail responses can omit source metadata. It is queried on demand.
        mediaSources = try? fields.decodeIfPresent([MediaSourceInfo].self, forKey: .mediaSources)
    }

    struct UserItemData: Decodable {
        let isFavorite: Bool?
        let played: Bool?
        let positionTicks: Int64?

        private enum CodingKeys: String, CodingKey {
            case isFavorite = "IsFavorite", played = "Played", positionTicks = "PlaybackPositionTicks"
        }
    }
}

public enum MediaSort: String, CaseIterable, Hashable, Sendable {
    case nameAscending
    case nameDescending
    case recent

    var query: [URLQueryItem] {
        switch self {
        case .nameAscending: [.init(name: "sortBy", value: "SortName,DateCreated"), .init(name: "sortOrder", value: "Ascending")]
        case .nameDescending: [.init(name: "sortBy", value: "SortName,DateCreated"), .init(name: "sortOrder", value: "Descending")]
        case .recent: [.init(name: "sortBy", value: "DateCreated,SortName"), .init(name: "sortOrder", value: "Descending")]
        }
    }
}

public struct MediaPage: Sendable {
    public let items: [MediaItem]
    public let nextOffset: Int?
    public let returnedCount: Int
    public let totalCount: Int?
    public let invalidItemCount: Int

    init(_ response: ItemList, offset: Int, limit: Int) throws {
        returnedCount = response.entries.count
        totalCount = response.totalCount.flatMap { $0 >= 0 ? $0 : nil }
        var seen: Set<String> = []
        let valid = response.entries.compactMap(\.item)
        invalidItemCount = returnedCount - valid.count
        items = valid.filter { seen.insert($0.id).inserted }
        let (end, overflow) = offset.addingReportingOverflow(returnedCount)
        guard !overflow else { throw JellyfinError.invalidResponse }
        if returnedCount == 0 || (totalCount.map { end >= $0 } ?? (returnedCount < limit)) {
            nextOffset = nil
        } else {
            nextOffset = end
        }
    }
}

struct ItemList: Decodable {
    let entries: [ItemEntry]
    let totalCount: Int?

    private enum CodingKeys: String, CodingKey { case entries = "Items", totalCount = "TotalRecordCount" }

    var items: [MediaItem] {
        var seen: Set<String> = []
        return entries.compactMap(\.item).filter { seen.insert($0.id).inserted }
    }
}

struct ItemEntry: Decodable {
    let item: MediaItem?

    init(from decoder: any Decoder) throws {
        // One invalid record must neither hide its siblings nor stall the next offset.
        item = try? MediaItem(from: decoder)
    }
}

private extension String {
    var nonEmpty: String? { isEmpty ? nil : self }
}
