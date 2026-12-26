import CSMC
import ThermoL10n
import XCTest
@testable import PerformanceFeature
@testable import ThermoKit

final class DriveHealthTests: XCTestCase {
    override func setUp() { L10n.override = .english }
    override func tearDown() { L10n.override = nil }

    private func drive(_ change: (inout thermo_ssd_health) -> Void = { _ in }) -> DriveHealth {
        var log = thermo_ssd_health()
        log.available_spare = 100; log.spare_threshold = 99; log.percentage_used = 3
        log.units_written = 100_000_000; log.power_on_hours = 1200
        change(&log)
        return DriveHealth(id: 1, name: "APPLE SSD", builtIn: true, log: log)
    }

    func testDataUnitsBecomeBytes() {
        XCTAssertEqual(drive().bytesWritten, 51_200_000_000_000)
        XCTAssertEqual(drive { $0.units_written = .max }.bytesWritten, .max)
        XCTAssertEqual(DriveHealthSection.rows(drive()).first?.1, "3%")
    }
    func testOnlyTheDriveItselfRaisesAnAlarm() {
        XCTAssertEqual(drive().condition, .good)
        XCTAssertNil(DriveHealthSection.advice(drive()))
        // Running hot is a passing state, not a failing drive.
        XCTAssertEqual(drive { $0.critical_warning = 0b10 }.condition, .good)
        XCTAssertEqual(drive { $0.critical_warning = 0b100 }.condition, .failing)
        XCTAssertEqual(drive { $0.available_spare = 98 }.condition, .failing)
        XCTAssertEqual(drive { $0.percentage_used = 104 }.condition, .worn)
        XCTAssertEqual(drive { $0.media_errors = 1 }.condition, .worn)
    }
    func testReadingThisMacNeverInventsADrive() {
        for drive in DriveHealth.read() {
            XCTAssertFalse(drive.name.isEmpty)
            XCTAssertLessThanOrEqual(drive.spare, 100)
            print("drive", drive)
        }
    }
}
