import XCTest
@testable import PureRAWCore

final class GravityRotationTests: XCTestCase {
    func testRearSensorRotationRegardlessOfInterfaceLock() {
        var rotation = GravityRotation()
        rotation.update(x: 0, y: -1, timestamp: 1)
        XCTAssertEqual(rotation.degrees(at: 1), 90)
        rotation.update(x: -1, y: 0, timestamp: 2)
        XCTAssertEqual(rotation.degrees(at: 2), 0)
        rotation.update(x: 1, y: 0, timestamp: 3)
        XCTAssertEqual(rotation.degrees(at: 3), 180)
        rotation.update(x: 0, y: 1, timestamp: 4)
        XCTAssertEqual(rotation.degrees(at: 4), 270)
    }

    func testAmbiguousGravityHoldsOnlyAnEstablishedDirection() {
        var rotation = GravityRotation()
        rotation.update(x: 0.1, y: 0, timestamp: 1)
        XCTAssertNil(rotation.degrees(at: 1))
        rotation.update(x: -0.9, y: 0.1, timestamp: 2)
        rotation.update(x: -0.65, y: -0.73, timestamp: 2.1)
        XCTAssertEqual(rotation.degrees(at: 2.1), 0)
        rotation.update(x: 0, y: -0.2, timestamp: 2.2)
        XCTAssertEqual(rotation.degrees(at: 2.2), 0)
    }

    func testStaleOutOfOrderAndStoppedMotion() {
        var rotation = GravityRotation()
        rotation.update(x: 1, y: 0, timestamp: 3)
        rotation.update(x: -1, y: 0, timestamp: 2)
        XCTAssertEqual(rotation.degrees(at: 3), 180)
        XCTAssertNil(rotation.degrees(at: 4.1))
        rotation.update(x: 0, y: 0, timestamp: 5)
        XCTAssertNil(rotation.degrees(at: 5))
        rotation.update(x: 1, y: 0, timestamp: 6)
        rotation.update(x: 0, y: 0, timestamp: nil)
        XCTAssertNil(rotation.degrees(at: 6))
    }
}
