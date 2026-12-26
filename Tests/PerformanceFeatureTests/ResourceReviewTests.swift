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

    @MainActor func testBusyStreakIsNotCutToTheChartRangeWhileTheMeanFollowsIt() {
        let now = Date()
        let reading = ComputeActivity(sampled: now, cpu: 90, cores: 10, devices: [], programs: [])
        let points = (0...300).map { i in
            ComputeModel.Point(time: now.addingTimeInterval(Double(i - 300) * 2), cpu: i < 270 ? 100 : 90, devices: [])
        }
        let review = CPUReview(reading, history: points, shown: Array(points.suffix(31)))
        XCTAssertEqual(review.duration, 600)
        XCTAssertEqual(review.mean, 90)
    }

    @MainActor func testUsageLinesBreakAcrossPausesAndMissingReadings() {
        let now = Date()
        func gpu(_ percent: Double) -> [GPUDeviceActivity] { [.init(id: 7, name: "GPU", percent: percent)] }
        let points: [ComputeModel.Point] = [
            .init(time: now, cpu: 10, devices: gpu(1)), .init(time: now.addingTimeInterval(2), cpu: 20, devices: gpu(2)),
            // Reopened: the first reading has no CPU yet, because the sampler starts over.
            .init(time: now.addingTimeInterval(60), cpu: nil, devices: gpu(3)),
            .init(time: now.addingTimeInterval(62), cpu: 30, devices: gpu(4)), .init(time: now.addingTimeInterval(64), cpu: 40, devices: gpu(5)),
        ]
        let cpu = ComputePage.usageLines(points, gpu: false)
        XCTAssertEqual(cpu.count, 1)
        XCTAssertEqual(cpu[0].samples.map(\.value), [10, 20, 30, 40])
        XCTAssertEqual(cpu[0].samples.map(\.segment), [0, 0, 3, 3])
        let device = ComputePage.usageLines(points, gpu: true)
        XCTAssertEqual(device.map(\.name), ["GPU · GPU 1"])
        XCTAssertEqual(device[0].samples.map(\.segment), [0, 0, 2, 2, 2])
    }

    @MainActor func testLoadReplayKeepsTheMomentBeingLookedAtAndShowsRecordingGaps() {
        let now = Date()
        func record(_ minute: Double, _ load: Double) -> PulseRecord {
            .init(t: now.addingTimeInterval(minute * 60), load1: load, cores: 8, memory: .normal, swapUsedMB: 0, swapTotalMB: 0, thermal: .nominal, top: [])
        }
        let records = [record(0, 1), record(1, 9), record(2, 2), record(30, 3), record(31, 4)]
        XCTAssertEqual(LoadReplay.position(in: records, keeping: nil), 1, "the peak")
        XCTAssertEqual(LoadReplay.position(in: records, keeping: now.addingTimeInterval(1805)), 3)
        XCTAssertEqual(LoadReplay.position(in: records, keeping: now.addingTimeInterval(-60)), 1, "a moment that aged out falls back to the peak")
        XCTAssertEqual(LoadReplay.position(in: [], keeping: now), 0)
        XCTAssertEqual(LoadReplay.line(records).map(\.segment), [0, 0, 0, 3, 3])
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
