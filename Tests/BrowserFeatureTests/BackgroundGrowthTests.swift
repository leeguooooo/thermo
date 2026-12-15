import XCTest
@testable import BrowserFeature

final class BackgroundGrowthTests: XCTestCase {
    func testRepeatedGrowthAndCooldown() {
        var tracker = BackgroundGrowth()
        let start = Date()
        for minute in 0...18 {
            let page = BackgroundGrowth.Reading(id: "tab", url: "https://example.test", mib: Double(minute*2))
            let alerts = tracker.observe([page], at: start.addingTimeInterval(Double(minute*60)))
            XCTAssertEqual(alerts.count, [2,17].contains(minute) ? 1 : 0)
        }
    }

    func testInterruptedGrowthDoesNotAlert() {
        let start = Date()
        for interruption in ["navigate","missing","flat","sleep"] {
            var tracker = BackgroundGrowth()
            for minute in 0...2 {
                let page = BackgroundGrowth.Reading(id: "tab", url: interruption == "navigate" && minute == 2 ? "b" : "a",
                    mib: interruption == "flat" && minute == 2 ? 3 : Double(minute*3))
                let rows = interruption == "missing" && minute == 1 ? [] : [page]
                let seconds = interruption == "sleep" && minute == 2 ? 3600 : minute * 60
                XCTAssertTrue(tracker.observe(rows, at: start.addingTimeInterval(Double(seconds))).isEmpty)
            }
        }
    }
}
