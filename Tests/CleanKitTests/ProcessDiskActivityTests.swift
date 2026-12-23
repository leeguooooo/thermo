import XCTest
import AgentCore
@testable import CleanKit

final class ProcessDiskActivityTests: XCTestCase {
    private func sample(_ uptime: Double, read: UInt64, write: UInt64, start: Double = 1) -> ProcessDiskActivity.Sample {
        var p = ProcessUsage(pid: 10, name: "tool")
        p.started = Date(timeIntervalSince1970: start)
        p.diskReadBytes = read
        p.diskWrittenBytes = write
        return .init(volume: nil, at: Date(), uptime: uptime, processes: [10: p])
    }

    func testCounterWindowAndPIDReuse() throws {
        let old = sample(1, read: 100, write: 40)
        let new = sample(5, read: 900, write: 240)
        let rates = try XCTUnwrap(ProcessDiskActivity(from: old, to: new))
        XCTAssertEqual(rates.input, 200)
        XCTAssertEqual(rates.output, 50)
        XCTAssertEqual(rates.readers.first?.id, 10)
        XCTAssertNil(ProcessDiskActivity(from: old, to: sample(5, read: 101, write: 44, start: 2)))
        XCTAssertNil(ProcessDiskActivity(from: old, to: sample(5, read: 99, write: 300)))
        XCTAssertNil(ProcessDiskActivity(from: old, to: sample(35, read: 200, write: 400)))
        XCTAssertNil(ProcessDiskActivity(from: old, to: old))
        let idle = try XCTUnwrap(ProcessDiskActivity(from: old, to: sample(3, read: 100, write: 40)))
        XCTAssertEqual(idle.output, 0)
        XCTAssertTrue(idle.readers.isEmpty)
    }
}
