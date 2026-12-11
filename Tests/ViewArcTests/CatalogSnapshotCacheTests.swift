import Foundation
import XCTest
import ViewArcCore
@testable import ViewArc

final class CatalogSnapshotCacheTests: XCTestCase {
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
