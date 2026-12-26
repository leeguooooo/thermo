import ThermoL10n
import XCTest
@testable import WebAppsFeature

@MainActor final class WebAppDialogTests: XCTestCase {
    func testConfirmationButtonsFollowTheInterfaceLanguage() {
        let saved = L10n.override
        defer { L10n.override = saved }
        L10n.override = .simplifiedChinese
        XCTAssertEqual(WebAppHost.confirmation("m").buttons.map(\.title), ["继续", "取消"])
        L10n.override = .english
        let alert = WebAppHost.confirmation("m")
        XCTAssertEqual(alert.buttons.map(\.title), ["Continue", "Cancel"])
        XCTAssertEqual(alert.buttons[1].keyEquivalent, "\u{1b}")
    }
}
