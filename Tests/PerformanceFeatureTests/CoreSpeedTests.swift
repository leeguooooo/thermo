import XCTest
@testable import PerformanceFeature
@testable import ThermoKit

final class CoreSpeedTests: XCTestCase {
    private func core(_ name: String, _ idle: Int64, _ times: Int64...) -> CoreSpeed.Core {
        .init(name: name, states: [("IDLE", idle)] + times.enumerated().map { ("V\($0.offset)P\(times.count - 1 - $0.offset)", $0.element) })
    }

    func testClockIsWeighedByTheTimeSpentAtEachStep() throws {
        let speed = try XCTUnwrap(CoreSpeed(cores: [core("PCPU0", 50, 25, 25), core("PCPU1", 100, 0, 0), core("ECPU0", 1000, 1, 0)],
                                            performance: [1, 4], efficiency: [1, 2]))
        XCTAssertEqual(speed.performance, .init(gigahertz: 2.5, top: 4, busy: 0.25))
        XCTAssertNil(speed.efficiency.gigahertz); XCTAssertEqual(speed.efficiency.top, 2)
        XCTAssertEqual(CoreSpeedPanel.clock(speed.performance), "2.5 / 4.0 GHz")
        XCTAssertNotNil(CoreSpeed(cores: [core("DIE_0_PCPU00", 1, 1), core("DIE_1_ECPU10", 1, 1)], performance: [1], efficiency: [1]))
    }
    func testAnUnfamiliarChipGivesNothing() {
        let e = core("ECPU0", 1, 1, 1)
        XCTAssertNil(CoreSpeed(cores: [core("PCPU0", 1, 1, 1, 1), e], performance: [1, 2], efficiency: [1, 2]), "more steps than clocks")
        XCTAssertNil(CoreSpeed(cores: [core("PCPU0", 1, 1, 1), core("MCPU0", 1, 1, 1), e], performance: [1, 2], efficiency: [1, 2]), "a third kind of core")
        XCTAssertNil(CoreSpeed(cores: [e], performance: [1, 2], efficiency: [1, 2])); XCTAssertNil(CoreSpeed(cores: [], performance: [1], efficiency: [1]))
    }
    func testClockTablesInHertzAndKilohertz() {
        XCTAssertEqual(CoreSpeed.clocks(Data([0x00, 0x8a, 0x58, 0x2c, 0x16, 3, 0, 0])), [0.744])
        XCTAssertEqual(CoreSpeed.clocks(Data([0x60, 0xf5, 0x13, 0x00, 0x16, 3, 0, 0, 1])), [1.308])
        XCTAssertEqual(CoreSpeed.clocks(Data()), [])
    }
    func testThisMacAnswersWithinReason() async throws {
        let reader = CoreSpeedReader()
        guard await reader.available else { return }
        let first = await reader.read()
        XCTAssertNil(first)
        try await Task.sleep(nanoseconds: 300_000_000)
        guard let speed = await reader.read() else { return print("core speed: not told by this chip") }
        print("core speed", speed)
        for cluster in [speed.performance, speed.efficiency] {
            XCTAssertTrue((0...1).contains(cluster.busy)); XCTAssertTrue((1...10).contains(cluster.top))
            if let now = cluster.gigahertz { XCTAssertTrue(now > 0.3 && now <= cluster.top + 0.001) }
        }
    }
}
