import XCTest
@testable import ThermoKit

final class RecentDiskTests: XCTestCase {
    private final class Fake: @unchecked Sendable { var now = 100.0, reads = 0, answer: SystemStats.Disk? = .init(freeBytes: 5, totalBytes: 10) }
    func testOneAnswerServesManyRefreshesAndAFailureIsAskedAgain() {
        let fake = Fake()
        let disk = SystemStats.RecentDisk(keep: 15, read: { fake.reads += 1; return fake.answer }, uptime: { fake.now })
        for _ in 0..<7 { XCTAssertEqual(disk.value()?.freeBytes, 5); fake.now += 2 }
        XCTAssertEqual(fake.reads, 1)
        fake.now = 115; fake.answer = nil
        XCTAssertNil(disk.value()); XCTAssertNil(disk.value()); XCTAssertEqual(fake.reads, 3)
        fake.answer = .init(freeBytes: 7, totalBytes: 10); XCTAssertEqual(disk.value()?.freeBytes, 7)
    }
}
