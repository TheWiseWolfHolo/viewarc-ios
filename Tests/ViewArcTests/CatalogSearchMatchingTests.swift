import XCTest
@testable import ViewArc

final class CatalogSearchMatchingTests: XCTestCase {
    func testPinyinMatchesCompactSpellingInitialsAndHiddenTags() {
        XCTAssertTrue(CatalogSearchMatching.matches("三体", query: "santi"))
        XCTAssertTrue(CatalogSearchMatching.matches("三体", query: "ST"))
        XCTAssertFalse(CatalogSearchMatching.matches("三体", query: "sd"))
        XCTAssertEqual(CatalogSearchMatching.pinyinTagValue("PY: san ti st"), "san ti st")
        XCTAssertNil(CatalogSearchMatching.pinyinTagValue("2026 VR"))
    }
}
