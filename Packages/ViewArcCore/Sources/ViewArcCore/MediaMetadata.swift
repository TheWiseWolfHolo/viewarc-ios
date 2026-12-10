import Foundation

public struct UserItemData: Decodable, Hashable, Sendable {
    public let isFavorite: Bool?
    public let played: Bool?
    public let positionTicks: Int64?
    public let unplayedItemCount: Int?
    public let lastPlayedDate: String?

    private enum CodingKeys: String, CodingKey {
        case isFavorite = "IsFavorite", played = "Played", positionTicks = "PlaybackPositionTicks"
        case unplayedItemCount = "UnplayedItemCount", lastPlayedDate = "LastPlayedDate"
    }
}

public struct MediaNamedItem: Decodable, Identifiable, Hashable, Sendable {
    public let id: String
    public let name: String

    private enum CodingKeys: String, CodingKey { case id = "Id", name = "Name" }
}

public struct MediaPerson: Decodable, Identifiable, Hashable, Sendable {
    public let id: String
    public let name: String
    public let role: String?
    public let kind: String?
    public let primaryImageTag: String?

    private enum CodingKeys: String, CodingKey {
        case id = "Id", name = "Name", role = "Role", kind = "Type", primaryImageTag = "PrimaryImageTag"
    }
}

public struct MediaChapter: Decodable, Identifiable, Hashable, Sendable {
    public let name: String?
    public let startPositionTicks: Int64
    public let imageTag: String?
    public var id: Int64 { startPositionTicks }

    private enum CodingKeys: String, CodingKey {
        case name = "Name", startPositionTicks = "StartPositionTicks", imageTag = "ImageTag"
    }
}

public struct TrickplayInfo: Decodable, Hashable, Sendable {
    public let width: Int
    public let height: Int
    public let tileWidth: Int
    public let tileHeight: Int
    public let thumbnailCount: Int
    public let interval: Int

    private enum CodingKeys: String, CodingKey {
        case width = "Width", height = "Height", tileWidth = "TileWidth", tileHeight = "TileHeight"
        case thumbnailCount = "ThumbnailCount", interval = "Interval"
    }
}

public struct MediaExternalLink: Decodable, Hashable, Sendable {
    public let name: String?
    public let url: String?

    private enum CodingKeys: String, CodingKey { case name = "Name", url = "Url" }
}

public struct MediaMetadata: Decodable, Hashable, Sendable {
    public let collectionType: String?
    public let originalTitle: String?
    public let taglines: [String]?
    public let premiereDate: String?
    public let birthDate: String?
    public let birthPlace: String?
    public let productionLocations: [String]?
    public let width: Int?
    public let height: Int?
    public let hasSubtitles: Bool?
    public let dateCreated: String?
    public let officialRating: String?
    public let communityRating: Double?
    public let criticRating: Double?
    public let partCount: Int?
    public let childCount: Int?
    public let recursiveItemCount: Int?
    public let localTrailerCount: Int?
    public let specialFeatureCount: Int?
    public let seriesID: String?
    public let seasonID: String?
    public let indexNumber: Int?
    public let parentIndexNumber: Int?
    public let genres: [String]?
    public let genreItems: [MediaNamedItem]?
    public let studios: [MediaNamedItem]?
    public let people: [MediaPerson]?
    public let chapters: [MediaChapter]?
    public let trickplay: [String: [Int: TrickplayInfo]]?
    public let externalURLs: [MediaExternalLink]?

    private enum CodingKeys: String, CodingKey {
        case collectionType = "CollectionType", originalTitle = "OriginalTitle", taglines = "Taglines"
        case premiereDate = "PremiereDate", dateCreated = "DateCreated", officialRating = "OfficialRating"
        case birthDate = "BirthDate", birthPlace = "BirthPlace", productionLocations = "ProductionLocations"
        case width = "Width", height = "Height", hasSubtitles = "HasSubtitles"
        case communityRating = "CommunityRating", criticRating = "CriticRating"
        case partCount = "PartCount", childCount = "ChildCount", recursiveItemCount = "RecursiveItemCount"
        case localTrailerCount = "LocalTrailerCount", specialFeatureCount = "SpecialFeatureCount"
        case seriesID = "SeriesId", seasonID = "SeasonId", indexNumber = "IndexNumber", parentIndexNumber = "ParentIndexNumber"
        case genres = "Genres", genreItems = "GenreItems", studios = "Studios", people = "People"
        case chapters = "Chapters", trickplay = "Trickplay", externalURLs = "ExternalUrls"
    }
}

public enum ImageKind: String, Hashable, Sendable {
    case primary = "Primary", backdrop = "Backdrop", thumb = "Thumb", logo = "Logo", chapter = "Chapter"
}

public struct ImageReference: Hashable, Sendable {
    public let itemID: String
    public let kind: ImageKind
    public let tag: String
    public let index: Int?
    public let blurHash: String?

    public init(itemID: String, kind: ImageKind, tag: String, index: Int? = nil, blurHash: String? = nil) {
        self.itemID = itemID
        self.kind = kind
        self.tag = tag
        self.index = index
        self.blurHash = blurHash
    }
}

public struct MediaImages: Decodable, Hashable, Sendable {
    public let imageTags: [String: String]?
    public let backdropImageTags: [String]?
    public let parentBackdropItemID: String?
    public let parentBackdropImageTags: [String]?
    public let parentThumbItemID: String?
    public let parentThumbImageTag: String?
    public let parentLogoItemID: String?
    public let parentLogoImageTag: String?
    public let blurHashes: [String: [String: String]]?

    private enum CodingKeys: String, CodingKey {
        case imageTags = "ImageTags", backdropImageTags = "BackdropImageTags"
        case parentBackdropItemID = "ParentBackdropItemId", parentBackdropImageTags = "ParentBackdropImageTags"
        case parentThumbItemID = "ParentThumbItemId", parentThumbImageTag = "ParentThumbImageTag"
        case parentLogoItemID = "ParentLogoItemId", parentLogoImageTag = "ParentLogoImageTag"
        case blurHashes = "ImageBlurHashes"
    }
}

extension MediaMetadata {
    init(localSource: MediaSourceInfo) {
        let video = localSource.videoStream
        self.init(collectionType: nil, originalTitle: nil, taglines: nil, premiereDate: nil,
                  birthDate: nil, birthPlace: nil, productionLocations: nil, width: video?.width, height: video?.height,
                  hasSubtitles: !localSource.subtitleStreams.isEmpty, dateCreated: nil, officialRating: nil,
                  communityRating: nil, criticRating: nil, partCount: nil, childCount: nil, recursiveItemCount: nil,
                  localTrailerCount: nil, specialFeatureCount: nil, seriesID: nil, seasonID: nil, indexNumber: nil,
                  parentIndexNumber: nil, genres: nil, genreItems: nil, studios: nil, people: nil, chapters: nil,
                  trickplay: nil, externalURLs: nil)
    }
}

extension MediaImages {
    static let empty = Self(imageTags: nil, backdropImageTags: nil, parentBackdropItemID: nil,
                            parentBackdropImageTags: nil, parentThumbItemID: nil, parentThumbImageTag: nil,
                            parentLogoItemID: nil, parentLogoImageTag: nil, blurHashes: nil)
}

public extension MediaItem {
    var collectionType: String? { details.collectionType }
    var originalTitle: String? { details.originalTitle }
    var taglines: [String] { details.taglines ?? [] }
    var premiereDate: String? { details.premiereDate }
    var birthDate: String? { details.birthDate ?? details.premiereDate }
    var birthPlace: String? { details.birthPlace ?? details.productionLocations?.first }
    var width: Int? { details.width }
    var height: Int? { details.height }
    var dateCreated: String? { details.dateCreated }
    var officialRating: String? { details.officialRating }
    var communityRating: Double? { details.communityRating }
    var criticRating: Double? { details.criticRating }
    var partCount: Int? { details.partCount }
    var childCount: Int? { details.childCount }
    var recursiveItemCount: Int? { details.recursiveItemCount }
    var localTrailerCount: Int? { details.localTrailerCount }
    var specialFeatureCount: Int? { details.specialFeatureCount }
    var seriesID: String? { details.seriesID }
    var seasonID: String? { details.seasonID }
    var indexNumber: Int? { details.indexNumber }
    var parentIndexNumber: Int? { details.parentIndexNumber }
    var unplayedItemCount: Int? { userData?.unplayedItemCount }
    var genres: [String] { details.genres ?? [] }
    var genreItems: [MediaNamedItem] { details.genreItems ?? [] }
    var studios: [MediaNamedItem] { details.studios ?? [] }
    var people: [MediaPerson] { details.people ?? [] }
    var chapters: [MediaChapter] { details.chapters ?? [] }
    var trickplay: [String: [Int: TrickplayInfo]] { details.trickplay ?? [:] }
    var externalURLs: [MediaExternalLink] { details.externalURLs ?? [] }

    func images(preferred: [ImageKind]) -> [ImageReference] {
        func reference(_ kind: ImageKind, _ owner: String?, _ tag: String?, index: Int? = nil) -> ImageReference? {
            guard let owner, let tag, !tag.isEmpty, tag.utf8.count <= 256 else { return nil }
            return ImageReference(itemID: owner, kind: kind, tag: tag, index: index,
                                  blurHash: artwork.blurHashes?[kind.rawValue]?[tag])
        }
        var result: [ImageReference] = []
        var inherited: [ImageReference] = []
        for kind in preferred {
            if kind == .primary {
                result += inherited
                inherited.removeAll(keepingCapacity: true)
            }
            let own: ImageReference? = switch kind {
            case .backdrop: reference(kind, id, artwork.backdropImageTags?.first, index: 0)
            case .chapter: nil
            default: reference(kind, id, artwork.imageTags?[kind.rawValue])
            }
            if let own { result.append(own) }
            let parent: ImageReference? = switch kind {
            case .thumb: reference(kind, artwork.parentThumbItemID, artwork.parentThumbImageTag)
            case .backdrop: reference(kind, artwork.parentBackdropItemID, artwork.parentBackdropImageTags?.first, index: 0)
            case .logo: reference(kind, artwork.parentLogoItemID, artwork.parentLogoImageTag)
            default: nil
            }
            if let parent { inherited.append(parent) }
        }
        var seen: Set<ImageReference> = []
        return (result + inherited).filter { seen.insert($0).inserted }
    }
}
