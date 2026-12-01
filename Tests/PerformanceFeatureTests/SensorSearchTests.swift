import XCTest
import ThermoKit
@testable import PerformanceFeature

final class SensorSearchTests:XCTestCase {
    func testFilteredRowsUseNaturalNamesAndKeepTheWholeMachinePeak() {
        let readings = [
            Reading(key: "B", name: "Core 10", group: .cpu, value: 55),
            Reading(key: "A", name: "Core 2", group: .cpu, value: 50),
            Reading(key: "G", name: "GPU", group: .gpu, value: 72),
            Reading(key: "Z", name: "Core 2", group: .cpu, value: .nan)
        ]
        let names = TemperatureSections(readings, query: " core ", hottestFirst: false)
        XCTAssertEqual(names.matches[.cpu]?.map(\.key), ["A", "Z", "B"])
        XCTAssertNil(names.matches[.gpu])
        XCTAssertEqual(names.hottest?.key, "G")
        XCTAssertEqual(names.peaks[.cpu], 55)
        let hottest = TemperatureSections(readings, query: "", hottestFirst: true)
        XCTAssertEqual(hottest.matches[.cpu]?.map(\.key), ["B", "A", "Z"])
    }

    func testSensorSearchMatchesKeysAndDisplayedElectricalCategories() {
        let reading = Reading(key: "PC0R", name: "CPU Package Power", group: .cpu, value: 42)
        XCTAssertTrue(SensorSearch.matches(reading, query: " pc0r "))
        XCTAssertTrue(SensorSearch.matches(reading, query: "功率", category: "功率"))
        XCTAssertFalse(SensorSearch.matches(reading, query: "功率"))
        XCTAssertFalse(SensorSearch.matches(reading, query: "not a sensor", category: "功率"))
    }
}
