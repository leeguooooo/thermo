import XCTest
@testable import DiskFeature

final class SpaceMapTests: XCTestCase {
    @MainActor func testProportionsAndNoOverlap() {
        let values: [Double] = [49, 31, 11, 8, 1]
        let area = CGRect(x: 0, y: 0, width: 500, height: 200)
        let boxes = SpaceMap.frames(values[...], in: area)
        XCTAssertEqual(boxes.count, values.count)
        for (i, rect) in boxes.enumerated() {
            XCTAssertEqual(rect.width * rect.height, CGFloat(values[i]) * 1000, accuracy: 0.01)
            for previous in boxes.prefix(i) {
                let intersection = rect.intersection(previous)
                XCTAssertTrue(intersection.isNull || intersection.width * intersection.height < 0.01)
            }
        }
        XCTAssertTrue(SpaceMap.frames([][...], in: area).isEmpty)
    }
}
