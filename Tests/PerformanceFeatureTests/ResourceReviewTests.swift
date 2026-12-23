import XCTest
@testable import CleanKit
@testable import PerformanceFeature

final class ResourceReviewTests: XCTestCase {
    @MainActor func testSustainedLoadNeedsContiguousSamples() {
        let now = Date()
        let reading = ComputeActivity(sampled: now, cpu: 93, cores: 10, devices: [], programs: [])
        var points = (0...15).map { i in
            ComputeModel.Point(time: now.addingTimeInterval(Double(i - 15) * 2), cpu: 93, devices: [])
        }
        let review = CPUReview(reading, history: points)
        XCTAssertEqual(review.mean, 93)
        XCTAssertEqual(review.duration, 30)
        XCTAssertTrue(review.sustained)
        points.removeSubrange(5...8)
        XCTAssertFalse(CPUReview(reading, history: points).sustained)
        XCTAssertFalse(CPUReview(reading, history: []).sustained)
    }

    func testMemoryGrowthExcludesMissingAndIncomparableGroups() {
        let now = Date()
        func group(_ name: String, _ kb: Int, metric: MachinePulse.MemoryMetric = .footprint) -> MemoryProgram {
            var h = MachinePulse.Hog(id: name, name: name, cpu: 0, memoryKB: kb, pids: [1], quittable: false)
            h.memoryMetric = metric
            return MemoryProgram(id: name, name: name, contexts: [h])
        }
        let programs = [group("first", 600000), group("second", 700000), group("new", 900000),
                        group("unknown", 800000, metric: .unavailable)]
        let history = [
            ProgramMemoryRecord(t: now.addingTimeInterval(-500), programs: ["first": 300000], names: [:]),
            ProgramMemoryRecord(t: now.addingTimeInterval(-50), programs: ["first": 550000, "second": 500000, "unknown": 240000], names: [:])
        ]
        let short = MemoryChange.rising(programs, history: history, now: now, minutes: 5)
        XCTAssertEqual(short.map(\.name), ["second", "first"])
        XCTAssertEqual(short.map(\.delta), [200000, 50000])
        let long = MemoryChange.rising(programs, history: history, now: now, minutes: 30)
        XCTAssertEqual(long.first?.name, "first")
        XCTAssertEqual(long.first?.elapsed, 500)
    }
}
