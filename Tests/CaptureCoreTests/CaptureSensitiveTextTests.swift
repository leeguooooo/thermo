import XCTest
@testable import CaptureCore

final class CaptureSensitiveTextTests: XCTestCase {
    private func found(_ text: String) -> [String] { CaptureSensitiveText.matches(in: text).map { (text as NSString).substring(with: $0.range) } }

    func testFindsWhatPeopleHide() {
        XCTAssertEqual(found("Contact: jane.doe@example.com today"), ["jane.doe@example.com"])
        XCTAssertEqual(found("电话 138 0013 8000 或 +86-13900139000"), ["138 0013 8000", "+86-13900139000"])
        XCTAssertEqual(found("Call +1 (415) 555-0132 or 415-555-0199"), ["+1 (415) 555-0132", "415-555-0199"])
        XCTAssertEqual(found("身份证 11010519491231002X"), ["11010519491231002X"])
        XCTAssertEqual(found("Card 4111 1111 1111 1111 exp 12/30"), ["4111 1111 1111 1111"])
        XCTAssertEqual(found("host 192.168.0.12:8080"), ["192.168.0.12"])
        XCTAssertEqual(found("密码：hunter2!x"), ["hunter2!x"])
        XCTAssertEqual(found("Authorization: Bearer abcdef123456"), ["abcdef123456"])
        // Assembled here so no key-shaped literal sits in the repository.
        let key = "sk" + "-" + String(repeating: "a1", count: 12)
        XCTAssertEqual(found("OPENAI=" + key), [key])
    }
    func testLeavesOrdinaryTextAlone() {
        for text in ["Version 1.5.77 (1621)", "2026-12-26 13:15:56", "Order 1234567890123456", "127.0.0.1:3000", "Total 1,234,567.89", "password", "300.1.2.3", "0000 0000 0000 0000"] {
            XCTAssertEqual(found(text), [], text)
        }
    }
    func testAreasCoverOnlyTheMatchAndReportWhatHasNoPosition() {
        let text = "mail a@b.io now"
        // One box per character, each 1/15 of the width, on one line.
        let segments = (0..<15).map { CaptureTextSegment(range: NSRange(location: $0, length: 1), bounds: CGRect(x: Double($0) / 15, y: 0.4, width: 1.0 / 15, height: 0.1)) }
        let size = CGSize(width: 1500, height: 1000)
        let result = CaptureSensitiveText.areas(in: .init(text: text, codes: [], segments: segments), size: size)
        XCTAssertEqual(result.unplaced, 0); XCTAssertEqual(result.rects.count, 1)
        XCTAssertTrue(result.rects[0].contains(CGRect(x: 501, y: 401, width: 598, height: 98)))
        XCTAssertLessThan(result.rects[0].width, 660)
        let lost = CaptureSensitiveText.areas(in: .init(text: text, codes: [], segments: []), size: size)
        XCTAssertEqual(lost.unplaced, 1); XCTAssertTrue(lost.rects.isEmpty)
    }
}
