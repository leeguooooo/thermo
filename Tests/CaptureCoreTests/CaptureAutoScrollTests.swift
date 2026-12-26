import XCTest
@testable import CaptureCore

final class CaptureAutoScrollTests: XCTestCase {
    func testStepKeepsAnOverlapAndHasAFloor() {
        XCTAssertEqual(CaptureAutoScroll.step(viewport: 500), 300)
        XCTAssertEqual(CaptureAutoScroll.step(viewport: 30), 40)
        XCTAssertEqual(CaptureAutoScroll.step(viewport: .nan), 40)
    }

    func testStopsAfterThreeFramesWithNothingNewAtTheEndOfThePage() {
        var pacing = CaptureAutoScroll()
        XCTAssertEqual(pacing.record(duplicate: false, failed: false), .scroll)
        XCTAssertEqual(pacing.record(duplicate: true, failed: false), .scroll)   // one slow repaint is not the end
        XCTAssertEqual(pacing.record(duplicate: false, failed: false), .scroll)
        XCTAssertEqual(pacing.record(duplicate: true, failed: false), .scroll)
        XCTAssertEqual(pacing.record(duplicate: true, failed: false), .scroll)
        XCTAssertEqual(pacing.record(duplicate: true, failed: false), .finished)
    }

    func testGivesUpAfterThreeFailedStitchesInARow() {
        var pacing = CaptureAutoScroll()
        XCTAssertEqual(pacing.record(duplicate: false, failed: true), .scroll)
        XCTAssertEqual(pacing.record(duplicate: false, failed: false), .scroll)  // a success resets the count
        XCTAssertEqual(pacing.record(duplicate: false, failed: true), .scroll)
        XCTAssertEqual(pacing.record(duplicate: false, failed: true), .scroll)
        XCTAssertEqual(pacing.record(duplicate: false, failed: true), .gaveUp)
    }

    func testFrameCapEndsRunawayPages() {
        var pacing = CaptureAutoScroll()
        var last = CaptureAutoScroll.Next.scroll
        for _ in 0..<CaptureAutoScroll.maximumFrames { last = pacing.record(duplicate: false, failed: false) }
        XCTAssertEqual(last, .finished)
    }

    func testPointerBelongsToTheUserOnceThermoHasPlacedIt() {
        let region = CGRect(x: 100, y: 100, width: 400, height: 300)
        XCTAssertFalse(CaptureAutoScroll.pointerLeft(CGPoint(x: 900, y: 50), region: region, placed: false), "still on the Start button")
        XCTAssertFalse(CaptureAutoScroll.pointerLeft(CGPoint(x: 120, y: 390), region: region, placed: true))
        XCTAssertTrue(CaptureAutoScroll.pointerLeft(CGPoint(x: 900, y: 50), region: region, placed: true))
        XCTAssertFalse(CaptureAutoScroll.pointerLeft(nil, region: region, placed: true))
    }
}
