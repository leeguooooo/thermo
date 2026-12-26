import AppKit
import XCTest
@testable import ThermoUI

final class SearchFieldFocusTests: XCTestCase {
    private func unrequested(_ since: TimeInterval, requested: Bool = false, _ event: NSEvent.EventType?, key: UInt16? = nil) -> Bool {
        SearchField.isUnrequested(sinceAppearing: since, requested: requested, event: event, keyCode: key)
    }

    func testOpeningAPageDoesNotFocusItsSearchField() {
        XCTAssertTrue(unrequested(0.05, nil))
        XCTAssertTrue(unrequested(0.05, .leftMouseUp), "a sidebar click")
        XCTAssertTrue(unrequested(0.05, .keyDown, key: 36), "Return in the page switcher")
    }

    func testClickTabAndShortcutStillFocus() {
        XCTAssertFalse(unrequested(0.05, .leftMouseDown))
        XCTAssertFalse(unrequested(0.05, .keyDown, key: 48))
        XCTAssertFalse(unrequested(0.05, requested: true, .keyDown, key: 3))
        XCTAssertFalse(unrequested(5, nil), "later focus is always the user's")
    }
}
