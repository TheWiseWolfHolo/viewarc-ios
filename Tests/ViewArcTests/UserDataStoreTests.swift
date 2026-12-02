import Foundation
import XCTest
import ViewArcCore
@testable import ViewArc

final class UserDataStoreTests: XCTestCase {
    @MainActor
    func testOptimisticValueRevertsOnFailureAndRejectsOverlappingWrites() throws {
        let account = try makeAccount("one")
        let item = try makeItem()
        let store = UserDataStore()
        let change = try XCTUnwrap(store.begin(.favorite, value: true, item: item.id, account: account.profile.id))
        XCTAssertTrue(store.value(.favorite, item: item, account: account))
        XCTAssertNil(store.begin(.favorite, value: false, item: item.id, account: account.profile.id))

        store.finish(change, value: nil)
        XCTAssertFalse(store.value(.favorite, item: item, account: account))
        let retry = try XCTUnwrap(store.begin(.favorite, value: true, item: item.id, account: account.profile.id))
        store.finish(retry, value: true)
        store.finish(change, value: false)
        XCTAssertTrue(store.value(.favorite, item: item, account: account))
    }

    @MainActor
    func testWatchRefreshAndAccountRemovalKeepOtherStateIsolated() throws {
        let account = try makeAccount("one")
        let other = try makeAccount("two")
        let item = try makeItem()
        let store = UserDataStore()
        let watch = try XCTUnwrap(store.begin(.watched, value: true, item: item.id, account: account.profile.id))
        let favorite = try XCTUnwrap(store.begin(.favorite, value: true, item: item.id, account: account.profile.id))
        store.invalidateWatched(item: item.id, account: account.profile.id)
        XCTAssertTrue(store.value(.watched, item: item, account: account))
        XCTAssertFalse(store.value(.watched, item: item, account: other))

        store.finish(watch, value: true)
        store.invalidateWatched(item: item.id, account: account.profile.id)
        XCTAssertFalse(store.value(.watched, item: item, account: account))
        XCTAssertTrue(store.value(.favorite, item: item, account: account))

        store.remove(account: account.profile.id)
        store.finish(favorite, value: true)
        XCTAssertFalse(store.value(.favorite, item: item, account: account))
    }

    @MainActor
    func testOldSnapshotCannotUndoFinishedMutationButFreshSnapshotReconciles() throws {
        let account = try makeAccount("one")
        let item = try JSONDecoder().decode(MediaItem.self, from: Data(
            #"{"Id":"movie","UserData":{"IsFavorite":false,"PlaybackPositionTicks":100}}"#.utf8
        ))
        let store = UserDataStore()
        let beforeWrite = store.revision
        let write = try XCTUnwrap(store.begin(.favorite, value: true, item: item.id, account: account.profile.id))
        store.reconcile(item, account: account, since: store.revision)
        XCTAssertTrue(store.isPending(.favorite, item: item, account: account))
        store.finish(write, value: true)
        store.reconcile(item, account: account, since: beforeWrite)
        XCTAssertTrue(store.value(.favorite, item: item, account: account))
        store.reconcile(item, account: account, since: store.revision)
        XCTAssertFalse(store.value(.favorite, item: item, account: account))

        store.recordPlaybackPosition(900, itemID: item.id, account: account)
        store.reconcile(item, account: account, since: store.revision)
        XCTAssertEqual(store.positionTicks(for: item, account: account), 900)
        let beforeReport = store.revision
        store.confirmPlaybackPosition(itemID: item.id, account: account)
        store.reconcile(item, account: account, since: beforeReport)
        XCTAssertEqual(store.positionTicks(for: item, account: account), 900)
        store.reconcile(item, account: account, since: store.revision)
        XCTAssertEqual(store.positionTicks(for: item, account: account), 100)
    }

    private func makeAccount(_ id: String) throws -> JellyfinAccount {
        let profile = AccountProfile(server: try ServerAddress("https://jellyfin.example"), serverName: "Jellyfin", userID: id, username: id)
        return try JellyfinAccount(profile: profile, keychainCredential: Data("fixture-token".utf8))
    }

    private func makeItem() throws -> MediaItem {
        try JSONDecoder().decode(MediaItem.self, from: Data(#"{"Id":"movie","Name":"Movie","Type":"Movie"}"#.utf8))
    }
}
