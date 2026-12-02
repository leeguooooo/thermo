import Foundation
import XCTest
import SystemServicesAPI
@testable import PerformanceFeature

final class TemperatureChartTests:XCTestCase{
    func testChartIncludesHotAppleSiliconReadings() {
        let chart = TemperatureChart(history: [HistoryPoint(time: Date(), cpu: 115, gpu: 15, fans: [], power: nil)])
        XCTAssertLessThanOrEqual(chart.domain.lowerBound, chart.temperature(10))
        XCTAssertGreaterThanOrEqual(chart.domain.upperBound, chart.temperature(120))
    }
    func testChartIgnoresNonFiniteReadings() {
        let chart = TemperatureChart(history: [HistoryPoint(time: Date(), cpu: .nan, gpu: .infinity, fans: [], power: nil)])
        XCTAssertTrue(chart.domain.lowerBound.isFinite)
        XCTAssertTrue(chart.domain.upperBound.isFinite)
        XCTAssertLessThan(chart.domain.lowerBound, chart.domain.upperBound)
    }

    private func point(_ timestamp: TimeInterval, cpu: Double?, gpu: Double?, load: Double?) -> HistoryPoint {
        .init(time: Date(timeIntervalSince1970: timestamp), cpu: cpu, gpu: gpu, fans: [], power: nil, load: load)
    }

    func testMissingReadingsSplitOnlyTheAffectedMetric() {
        let history = [
            point(0, cpu: 42, gpu: 40, load: nil),
            point(5, cpu: nil, gpu: 41, load: 0),
            point(10, cpu: 44, gpu: 42, load: .nan),
            point(15, cpu: 46, gpu: 43, load: 1)
        ]
        let cpu = HistoryChartSample.samples(history, value: \.cpu)
        XCTAssertEqual(cpu.map(\.value), [42, 44, 46])
        XCTAssertEqual(cpu.map(\.isolated), [true, false, false])
        XCTAssertNotEqual(cpu[0].segment, cpu[1].segment)
        XCTAssertEqual(cpu[1].segment, cpu[2].segment)

        let gpu = HistoryChartSample.samples(history, value: \.gpu)
        XCTAssertEqual(Set(gpu.map(\.segment)).count, 1)
        XCTAssertFalse(gpu.contains(where: \.isolated))

        let load = HistoryChartSample.samples(history, value: \.load)
        XCTAssertEqual(load.map(\.value), [0, 1])
        XCTAssertTrue(load.allSatisfy(\.isolated))
    }

    func testLongPausesAndBackwardsTimeDoNotConnectSeparateReadings() {
        let history = [1, 16, 100, 99].map { point(Double($0), cpu: 40, gpu: nil, load: 0.4) }
        for metric in [\HistoryPoint.cpu, \HistoryPoint.load] {
            let samples = HistoryChartSample.samples(history, value: metric)
            XCTAssertEqual(samples.map(\.segment), [0, 0, 2, 3])
            XCTAssertEqual(samples.map(\.isolated), [false, false, true, true])
        }
        XCTAssertTrue(HistoryChartSample.samples(history, value: \.gpu).isEmpty)
    }
}
