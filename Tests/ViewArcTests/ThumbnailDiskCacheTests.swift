import UIKit
import XCTest
import ViewArcCore
@testable import ViewArc

@MainActor
final class ThumbnailDiskCacheTests: XCTestCase {
    func testOpaqueKeySeparatesAccountsItemsDimensionsAndArtworkUpdates() {
        let first = ThumbnailCacheKey(accountID: "https://private.example:/path/UserA", itemID: "PrivateItem", width: 480, artworkIdentity: "Poster1")
        XCTAssertEqual(first.digest.utf8.count, 64)
        XCTAssertFalse(first.digest.contains("PrivateItem"))
        XCTAssertNotEqual(first, ThumbnailCacheKey(accountID: "UserB", itemID: "PrivateItem", width: 480, artworkIdentity: "Poster1"))
        XCTAssertNotEqual(first, ThumbnailCacheKey(accountID: "https://private.example:/path/UserA", itemID: "PrivateItem", width: 640, artworkIdentity: "Poster1"))
        XCTAssertNotEqual(first, ThumbnailCacheKey(accountID: "https://private.example:/path/UserA", itemID: "PrivateItem", width: 480, artworkIdentity: "Poster2"))
    }

    func testDiskHitSurvivesStoreRecreationAndAlteredEntryIsRemoved() async throws {
        let folder = fixtureFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let data = png()
        let key = ThumbnailCacheKey(accountID: "account", itemID: "item", width: 100)
        let store = ThumbnailDiskCache(directory: folder)
        await store.store(data, for: key, generation: 0)
        let anotherStore = ThumbnailDiskCache(directory: folder)
        let persisted = await anotherStore.data(for: key, generation: 0)
        XCTAssertEqual(persisted, data)

        let file = folder.appendingPathComponent(key.accountDigest, isDirectory: true)
            .appendingPathComponent(key.digest + ".thumb")
        try Data("corrupt image".utf8).write(to: file, options: .atomic)
        let corrupt = await anotherStore.data(for: key, generation: 0)
        XCTAssertNil(corrupt)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    func testBoundedCacheEvictsOldEntriesAndClearRejectsStaleWork() async throws {
        let folder = fixtureFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let data = png()
        let store = ThumbnailDiskCache(directory: folder, byteLimit: data.count)
        let first = ThumbnailCacheKey(accountID: "a", itemID: "first", width: 100)
        let second = ThumbnailCacheKey(accountID: "a", itemID: "second", width: 100)
        await store.store(data, for: first, generation: 0)
        await store.store(data, for: second, generation: 0)
        let evicted = await store.data(for: first, generation: 0)
        let saved = await store.data(for: second, generation: 0)
        XCTAssertNil(evicted)
        XCTAssertNotNil(saved)
        let cleared = await store.clear(for: nil, through: 1)
        await store.store(data, for: second, generation: 0)
        let stale = await store.data(for: second, generation: 0)
        XCTAssertTrue(cleared)
        XCTAssertNil(stale)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
    }

    func testColdDiskReadsSkipInventoryAndHonorAccountClear() async throws {
        let folder = fixtureFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let data = png()
        let key = ThumbnailCacheKey(accountID: "account", itemID: "item", width: 240)
        let writer = ThumbnailDiskCache(directory: folder)
        await writer.store(data, for: key, generation: 0)
        let legacyFile = folder.appendingPathComponent(key.digest + ".thumb")
        try data.write(to: legacyFile)

        let reader = ThumbnailDiskCache(directory: folder)
        let hit = await reader.data(for: key, generation: 0)
        XCTAssertEqual(hit, data)
        XCTAssertTrue(FileManager.default.fileExists(atPath: legacyFile.path))

        let cleared = await reader.clear(for: key.accountDigest, through: 1)
        let miss = await reader.data(for: key, generation: 1)
        XCTAssertTrue(cleared)
        XCTAssertNil(miss)
        let bytes = await reader.totalBytes()
        XCTAssertEqual(bytes, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacyFile.path))
    }

    func testPrefetchUsesVisibleWidthBucketAndEvictsLeastRecentlyUsedImage() async throws {
        let folder = fixtureFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let profile = AccountProfile(server: try ServerAddress("https://jellyfin.example"), serverName: "Test",
                                     userID: "account", username: "tester")
        let account = try JellyfinAccount(profile: profile, keychainCredential: Data("test-token".utf8))
        let disk = ThumbnailDiskCache(directory: folder)
        let store = ThumbnailStore(disk: disk, memoryLimit: 1_048_576, countLimit: 2)
        let data = png()
        let items = try ["first", "second", "third"].map { id in
            let json = #"{"Id":"\#(id)","Name":"Fixture","Type":"Movie","ImageTags":{"Primary":"tag"}}"#
            return try JSONDecoder().decode(MediaItem.self, from: Data(json.utf8))
        }
        let identity = ThumbnailCacheKey.digest([ImageKind.primary.rawValue, "tag", ""])
        for item in items {
            let key = ThumbnailCacheKey(accountID: profile.id, itemID: item.id, width: 240, artworkIdentity: identity)
            await disk.store(data, for: key, generation: 0)
        }
        let client = JellyfinClient()
        await store.prefetch(client: client, account: account, items: Array(items.prefix(2)), width: 200)
        XCTAssertNotNil(store.cachedImage(for: account, item: items[0], width: 240))
        await store.prefetch(client: client, account: account, items: [items[2]], width: 200)
        XCTAssertNil(store.cachedImage(for: account, item: items[1], width: 240))
        XCTAssertNotNil(store.cachedImage(for: account, item: items[0], width: 240))
        XCTAssertNotNil(store.cachedImage(for: account, item: items[2], width: 240))
        let cleared = await store.clear(for: profile.id).value
        XCTAssertTrue(cleared)
        XCTAssertNil(store.cachedImage(for: account, item: items[0], width: 240))
        XCTAssertNil(store.cachedImage(for: account, item: items[2], width: 240))
    }

    private func fixtureFolder() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    }

    private func png() -> Data {
        UIGraphicsImageRenderer(size: CGSize(width: 2, height: 2)).pngData { context in
            UIColor.systemBlue.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 2, height: 2))
        }
    }
}
