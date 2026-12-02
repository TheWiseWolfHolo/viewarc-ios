public protocol MediaSourceProvider: Sendable {
    func items(parentID: String?, query: String?, sort: MediaSort, offset: Int, limit: Int) async throws -> MediaPage
    func item(id: String) async throws -> MediaItem
    func playback(itemID: String, sourceID: String?, allowTranscode: Bool) async throws -> PlaybackRoute
}

public struct JellyfinMediaSource: MediaSourceProvider {
    public let client: JellyfinClient
    public let account: JellyfinAccount

    public init(client: JellyfinClient, account: JellyfinAccount) {
        self.client = client
        self.account = account
    }

    public func items(parentID: String?, query: String?, sort: MediaSort, offset: Int, limit: Int) async throws -> MediaPage {
        try await client.items(for: account, parentID: parentID, query: query, sort: sort, offset: offset, limit: limit)
    }

    public func item(id: String) async throws -> MediaItem {
        try await client.item(for: account, id: id)
    }

    public func playback(itemID: String, sourceID: String?, allowTranscode: Bool) async throws -> PlaybackRoute {
        let info = try await client.playbackInfo(for: account, itemID: itemID, sourceID: sourceID)
        do {
            return try client.playbackRoute(for: account, itemID: itemID, info: info, sourceID: sourceID)
        } catch JellyfinError.transcodingRequired where allowTranscode {
            let fallback = try await client.playbackInfo(for: account, itemID: itemID, sourceID: sourceID,
                                                         forceCompatibility: true)
            return try client.playbackRoute(for: account, itemID: itemID, info: fallback, sourceID: sourceID,
                                            allowTranscode: true, excludingModes: [.directPlay, .remux])
        }
    }
}
