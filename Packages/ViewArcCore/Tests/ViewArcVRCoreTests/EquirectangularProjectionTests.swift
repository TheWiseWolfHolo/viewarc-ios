import XCTest
import ViewArcVRCore

final class EquirectangularProjectionTests: XCTestCase {
    func testFullSphereMapsSeamAndPoles() throws {
        let back = try XCTUnwrap(EquirectangularProjection.textureCoordinate(
            direction: SIMD3(0, 0, -4), hemispherical: false
        ))
        let north = try XCTUnwrap(EquirectangularProjection.textureCoordinate(
            direction: SIMD3(0, 1, 0), hemispherical: false
        ))
        XCTAssertEqual(back.x, 0, accuracy: 0.0001)
        XCTAssertEqual(back.y, 0.5, accuracy: 0.0001)
        XCTAssertEqual(north.y, 0, accuracy: 0.0001)
    }

    func testHemisphereContainsTheExactEquatorBoundary() throws {
        let right = try XCTUnwrap(EquirectangularProjection.textureCoordinate(
            direction: SIMD3(1, 0, 0), hemispherical: true
        ))
        let left = try XCTUnwrap(EquirectangularProjection.textureCoordinate(
            direction: SIMD3(-1, 0, 0), hemispherical: true
        ))
        XCTAssertEqual(right.x, 1, accuracy: 0.0001)
        XCTAssertEqual(left.x, 0, accuracy: 0.0001)
        XCTAssertNil(EquirectangularProjection.textureCoordinate(direction: SIMD3(1, 0, -0.01), hemispherical: true))
        XCTAssertNil(EquirectangularProjection.textureCoordinate(direction: .zero, hemispherical: false))
    }

    func testHemisphereYawLimitUsesViewportAspect() {
        XCTAssertEqual(EquirectangularProjection.yawLimit(verticalFOV: 90, viewportAspect: 1), .pi / 4, accuracy: 0.0001)
        XCTAssertLessThan(EquirectangularProjection.yawLimit(verticalFOV: 90, viewportAspect: 2), .pi / 4)
    }
}
