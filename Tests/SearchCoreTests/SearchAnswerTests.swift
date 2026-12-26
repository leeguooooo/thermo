import XCTest
@testable import SearchCore

final class SearchAnswerTests: XCTestCase {
    private func value(_ text: String) -> String? { SearchAnswer.answer(text)?.display }

    func testSums() {
        for (text, expected) in [("1+2", "3"), ("(3 + 4) * 2", "14"), ("2^10", "1,024"), ("-2^2", "-4"), ("2^3^2", "512"), ("0.1+0.2", "0.3"),
                                 ("1,234.5 * 2", "2,469"), ("10/4 =", "2.5"), ("３×４", "12"), ("12÷5", "2.4"), ("sqrt(16) + 1", "5"), ("17 mod 5", "2"),
                                 ("15% of 240", "36"), ("240*15%", "36"), ("200 + 10%", "220"), ("200 - 10%", "180"), ("10% + 5%", "0.15"),
                                 ("1/3", "0.333333333333"), ("123456789*1000", "123,456,789,000"), ("3 x 4", "12"), ("2*pi", "6.28318530718")] {
            XCTAssertEqual(value(text), expected, text)
        }
        XCTAssertEqual(SearchAnswer.answer("1000*1000")?.copy, "1000000")
    }
    func testOrdinarySearchesStaySearches() {
        for text in ["", "chrome", "2026", "2026-12-26", "12/26/2026", "1.5.77", "010-12345678", "report 2026", "a-b", "3d", "c++", "1/0", "(1+2", "1+", "1,2+3",
                     "h264", "10 km", "10 km to kg", "x", "-", "5", "pic", "photo-1", "0xzz", String(repeating: "(", count: 150) + "1"] {
            XCTAssertNil(SearchAnswer.answer(text), text)
        }
    }
    func testConversions() {
        for (text, expected) in [("10 km to mi", "6.213712 mi"), ("10km in m", "10,000 m"), ("72f to c", "22.22222 °C"), ("100 ℃ to f", "212 °F"), ("-40 c in f", "-40 °F"),
                                 ("5斤换kg", "2.5 kg"), ("5 公斤 换成 斤", "10 斤"), ("1 GiB to MB", "1,073.742 MB"), ("100mbps to mb", "12.5 MB"), ("90 min in h", "1.5 h"),
                                 ("100 m² to 亩", "0.15 亩"), ("12 inches to cm", "30.48 cm"), ("1 度 转 kj", "3,600 kJ"), ("0xff", "255"), ("255 in hex", "0xff"), ("10转二进制", "0b1010")] {
            XCTAssertEqual(value(text), expected, text)
        }
        XCTAssertNil(value("-300 c to f"))
    }
}
