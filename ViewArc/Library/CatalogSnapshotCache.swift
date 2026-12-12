import Foundation
import ViewArcCore

struct CatalogSnapshot<Value> {
    let value: Value
    let isFresh: Bool
}

@MainActor
final class CatalogSnapshotCache {
    enum Shelf: String, Hashable, CaseIterable, Sendable { case libraries, resume, recent, nextUp, favorites, collections }
    enum SeriesList: Hashable, Sendable { case seasons, episodes(seasonID: String?), nextUp }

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
        case series(String, SeriesList)

        var group: Group {
            switch self {
            case .shelf: .shelf
            case .directory: .directory
            case .item: .item
            case .parts: .parts
            case .series: .series
            }
        }

        var changesWithPlayback: Bool {
            switch self {
            case .directory, .series(_, .episodes), .series(_, .nextUp): true
            default: false
            }
        }
    }

    private enum Group: Equatable {
        case shelf, directory, item, parts, series

        var limits: (perAccount: Int, total: Int) {
            switch self {
            case .shelf: (6, 12)
            case .directory: (4, 12)
            case .item: (8, 16)
            case .parts: (4, 8)
            case .series: (8, 24)
            }
        }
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

    private struct ListRequest {
        let id: UUID
        let task: Task<[MediaItem], any Error>
    }

    private let clock = ContinuousClock()
    private var entries: [Key: Entry] = [:]
    private var listRequests: [Key: ListRequest] = [:]
    private let disk = ShelfDisk()
    private var diskWork: Task<Void, Never>?
    private var accountEpochs: [String: UUID] = [:]
    private var folderParents: [String: [String: String]] = [:]

    func libraryID(for item: MediaItem, account: AccountProfile) -> String? {
        let roots = Set(shelf(.libraries, for: account)?.value.map(\.id) ?? [])
        let parents = folderParents[account.id] ?? [:]
        var next = parents[item.id] ?? item.seriesID.flatMap { parents[$0] } ?? item.parentID
        var seen = Set<String>()
        while let id = next, seen.insert(id).inserted {
            if roots.contains(id) { return id }
            next = parents[id]
        }
        return nil
    }

    func rememberLibrary(_ library: String, for items: [MediaItem], account: AccountProfile) {
        for item in items {
            folderParents[account.id, default: [:]][item.id] = library
            if let series = item.seriesID { folderParents[account.id, default: [:]][series] = library }
        }
    }

    func projectionKey(for item: MediaItem, preferences: GlobalVRPreferences, account: JellyfinAccount,
                       client: JellyfinClient) async throws -> String? {
        let profile = account.profile
        guard !preferences.libraryProjection.isEmpty else { return nil }
        func key(_ id: String) -> String { GlobalVRPreferences.libraryKey(profile, library: id) }
        if let library = libraryID(for: item, account: profile) { return key(library) }
        if let parent = item.parentID, preferences.libraryProjection[key(parent)] != nil { return key(parent) }
        if let roots = shelf(.libraries, for: profile)?.value,
           !roots.contains(where: { preferences.libraryProjection[key($0.id)] != nil }) { return nil }
        let epoch = accountEpochs[AppModel.preferenceID(profile.id)]
        let ancestors = try await client.ancestorIDs(for: account, itemID: item.id)
        try Task.checkCancellation()
        guard epoch == accountEpochs[AppModel.preferenceID(profile.id)] else { return nil }
        let roots = Set(shelf(.libraries, for: profile)?.value.map(\.id) ?? [])
        guard let library = ancestors.first(where: { roots.contains($0) || preferences.libraryProjection[key($0)] != nil }) else {
            return nil
        }
        rememberLibrary(library, for: [item], account: profile)
        return key(library)
    }

    /// 只取当前账号已经载入的条目。匹配在主线程之外做，候选不参与服务器分页。
    func searchCandidates(for account: AccountProfile) -> [[MediaItem]] {
        let id = AppModel.preferenceID(account.id)
        return entries.filter { $0.key.account == id }
            .sorted { $0.value.saved > $1.value.saved }.compactMap { entry in
                let value = entry.value.value
                if let item = value as? MediaItem { return [item] }
                if let directory = value as? Directory { return directory.items }
                return value as? [MediaItem]
            }
    }

    func refreshLibraries(for account: JellyfinAccount, client: JellyfinClient) async throws -> [MediaItem] {
        try await request(.shelf(.libraries), for: account) {
            try await client.libraries(for: account)
        }
    }

    // 共用正在读取的列表。只允许发起请求的那一代写缓存。
    private func request(_ scope: Scope, for account: JellyfinAccount, force: Bool = false,
                         load: @escaping @MainActor () async throws -> [MediaItem]) async throws -> [MediaItem] {
        try Task.checkCancellation()
        let key = Key(account: AppModel.preferenceID(account.profile.id), scope: scope)
        if !force, let pending = listRequests[key] { return try await pending.task.value }
        if force { listRequests.removeValue(forKey: key)?.task.cancel() }
        let id = UUID()
        let task = Task {
            defer { if listRequests[key]?.id == id { listRequests.removeValue(forKey: key) } }
            let items = try await load()
            try Task.checkCancellation()
            guard listRequests[key]?.id == id else { throw CancellationError() }
            if case .shelf(let shelf) = scope { storeShelf(items, shelf, for: account.profile) }
            else if scope.group == .parts || items.count <= 600 { write(items, scope: scope, for: account.profile) }
            return items
        }
        listRequests[key] = ListRequest(id: id, task: task)
        return try await task.value
    }

    func cancelRequests(for account: AccountProfile, playbackOnly: Bool = false) {
        let id = AppModel.preferenceID(account.id)
        let pending = listRequests.keys.filter { $0.account == id && (!playbackOnly || $0.scope.changesWithPlayback) }
        for key in pending { listRequests.removeValue(forKey: key)?.task.cancel() }
    }

    func shelf(_ shelf: Shelf, for account: AccountProfile) -> CatalogSnapshot<[MediaItem]>? {
        read(.shelf(shelf), for: account)
    }

    func restoreShelf(_ shelf: Shelf, for account: AccountProfile) async -> CatalogSnapshot<[MediaItem]>? {
        if let snapshot = self.shelf(shelf, for: account) { return snapshot }
        let id = AppModel.preferenceID(account.id)
        let epoch = accountEpochs[id]
        await diskWork?.value
        guard !Task.isCancelled, accountEpochs[id] == epoch else { return nil }
        let items = await disk.read(shelf, accountID: id)
        guard !Task.isCancelled, accountEpochs[id] == epoch else { return nil }
        if let current = self.shelf(shelf, for: account) { return current }
        guard let items else { return nil }
        write(items, scope: .shelf(shelf), for: account)
        let key = Key(account: id, scope: .shelf(shelf))
        entries[key]?.invalidated = true
        return CatalogSnapshot(value: items, isFresh: false)
    }

    func storeShelf(_ items: [MediaItem], _ shelf: Shelf, for account: AccountProfile) {
        guard items.count <= 600 else { return }
        write(items, scope: .shelf(shelf), for: account)
        let id = AppModel.preferenceID(account.id)
        diskWork = Task(priority: .utility) { [previous = diskWork, disk] in
            await previous?.value
            await disk.store(items, shelf: shelf, accountID: id)
        }
    }

    func directory(for account: AccountProfile, parentID: String?, query: String, sort: MediaSort, filter: MediaFilter = .init())
        -> CatalogSnapshot<Directory>? {
        guard sort != .random else { return nil }
        return read(directoryScope(parentID: parentID, query: query, sort: sort, filter: filter), for: account)
    }

    func storeDirectory(_ directory: Directory, for account: AccountProfile, parentID: String?, query: String, sort: MediaSort,
                        filter: MediaFilter = .init(), additions: [MediaItem]? = nil) {
        for item in additions ?? directory.items where item.isFolder {
            if let parent = item.parentID ?? parentID {
                folderParents[account.id, default: [:]][item.id] = parent
            }
        }
        // A capped snapshot must retain the matching offset, so keep the last complete one.
        if sort != .random, directory.items.count <= 600 {
            write(directory, scope: directoryScope(parentID: parentID, query: query, sort: sort, filter: filter), for: account)
        }
    }

    func item(for account: AccountProfile, id: String) -> CatalogSnapshot<MediaItem>? {
        read(.item(AppModel.preferenceID(id)), for: account)
    }

    func storeItem(_ item: MediaItem, for account: AccountProfile) {
        write(item, scope: .item(AppModel.preferenceID(item.id)), for: account)
    }

    func seriesList(_ list: SeriesList, for account: AccountProfile, seriesID: String) -> CatalogSnapshot<[MediaItem]>? {
        read(.series(AppModel.preferenceID(seriesID), list), for: account)
    }

    func storeSeriesList(_ items: [MediaItem], _ list: SeriesList, for account: AccountProfile, seriesID: String) {
        guard items.count <= 600 else { return }
        write(items, scope: .series(AppModel.preferenceID(seriesID), list), for: account)
    }

    func refreshSeriesList(_ list: SeriesList, for account: JellyfinAccount, seriesID: String,
                           client: JellyfinClient) async throws -> [MediaItem] {
        let scope = Scope.series(AppModel.preferenceID(seriesID), list)
        return try await request(scope, for: account) {
            switch list {
            case .seasons:
                return try await client.seasons(for: account, seriesID: seriesID)
            case .episodes(let seasonID):
                return try await client.episodes(for: account, seriesID: seriesID, seasonID: seasonID)
            case .nextUp:
                return try await client.nextUp(for: account, seriesID: seriesID, limit: 1)
            }
        }
    }

    func additionalParts(for account: JellyfinAccount, itemID: String, client: JellyfinClient, force: Bool = false) async throws -> [MediaItem] {
        let scope = Scope.parts(AppModel.preferenceID(itemID))
        if !force, let cached: CatalogSnapshot<[MediaItem]> = read(scope, for: account.profile), cached.isFresh {
            return cached.value
        }
        return try await request(scope, for: account, force: force) {
            try await client.additionalParts(for: account, itemID: itemID)
        }
    }

    func invalidatePlayback(for account: AccountProfile, itemID: String, parentID: String? = nil) {
        let id = AppModel.preferenceID(account.id)
        entries[Key(account: id, scope: .shelf(.resume))]?.invalidated = true
        entries[Key(account: id, scope: .shelf(.nextUp))]?.invalidated = true
        entries[Key(account: id, scope: .shelf(.recent))]?.invalidated = true
        entries[Key(account: id, scope: .shelf(.favorites))]?.invalidated = true
        for key in entries.keys where key.account == id && key.scope.changesWithPlayback {
            entries[key]?.invalidated = true
        }
        cancelRequests(for: account, playbackOnly: true)
        for item in Set([itemID, parentID].compactMap { $0 }) {
            let itemKey = AppModel.preferenceID(item)
            entries[Key(account: id, scope: .item(itemKey))]?.invalidated = true
            let key = Key(account: id, scope: .parts(itemKey))
            entries[key]?.invalidated = true
            listRequests.removeValue(forKey: key)?.task.cancel()
        }
    }

    func remove(for account: AccountProfile) {
        let id = AppModel.preferenceID(account.id)
        accountEpochs[id] = UUID()
        folderParents[account.id] = nil
        entries = entries.filter { $0.key.account != id }
        cancelRequests(for: account)
        diskWork = Task(priority: .utility) { [previous = diskWork, disk] in
            await previous?.value
            await disk.remove(accountID: id)
        }
    }

    static func playbackSummary(_ item: MediaItem) -> Data? {
        let row = ShelfDisk.shelfRecord(item).filter {
            ["Id", "Name", "Type", "IsFolder", "MediaType", "ParentId", "RunTimeTicks",
             "SeriesId", "SeasonId", "SeriesName", "PartCount", "IndexNumber", "ParentIndexNumber",
             "ImageTags", "BackdropImageTags", "ParentBackdropItemId", "ParentBackdropImageTags"].contains($0.key)
        }
        guard let data = try? JSONSerialization.data(withJSONObject: row), data.count <= 8192 else { return nil }
        return data
    }

    private actor ShelfDisk {
        private let directory = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("ViewArcCatalog", isDirectory: true)

        func read(_ shelf: Shelf, accountID: String) -> [MediaItem]? {
            guard let url = file(shelf, accountID: accountID),
                  let data = try? Data(contentsOf: url, options: .mappedIfSafe), data.count <= 512 * 1024 else { return nil }
            return try? JSONDecoder().decode([MediaItem].self, from: data)
        }

        func store(_ items: [MediaItem], shelf: Shelf, accountID: String) {
            guard let url = file(shelf, accountID: accountID), let directory else { return }
            let records = items.prefix(48).map(Self.shelfRecord)
            let byteLimit = 512 * 1024
            guard var data = try? JSONSerialization.data(withJSONObject: records) else { return }
            if data.count > byteLimit {
                let compact = records.map { $0.filter { $0.key != "ImageBlurHashes" } }
                guard let encoded = try? JSONSerialization.data(withJSONObject: compact), encoded.count <= byteLimit else { return }
                data = encoded
            }
            do {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            } catch {
                // The in-memory snapshot remains available for this session.
            }
        }

        func remove(accountID: String) {
            for shelf in Shelf.allCases {
                if let url = file(shelf, accountID: accountID) { try? FileManager.default.removeItem(at: url) }
            }
        }

        private func file(_ shelf: Shelf, accountID: String) -> URL? {
            directory?.appendingPathComponent("\(accountID)-\(shelf.rawValue).json")
        }

        static func shelfRecord(_ item: MediaItem) -> [String: Any] {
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
            record["ParentLogoItemId"] = item.artwork.parentLogoItemID
            record["ParentLogoImageTag"] = item.artwork.parentLogoImageTag
            var hashes: [String: [String: String]] = [:]
            for image in item.images(preferred: [.backdrop, .thumb, .logo, .primary]) {
                if let hash = image.blurHash, (6...166).contains(hash.utf8.count) {
                    hashes[image.kind.rawValue, default: [:]][image.tag] = hash
                }
            }
            if !hashes.isEmpty { record["ImageBlurHashes"] = hashes }
            var userData: [String: Any] = ["IsFavorite": item.isFavorite, "Played": item.isPlayed]
            userData["PlaybackPositionTicks"] = item.positionTicks
            userData["LastPlayedDate"] = item.userData?.lastPlayedDate
            record["UserData"] = userData
            return record
        }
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
        let group = scope.group
        let limits = group.limits
        let scoped = entries.filter { $0.key.account == id && $0.key.scope.group == group }
        if scoped.count > limits.perAccount, let oldest = scoped.min(by: { $0.value.saved < $1.value.saved }) {
            entries.removeValue(forKey: oldest.key)
        }
        let grouped = entries.filter { $0.key.scope.group == group }
        if grouped.count > limits.total, let oldest = grouped.min(by: { $0.value.saved < $1.value.saved }) {
            entries.removeValue(forKey: oldest.key)
        }
    }
}
