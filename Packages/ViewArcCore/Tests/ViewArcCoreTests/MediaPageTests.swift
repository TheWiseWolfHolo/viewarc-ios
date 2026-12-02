import Foundation
import XCTest
@testable import ViewArcCore

final class MediaPageTests: XCTestCase {
    func testPageEdgesUseReturnedCountAndServerTotal() throws {
        for total in [0, 199, 200, 201] {
            let first = try page(start: 0, count: min(total, 200), total: total)
            XCTAssertEqual(first.items.count, min(total, 200))
            XCTAssertEqual(first.nextOffset, total == 201 ? 200 : nil)
        }
        let final = try page(start: 200, count: 1, total: 201)
        XCTAssertEqual(final.items.map(\.id), ["media-200"])
        XCTAssertNil(final.nextOffset)
        let unexpectedlyEmpty = try page(start: 200, count: 0, total: 201)
        XCTAssertNil(unexpectedlyEmpty.nextOffset)
    }

    func testCappedPagesAdvanceWithoutMistakingShortPageForEnd() throws {
        let first = try page(start: 0, count: 50, total: 201)
        XCTAssertEqual(first.nextOffset, 50)
        XCTAssertEqual(first.returnedCount, 50)
    }

    func testMalformedAndDuplicatedEntriesStillConsumeServerRows() throws {
        let raw = """
            {"Items":[{"Id":"a","Type":"Video"},{"Id":"a"},{"Name":"missing ID"},null,{"Id":"b"}],
             "TotalRecordCount":8}
            """
        let source = try JSONDecoder().decode(ItemList.self, from: Data(raw.utf8))
        let result = try MediaPage(source, offset: 0, limit: 5)
        XCTAssertEqual(result.returnedCount, 5)
        XCTAssertEqual(result.invalidItemCount, 2)
        XCTAssertEqual(result.nextOffset, 5)
        XCTAssertEqual(result.items.map(\.id), ["a", "b"])
        XCTAssertEqual(result.items.last?.isPlayable, true)
    }

    func testPreservesNestedMixedTypeItemsAndSameNames() throws {
        let raw = """
            {"Items":[
               {"Id":"a","Name":"Winter","IsFolder":true,"ParentId":"library"},
               {"Id":"b","Name":"Winter","Type":"Folder","ParentId":"library"},
               {"Id":"c","Name":"Private video","Type":"OtherNewType","ParentId":"a"},
               {"Id":"d","Name":"Photo","Type":"Photo","MediaType":"Photo","ParentId":"b"}
             ]}
            """
        let source = try JSONDecoder().decode(ItemList.self, from: Data(raw.utf8))
        XCTAssertEqual(source.items.map(\.id), ["a", "b", "c", "d"])
        XCTAssertEqual(source.items.map(\.isFolder), [true, true, false, false])
        XCTAssertEqual(source.items.map(\.isPlayable), [false, false, true, false])
        XCTAssertEqual(source.items.map(\.parentID), ["library", "library", "a", "b"])
    }

    func testTenThousandItemsCanBeTraversedByServerOffset() throws {
        var next: Int? = 0
        var ids = Set<String>()
        while let start = next {
            let first = try page(start: start, count: min(200, 10_019 - start), total: 10_019)
            for item in first.items { XCTAssertTrue(ids.insert(item.id).inserted) }
            next = first.nextOffset
        }
        XCTAssertEqual(ids.count, 10_019)
    }

    private func page(start: Int, count: Int, total: Int) throws -> MediaPage {
        let items = (start..<(start + count)).map { index in
            ["Id": "media-\(index)", "Name": "Session \(index)", "Type": "Video"]
        }
        let data = try JSONSerialization.data(withJSONObject: ["Items": items, "TotalRecordCount": total])
        return try MediaPage(JSONDecoder().decode(ItemList.self, from: data), offset: start, limit: 200)
    }
}
