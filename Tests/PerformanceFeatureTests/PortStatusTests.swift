import ThermoL10n
import XCTest
@testable import PerformanceFeature
@testable import ThermoKit

/// Entries as macOS 27 publishes them, reduced to the fields that are read.
final class PortStatusTests: XCTestCase {
    override func setUp() { L10n.override = .english }
    override func tearDown() { L10n.override = nil }

    private func port(_ kind: String, _ number: Int, active: [String], connected: Bool = true) -> [String: Any] {
        ["PortTypeDescription": kind, "PortNumber": number, "ConnectionActive": connected, "TransportsActive": active,
         "TransportsSupported": kind == "USB-C" ? ["CC", "USB2", "USB3", "CIO", "DisplayPort"] : [], "ActiveCable": false]
    }
    private func option(_ mv: Int, _ ma: Int) -> [String: Any] { ["Voltage (mV)": mv, "Max Current (mA)": ma, "Max Power (mW)": mv * ma / 1000] }
    private var magSafe: [[String: Any]] {
        [["ParentPortTypeDescription": "MagSafe 3", "ParentPortNumber": 1, "PowerSourceName": "USB-PD", "WinningPowerSourceOption": option(20000, 3390),
          "PowerSourceOptions": NSSet(array: [option(20000, 3390), option(5000, 2960), option(9000, 2970)])],
         ["ParentPortTypeDescription": "MagSafe 3", "ParentPortNumber": 1, "PowerSourceName": "Brick ID", "PowerSourceOptions": [option(5000, 500)]]]
    }

    func testChargerPowerBelongsToItsOwnPort() throws {
        let ports = PortStatus.list(interfaces: [port("USB-C", 1, active: [], connected: false), port("MagSafe 3", 1, active: ["CC"])], sources: magSafe)
        XCTAssertEqual(ports.map(\.id), ["MagSafe 3#1", "USB-C#1"])
        XCTAssertEqual(PortsSection.summary(ports[0]), "Charger gives up to 68 W (20 V × 3.39 A)")
        XCTAssertEqual(PortsSection.note(ports[0]), "The charger offers 5 V × 2.96 A, 9 V × 2.97 A, 20 V × 3.39 A.")
        XCTAssertNil(ports[1].power); XCTAssertEqual(PortsSection.summary(ports[1]), "Nothing connected")
    }
    func testDataSpeedAndDisplay() throws {
        func one(_ active: [String]) throws -> PortStatus { try XCTUnwrap(PortStatus.list(interfaces: [port("USB-C", 2, active: active)], sources: []).first) }
        XCTAssertEqual(try one(["CC", "USB2", "USB3", "DisplayPort"]).link, .usb3); XCTAssertTrue(try one(["CC", "DisplayPort"]).display)
        XCTAssertEqual(try one(["CC", "USB2", "CIO"]).link, .thunderbolt)
        XCTAssertNotNil(PortsSection.note(try one(["CC", "USB2"]))); XCTAssertNil(PortsSection.note(try one(["CC", "USB2", "USB3"])))
        XCTAssertEqual(PortsSection.summary(try one(["CC"])), "Connected, no data or charging")
    }
    func testUnplugValuesAndIncompleteEntriesAreIgnored() {
        let stale = PortStatus.list(interfaces: [port("MagSafe 3", 1, active: ["CC"], connected: false)], sources: magSafe)
        XCTAssertNil(stale[0].power); XCTAssertTrue(stale[0].offers.isEmpty)
        XCTAssertTrue(PortStatus.list(interfaces: [["PortNumber": 1], [:]], sources: magSafe).isEmpty)
    }
}
