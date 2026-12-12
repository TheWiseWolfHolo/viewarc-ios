import Foundation
import XCTest
import ViewArcCore
@testable import ViewArc

final class CatalogSnapshotCacheTests: XCTestCase {
    @MainActor
    func testSavedDialogueMatchesBothLanguagesButOnlyInOwningAccount() async throws {
        let library = DialogueLibrary.shared
        let account = UUID().uuidString
        let key = ThumbnailCacheKey.digest([account, "cut"])
        let record = DialogueLibrary.Record(key: key, itemID: "movie", title: "Sample", lines: [
            .init(time: 10.25, text: "晚安\nGood night"), .init(time: 12, text: "明天见\nSee you tomorrow")
        ])
        try await library.save(record, account: account)
        let matching = try await library.search("NIGHT", account: account)
        let translated = try await library.search("晚安", account: account)
        let other = try await library.search("晚安", account: UUID().uuidString)
        XCTAssertEqual(matching.hits.first?.line.time, 10.25)
        XCTAssertEqual(translated.hits.first?.key, key)
        XCTAssertTrue(other.hits.isEmpty)
        try await library.forget(account: account)
        let removed = try await library.search("", account: account)
        XCTAssertTrue(removed.hits.isEmpty)
    }

    @MainActor
    func testSeriesListsAreScopedAndPlaybackInvalidatesOnlyProgressDependentSnapshots() throws {
        let server = try ServerAddress("https://jellyfin.example")
        let account = AccountProfile(server: server, serverName: "Test", userID: UUID().uuidString, username: "first")
        let other = AccountProfile(server: server, serverName: "Test", userID: UUID().uuidString, username: "second")
        let cache = CatalogSnapshotCache()
        let episode = try JSONDecoder().decode(MediaItem.self, from: Data(#"{"Id":"episode","Name":"Fixture","Type":"Episode"}"#.utf8))

        cache.storeSeriesList([], .seasons, for: account, seriesID: "series")
        cache.storeSeriesList([episode], .episodes(seasonID: "one"), for: account, seriesID: "series")
        cache.storeSeriesList([], .nextUp, for: account, seriesID: "series")
        cache.storeSeriesList([episode], .nextUp, for: other, seriesID: "series")
        XCTAssertEqual(cache.seriesList(.episodes(seasonID: "one"), for: account, seriesID: "series")?.value.map(\.id), ["episode"])
        XCTAssertNil(cache.seriesList(.episodes(seasonID: "two"), for: account, seriesID: "series"))
        XCTAssertNil(cache.seriesList(.episodes(seasonID: nil), for: account, seriesID: "series"))
        XCTAssertNil(cache.seriesList(.nextUp, for: account, seriesID: "another-series"))
        XCTAssertNil(cache.seriesList(.seasons, for: other, seriesID: "series"))
        XCTAssertEqual(cache.seriesList(.nextUp, for: account, seriesID: "series")?.isFresh, true)

        cache.invalidatePlayback(for: account, itemID: episode.id)
        XCTAssertEqual(cache.seriesList(.seasons, for: account, seriesID: "series")?.isFresh, true)
        XCTAssertEqual(cache.seriesList(.episodes(seasonID: "one"), for: account, seriesID: "series")?.isFresh, false)
        XCTAssertEqual(cache.seriesList(.nextUp, for: account, seriesID: "series")?.isFresh, false)
        XCTAssertEqual(cache.seriesList(.nextUp, for: other, seriesID: "series")?.isFresh, true)

        cache.remove(for: account)
        XCTAssertNil(cache.seriesList(.seasons, for: account, seriesID: "series"))
        XCTAssertNil(cache.seriesList(.nextUp, for: account, seriesID: "series"))
        XCTAssertEqual(cache.seriesList(.nextUp, for: other, seriesID: "series")?.value.map(\.id), ["episode"])
    }
}
