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

    func testDiskHitSurvivesStoreRecreationAndCorruptEntryIsRemoved() async throws {
        let folder = fixtureFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let key = ThumbnailCacheKey(accountID: "account", itemID: "item", width: 100)
        let store = ThumbnailDiskCache(directory: folder)
        let image = await store.decodeAndStore(png(), for: key, width: 100, generation: 0)
        XCTAssertNotNil(image)
        let anotherStore = ThumbnailDiskCache(directory: folder)
        let persisted = await anotherStore.image(for: key, width: 100, generation: 0)
        XCTAssertNotNil(persisted)

        let file = folder.appendingPathComponent(key.digest + ".thumb")
        try Data("corrupt image".utf8).write(to: file, options: .atomic)
        let corrupt = await anotherStore.image(for: key, width: 100, generation: 0)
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
        _ = await store.decodeAndStore(data, for: first, width: 100, generation: 0)
        _ = await store.decodeAndStore(data, for: second, width: 100, generation: 0)
        let evicted = await store.image(for: first, width: 100, generation: 0)
        let saved = await store.image(for: second, width: 100, generation: 0)
        XCTAssertNil(evicted)
        XCTAssertNotNil(saved)
        let cleared = await store.clear(through: 1)
        let stale = await store.decodeAndStore(data, for: second, width: 100, generation: 0)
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
