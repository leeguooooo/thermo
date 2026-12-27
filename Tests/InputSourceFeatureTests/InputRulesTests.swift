import XCTest
@testable import InputSourceFeature

final class InputRulesTests: XCTestCase {
    func testDefaultsLeaveAppsAlone() {
        var r = InputRules()
        XCTAssertNil(r.transition(from: "editor", to: "chat", current: "abc"))
        XCTAssertTrue(r.remembered.isEmpty)
    }
    func testFixedOverridesRememberedAndDoesNotOverwriteIt() {
        var r = InputRules(fixed: ["editor": "abc"], remembered: ["editor": "other"], remember: true)
        XCTAssertEqual(r.transition(from: "chat", to: "editor", current: "pinyin"), "abc")
        XCTAssertEqual(r.transition(from: "editor", to: "chat", current: "abc"), "pinyin")
        XCTAssertEqual(r.remembered["editor"], "other")
        r.remember = false
        XCTAssertNil(r.transition(from: "editor", to: "chat", current: "abc"))
        XCTAssertNil(r.transition(from: "chat", to: "editor", current: "abc"))
    }
}
