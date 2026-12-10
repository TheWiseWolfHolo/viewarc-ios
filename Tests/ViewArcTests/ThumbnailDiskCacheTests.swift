import UIKit
import XCTest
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
