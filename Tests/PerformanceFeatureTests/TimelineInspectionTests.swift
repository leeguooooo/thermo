import Foundation
import SystemServicesAPI
import XCTest
@testable import PerformanceFeature

@MainActor
final class TimelineInspectionTests: XCTestCase {
    private func date(_ seconds: Double) -> Date { Date(timeIntervalSinceReferenceDate: seconds) }
    private func point(_ t: Double, cpu: Double? = nil, gpu: Double? = nil, load: Double? = nil) -> HistoryPoint {
        HistoryPoint(time: date(t), cpu: cpu, gpu: gpu, fans: [], power: nil, load: load)
    }

    func testZoomedTimeTicksAreInsideTheWindowAndLabelExactClockBoundaries() {
        for (span, interval) in [(PerformanceTimelineSpan.oneMinute, 15.0), (.fiveMinutes, 60.0), (.fifteenMinutes, 300.0)] {
            let window = PerformanceTimelineWindow(history: [], events: [], end: date(2397.5), span: span, anchor: date(2075))
            let ticks = window.tickDates(for: span)
            XCTAssertGreaterThanOrEqual(ticks.count, 2)
            XCTAssertTrue(ticks.allSatisfy { window.domain.contains($0) && $0.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: interval) == 0 })
        }
    }

    func testSpanFiltersBothSourcesAndIncludesTheEndpoints() {
        let points = [699, 700, 940, 1000, 1001].map { point(Double($0), cpu: 55) }
        let events = points.map { TimelineEvents.Event(time: $0.time, kind: .busy, text: "Fixture") }
        let expected: [(PerformanceTimelineSpan, [Double])] = [
            (.oneMinute, [940, 1000]), (.fiveMinutes, [700, 940, 1000]), (.fifteenMinutes, [699, 700, 940, 1000])
        ]
        for (span, seconds) in expected {
            let window = PerformanceTimelineWindow(history: points, events: events.reversed(), end: date(1000), span: span)
            XCTAssertEqual(window.history.map(\.time), seconds.map(date))
            XCTAssertEqual(window.events.map(\.time), seconds.map(date))
        }
    }

    func testOneTimestampNeverBorrowsAnotherChannelsReadingOrBridgesLongGaps() throws {
        let window = PerformanceTimelineWindow(history: [point(701, cpu: 75), point(705, gpu: 44, load: 0), point(999, cpu: 68)],
                                               events: [], end: date(1000), span: .fiveMinutes)
        let selected = try XCTUnwrap(window.sample(near: date(704)))
        XCTAssertEqual(selected.time, date(705))
        XCTAssertNil(selected.cpu)
        XCTAssertEqual(selected.gpu, 44)
        XCTAssertEqual(selected.load, 0)
        XCTAssertNil(window.sample(near: date(800)))
        XCTAssertNil(window.sample(near: date(1001)))
        XCTAssertEqual(window.sample(near: date(991.5))?.time, date(999))
        XCTAssertNil(window.sample(near: date(991.49)))
    }

    func testSteppingTraversesRealDatesFromGapAndHandlesRollbackAndDuplicateTimestamps() {
        let window = PerformanceTimelineWindow(history: [point(960, cpu: 100), point(950, cpu: 59),
                                                        point(960, cpu: 70), point(995, load: 1)],
                                               events: [], end: date(1000), span: .oneMinute)
        XCTAssertEqual(window.latest?.time, date(995))
        XCTAssertEqual(window.sample(near: date(955))?.cpu, 70)
        XCTAssertEqual(window.peak(.temperature)?.value, 70)
        XCTAssertEqual(window.adjacent(to: date(980), forward: false)?.time, date(960))
        XCTAssertEqual(window.adjacent(to: date(980), forward: true)?.time, date(995))
        XCTAssertNil(window.adjacent(to: date(995), forward: true))
        XCTAssertNil(window.adjacent(to: date(950), forward: false))
    }

    func testPeakShortcutsUseOnlyFiniteObservedValuesInRangeAndChooseMostRecentTie() {
        let window = PerformanceTimelineWindow(history: [point(900, cpu: 100, load: 8),
                                                        point(950, cpu: .nan, gpu: 75, load: 3),
                                                        point(952, cpu: 74, load: -.infinity),
                                                        point(960, cpu: 75, gpu: nil, load: -1)],
                                               events: [], end: date(1000), span: .oneMinute)
        XCTAssertEqual(window.peak(.temperature)?.time, date(960))
        XCTAssertEqual(window.peak(.load)?.time, date(950))
        XCTAssertEqual(window.peak(.load)?.value, 3)
        let missing = PerformanceTimelineWindow(history: [point(990, gpu: .infinity, load: -1)], events: [],
                                               end: date(1000), span: .oneMinute)
        XCTAssertNil(missing.peak(.temperature))
        XCTAssertNil(missing.peak(.load))
    }

    func testNarrowingTheRangeKeepsPinnedTimeWithinCapturedWindow() {
        let first = PerformanceTimelineWindow(history: [], events: [], end: date(1000), span: .oneMinute, anchor: date(102))
        XCTAssertEqual(first.domain, date(100)...date(160))
        let middle = PerformanceTimelineWindow(history: [], events: [], end: date(1000), span: .oneMinute, anchor: date(500))
        XCTAssertEqual(middle.domain, date(470)...date(530))
        let latest = PerformanceTimelineWindow(history: [], events: [], end: date(1000), span: .oneMinute, anchor: date(995))
        XCTAssertEqual(latest.domain, date(940)...date(1000))
        XCTAssertNil(latest.latest)
        XCTAssertNil(latest.sample(near: date(995)))
    }
}
