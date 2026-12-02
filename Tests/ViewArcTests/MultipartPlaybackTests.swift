import Foundation
import XCTest
import ViewArcCore
@testable import ViewArc

final class MultipartPlaybackTests: XCTestCase {
    func testPartKeepsItsIdentityAndInheritsContext() throws {
        let main = try item(#"{"Id":"main","Name":"母片 VR180","PartCount":2,"Tags":["shared","parent"],"Genres":["父类型"]}"#)
        let child = try item(#"{"Id":"child","Name":"untranslated-name","SeriesName":"第二片段","Tags":["shared","child"],"Genres":["类型"],"UserData":{"PlaybackPositionTicks":30000000}}"#)
        let parts = PlaybackQueueItem.parts(main: main, sourceID: "version", partsItemID: "version", additional: [child, child])
        XCTAssertEqual(parts.map(\.id), ["main", "child"])
        XCTAssertEqual(parts.map(\.title), ["母片 VR180", "母片 VR180"])
        XCTAssertEqual(parts[0].sourceID, "version")
        XCTAssertNil(parts[1].sourceID)
        XCTAssertEqual(parts[1].resumeSeconds, 3)

        let context = try XCTUnwrap(parts[1].partContext)
        XCTAssertEqual(context.tags(for: child), ["shared", "child", "parent"])
        XCTAssertEqual(context.contextNames(for: child, displayTitle: main.name), ["母片 VR180", "第二片段", "类型", "父类型"])
        XCTAssertTrue(parts[1].isSameMultipartTitle(as: parts[0].partContext))
    }

    func testActualAlternateItemIDSelectsItsParts() throws {
        let main = try item(#"{"Id":"23db2eb174c942cbaf4b22bec29fa310","PartCount":2}"#)
        XCTAssertEqual(PlaybackQueueItem.partsOwnerID(for: main, sourceID: "23DB2EB1-74C9-42CB-AF4B-22BEC29FA310"), main.id)
        XCTAssertEqual(PlaybackQueueItem.partsOwnerID(for: main, sourceID: "0bef00de74c942cbaf4b22bec29fa310"), "0bef00de74c942cbaf4b22bec29fa310")
        XCTAssertEqual(PlaybackQueueItem.partsOwnerID(for: main, sourceID: "opaque-provider-id"), main.id)
    }

    func testFullSideBySideOffersManualProjectionAt4K() {
        var settings = VRSettings()
        settings.stereo = .sideBySide
        settings.packing = .full
        XCTAssertTrue(settings.suggestsPanorama(width: 4096, height: 2048))
        settings.packing = .half
        XCTAssertFalse(settings.suggestsPanorama(width: 4096, height: 2048))
    }

    @MainActor
    func testUpdatingExistingEpisodeQueuePreservesCurrentItem() throws {
        let first = try item(#"{"Id":"first","Type":"Episode","IndexNumber":1}"#)
        let current = try item(#"{"Id":"current","Type":"Episode","IndexNumber":2,"PartCount":2}"#)
        let secondPart = try item(#"{"Id":"part","Type":"Video"}"#)
        let next = try item(#"{"Id":"next","Type":"Episode","IndexNumber":3}"#)
        let queue = PlaybackQueue(items: PlaybackQueueItem.episodes([first, current, next]), startingAt: current.id)
        let parts = PlaybackQueueItem.parts(main: current, sourceID: nil, additional: [secondPart])
        queue.replaceItems(PlaybackQueueItem.replacingParts(in: queue.items, for: current, with: parts), keepingCurrentItemID: current.id)

        XCTAssertEqual(queue.items.map(\.id), [first.id, current.id, secondPart.id, next.id])
        XCTAssertEqual(queue.current?.id, current.id)
        XCTAssertEqual(queue.next?.id, secondPart.id)
    }

    private func item(_ json: String) throws -> MediaItem {
        try JSONDecoder().decode(MediaItem.self, from: Data(json.utf8))
    }
}
