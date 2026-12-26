import XCTest
@testable import DiskFeature

final class DiskSpaceLevelTests: XCTestCase {
    func testEveryDiskPageJudgesFreeSpaceTheSameWay() {
        let gb: Int64 = 1_000_000_000
        XCTAssertEqual(DiskSpaceLevel(free: 1 * gb, capacity: 1000 * gb), .critical)
        XCTAssertEqual(DiskSpaceLevel(free: 4 * gb, capacity: 1000 * gb), .low)
        XCTAssertEqual(DiskSpaceLevel(free: 40 * gb, capacity: 1000 * gb), .low, "under 5%")
        XCTAssertEqual(DiskSpaceLevel(free: 100 * gb, capacity: 1000 * gb), .enough, "90% used with 100 GB left is not a problem")
        XCTAssertEqual(DiskSpaceLevel(free: 1 * gb, capacity: 1000 * gb, purgeable: 200 * gb), .enough, "macOS clears that space when it is needed")
        XCTAssertEqual(DiskSpaceLevel(free: 1 * gb, capacity: 1000 * gb, purgeable: 2 * gb), .low)
        XCTAssertEqual(DiskSpaceLevel(free: 10 * gb, capacity: 0), .enough, "an unknown capacity does not count as full")
    }
}
