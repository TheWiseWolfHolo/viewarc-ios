import Foundation
import ViewArcCore

struct CatalogSnapshot<Value> {
    let value: Value
    let isFresh: Bool
}

@MainActor
final class CatalogSnapshotCache {
    enum Shelf: String, Hashable, CaseIterable { case libraries, resume, recent, nextUp, favorites, collections }

    struct Directory {
        let items: [MediaItem]
        let offset: Int?
        let totalCount: Int?
        let invalidItemCount: Int
    }

    private enum Scope: Hashable {
        case shelf(Shelf)
        case directory(parent: String?, query: String, sort: MediaSort, filter: MediaFilter)
        case item(String)
        case parts(String)
    }

    private struct Key: Hashable {
        let account: String
        let scope: Scope
    }

    private struct Entry {
        let value: Any
        let saved: ContinuousClock.Instant
        var invalidated = false
    }

    private struct PartsRequest {
        let id: UUID
        let task: Task<[MediaItem], any Error>
    }

    private let clock = ContinuousClock()
    private var entries: [Key: Entry] = [:]
    private var partsRequests: [Key: PartsRequest] = [:]
    private let shelfDirectory = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
        .appendingPathComponent("ViewArcCatalog", isDirectory: true)

    func shelf(_ shelf: Shelf, for account: AccountProfile) -> CatalogSnapshot<[MediaItem]>? {
        if let snapshot: CatalogSnapshot<[MediaItem]> = read(.shelf(shelf), for: account) { return snapshot }
        guard let url = shelfFile(shelf, account: account),
              let data = try? Data(contentsOf: url, options: .mappedIfSafe), data.count <= 512 * 1024,
              let items = try? JSONDecoder().decode([MediaItem].self, from: data) else { return nil }
        write(items, scope: .shelf(shelf), for: account)
        let key = Key(account: AppModel.preferenceID(account.id), scope: .shelf(shelf))
        entries[key]?.invalidated = true
        return CatalogSnapshot(value: items, isFresh: false)
    }

    func storeShelf(_ items: [MediaItem], _ shelf: Shelf, for account: AccountProfile) {
        guard items.count <= 600 else { return }
        write(items, scope: .shelf(shelf), for: account)
        guard let url = shelfFile(shelf, account: account), let shelfDirectory,
              let data = try? JSONSerialization.data(withJSONObject: items.prefix(48).map(shelfRecord)),
              data.count <= 512 * 1024 else { return }
        do {
            try FileManager.default.createDirectory(at: shelfDirectory, withIntermediateDirectories: true)
            try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        } catch {
            // The in-memory snapshot is still available for this session.
        }
    }

    func directory(for account: AccountProfile, parentID: String?, query: String, sort: MediaSort, filter: MediaFilter = .init())
        -> CatalogSnapshot<Directory>? {
        read(directoryScope(parentID: parentID, query: query, sort: sort, filter: filter), for: account)
    }

    func storeDirectory(_ directory: Directory, for account: AccountProfile, parentID: String?, query: String, sort: MediaSort,
                        filter: MediaFilter = .init()) {
        // A capped snapshot must retain the matching offset, so keep the last complete one.
        if directory.items.count <= 600 {
            write(directory, scope: directoryScope(parentID: parentID, query: query, sort: sort, filter: filter), for: account)
        }
    }

    func item(for account: AccountProfile, id: String) -> CatalogSnapshot<MediaItem>? {
        read(.item(AppModel.preferenceID(id)), for: account)
    }

    func storeItem(_ item: MediaItem, for account: AccountProfile) {
        write(item, scope: .item(AppModel.preferenceID(item.id)), for: account)
    }

    func additionalParts(for account: JellyfinAccount, itemID: String, client: JellyfinClient, force: Bool = false) async throws -> [MediaItem] {
        let scope = Scope.parts(AppModel.preferenceID(itemID))
        if !force, let cached: CatalogSnapshot<[MediaItem]> = read(scope, for: account.profile), cached.isFresh {
            return cached.value
        }
        let key = Key(account: AppModel.preferenceID(account.profile.id), scope: scope)
        if let pending = partsRequests[key] { return try await pending.task.value }
        let id = UUID()
        let task = Task {
            let items = try await client.additionalParts(for: account, itemID: itemID)
            try Task.checkCancellation()
            if partsRequests[key]?.id == id { write(items, scope: scope, for: account.profile) }
            return items
        }
        partsRequests[key] = PartsRequest(id: id, task: task)
        defer { if partsRequests[key]?.id == id { partsRequests.removeValue(forKey: key) } }
        return try await task.value
    }

    func invalidatePlayback(for account: AccountProfile, itemID: String, parentID: String? = nil) {
        let id = AppModel.preferenceID(account.id)
        entries[Key(account: id, scope: .shelf(.resume))]?.invalidated = true
        entries[Key(account: id, scope: .shelf(.nextUp))]?.invalidated = true
        entries[Key(account: id, scope: .shelf(.favorites))]?.invalidated = true
        for item in Set([itemID, parentID].compactMap { $0 }) {
            let itemKey = AppModel.preferenceID(item)
            entries[Key(account: id, scope: .item(itemKey))]?.invalidated = true
            let key = Key(account: id, scope: .parts(itemKey))
            entries[key]?.invalidated = true
            partsRequests.removeValue(forKey: key)?.task.cancel()
        }
    }

    func remove(for account: AccountProfile) {
        let id = AppModel.preferenceID(account.id)
        entries = entries.filter { $0.key.account != id }
        let pending = partsRequests.keys.filter { $0.account == id }
        for key in pending { partsRequests.removeValue(forKey: key)?.task.cancel() }
        for shelf in Shelf.allCases {
            if let url = shelfFile(shelf, account: account) { try? FileManager.default.removeItem(at: url) }
        }
    }

    private func shelfFile(_ shelf: Shelf, account: AccountProfile) -> URL? {
        shelfDirectory?.appendingPathComponent("\(AppModel.preferenceID(account.id))-\(shelf.rawValue).json")
    }

    private func shelfRecord(_ item: MediaItem) -> [String: Any] {
        var record: [String: Any] = ["Id": item.id, "Name": item.name, "Type": item.kind, "IsFolder": item.isFolder]
        if item.isPlayable { record["MediaType"] = "Video" }
        else if !item.isFolder { record["LocationType"] = "Virtual" }
        record["ParentId"] = item.parentID
        record["ProductionYear"] = item.productionYear
        record["RunTimeTicks"] = item.runtimeTicks
        record["PartCount"] = item.partCount
        record["Video3DFormat"] = item.video3DFormat
        record["Width"] = item.width
        record["Height"] = item.height
        record["CommunityRating"] = item.communityRating
        record["CollectionType"] = item.collectionType
        record["SeriesId"] = item.seriesID
        record["SeasonId"] = item.seasonID
        record["IndexNumber"] = item.indexNumber
        record["ParentIndexNumber"] = item.parentIndexNumber
        record["SeriesName"] = item.subtitle
        record["Tags"] = item.tags
        record["Genres"] = item.genres
        record["PrimaryImageAspectRatio"] = item.primaryImageAspectRatio
        record["ImageTags"] = item.artwork.imageTags
        record["BackdropImageTags"] = item.artwork.backdropImageTags
        record["ParentBackdropItemId"] = item.artwork.parentBackdropItemID
        record["ParentBackdropImageTags"] = item.artwork.parentBackdropImageTags
        record["ParentThumbItemId"] = item.artwork.parentThumbItemID
        record["ParentThumbImageTag"] = item.artwork.parentThumbImageTag
        var userData: [String: Any] = ["IsFavorite": item.isFavorite, "Played": item.isPlayed]
        userData["PlaybackPositionTicks"] = item.positionTicks
        record["UserData"] = userData
        return record
    }

    private func directoryScope(parentID: String?, query: String, sort: MediaSort, filter: MediaFilter) -> Scope {
        .directory(parent: parentID.map(AppModel.preferenceID), query: AppModel.preferenceID(query), sort: sort, filter: filter)
    }

    private func read<Value>(_ scope: Scope, for account: AccountProfile) -> CatalogSnapshot<Value>? {
        let key = Key(account: AppModel.preferenceID(account.id), scope: scope)
        guard let entry = entries[key], let value = entry.value as? Value else { return nil }
        return CatalogSnapshot(value: value, isFresh: !entry.invalidated && entry.saved.duration(to: clock.now) < .seconds(120))
    }

    private func write<Value>(_ value: Value, scope: Scope, for account: AccountProfile) {
        let id = AppModel.preferenceID(account.id)
        entries[Key(account: id, scope: scope)] = Entry(value: value, saved: clock.now)
        let scoped = entries.filter { $0.key.account == id }
        if scoped.count > 16, let oldest = scoped.min(by: { $0.value.saved < $1.value.saved }) {
            entries.removeValue(forKey: oldest.key)
        }
        if entries.count > 48, let oldest = entries.min(by: { $0.value.saved < $1.value.saved }) {
            entries.removeValue(forKey: oldest.key)
        }
    }
}
