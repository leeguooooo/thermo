import XCTest
@testable import PerformanceFeature
@testable import ThermoKit

final class ChipPowerTests: XCTestCase {
    private func channel(_ name: String, _ unit: String, _ value: Int64) -> ChipPower.Channel { .init(name: name, unit: unit, value: value) }

    func testUnitsDuplicatesAndPartsOfAWhole() throws {
        let power = try XCTUnwrap(ChipPower(channels: [
            channel("PCPU", "mJ", 9_000), channel("CPU Energy", "mJ", 10_000),
            channel("GPU", "mJ", 4_000), channel("GPU Energy", "nJ", 4_000_000_000),
            channel("ANE0", "mJ", 1_000), channel("DRAM", "uJ", 2_000_000), channel("GPU SRAM", "mJ", 77),
        ], seconds: 2))
        XCTAssertEqual(power, ChipPower(cpu: 5, gpu: 2, neuralEngine: 0.5, memory: 1))
    }
    func testTwoDiesAddUpAndUnknownUnitsAreLeftOut() throws {
        let power = try XCTUnwrap(ChipPower(channels: [
            channel("DIE_0_CPU Energy", "mJ", 1_000), channel("DIE_1_CPU Energy", "mJ", 3_000), channel("ANE", "ticks", 5), channel("GPU", "mJ", 0),
        ], seconds: 1))
        XCTAssertEqual(power, ChipPower(cpu: 4, gpu: 0))
        XCTAssertNil(ChipPower(channels: [channel("CPU Energy", "mJ", 1)], seconds: 0))
        XCTAssertNil(ChipPower(channels: [], seconds: 1))
    }
    func testThisMacAnswersWithinReason() async throws {
        let reader = ChipPowerReader()
        guard await reader.available else { return }
        let first = await reader.read()
        XCTAssertNil(first)
        try await Task.sleep(nanoseconds: 300_000_000)
        let second = await reader.read(), power = try XCTUnwrap(second)
        print("chip", power)
        for watts in [power.cpu, power.gpu, power.neuralEngine, power.memory].compactMap({ $0 }) { XCTAssertTrue((0..<1000).contains(watts)) }
    }
}
