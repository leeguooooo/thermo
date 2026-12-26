import XCTest
@testable import MenuBarFeature

final class MenuBarSpacingTests: XCTestCase {
    private final class Settings { var values: [String: Any] = [:]; var accepts = true }
    private func store(_ settings: Settings) -> MenuBarSpacing.Store {
        .init(read: { settings.values[$0] }, write: { key, value in
            guard settings.accepts else { return false }
            settings.values[key] = value; return true
        })
    }
    func testChoicesAreReadBackAndStandardLeavesNothingBehind() {
        let settings = Settings(), store = store(settings)
        XCTAssertEqual(MenuBarSpacing.current(store), .standard)
        for choice in [MenuBarSpacing.narrow, .tight] {
            XCTAssertTrue(choice.apply(store)); XCTAssertEqual(MenuBarSpacing.current(store), choice)
            XCTAssertEqual(Set(settings.values.keys), Set(MenuBarSpacing.keys))
        }
        XCTAssertTrue(MenuBarSpacing.standard.apply(store)); XCTAssertTrue(settings.values.isEmpty)
    }
    func testValuesFromElsewhereAreCustomAndRefusalIsReported() {
        let settings = Settings(), store = store(settings)
        settings.values = ["NSStatusItemSpacing": 8]; XCTAssertEqual(MenuBarSpacing.current(store), .custom)
        settings.values = ["NSStatusItemSpacing": 12, "NSStatusItemSelectionPadding": 6]
        XCTAssertEqual(MenuBarSpacing.current(store), .custom); XCTAssertFalse(MenuBarSpacing.custom.apply(store))
        settings.accepts = false; XCTAssertFalse(MenuBarSpacing.tight.apply(store)); XCTAssertEqual(settings.values.count, 2)
    }
    func testOnlyOfferedWhereMacOSReadsIt() {
        XCTAssertTrue(MenuBarSpacing.supported(.init(majorVersion: 26, minorVersion: 5, patchVersion: 0)))
        XCTAssertFalse(MenuBarSpacing.supported(.init(majorVersion: 27, minorVersion: 0, patchVersion: 0)))
    }
}
