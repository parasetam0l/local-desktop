import XCTest

final class SizedMirrorTests: XCTestCase {
    func testNextSerialAlternatesBetweenTwoFixedSlots() {
        var serial: UInt32 = 0
        var seen: Set<UInt32> = []
        for _ in 0..<100 {
            let next = SizedMirror.nextSerial(after: serial)
            XCTAssertNotEqual(next, serial, "Consecutive displays must not share a serial while one tears down")
            XCTAssertTrue(next == 1 || next == 2, "Serial must stay bounded to 2 fixed slots, got \(next)")
            seen.insert(next)
            serial = next
        }
        XCTAssertEqual(seen, [1, 2])
    }

    func testVirtualDisplayQueueIsDedicatedBackgroundQueue() {
        XCTAssertFalse(SizedMirror.virtualDisplayQueue === DispatchQueue.main)
        XCTAssertEqual(SizedMirror.virtualDisplayQueue.label, "localdesktop.virtual-display")
    }

    func testPhysicalSizeInMillimetersIsPositiveConstant() {
        let size = SizedMirror.physicalSizeInMillimeters
        XCTAssertGreaterThan(size.width, 100)
        XCTAssertGreaterThan(size.height, 100)
    }

    @MainActor
    func testClampedRespectsSideRange() {
        let tooSmall = SizedMirror.clamped(RDMirrorSize(width: 100, height: 100))
        XCTAssertEqual(tooSmall.width, SizedMirror.sideRange.lowerBound)
        XCTAssertEqual(tooSmall.height, SizedMirror.sideRange.lowerBound)

        let tooLarge = SizedMirror.clamped(RDMirrorSize(width: 9999, height: 9999))
        XCTAssertEqual(tooLarge.width, SizedMirror.sideRange.upperBound)
        XCTAssertEqual(tooLarge.height, SizedMirror.sideRange.upperBound)
    }
}
