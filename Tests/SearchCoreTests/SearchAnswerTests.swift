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
    /// 27 December 2026, 06:05 in Tokyo.
    private func dated(_ text: String, _ locale: String = "zh_CN") -> SearchAnswer? {
        SearchAnswer.answer(text, now: Date(timeIntervalSince1970: 1_798_319_100), zone: TimeZone(identifier: "Asia/Tokyo")!, locale: Locale(identifier: locale))
    }
    func testDaysAwayAndBetween() {
        for (text, expected) in [("today + 45 days", "2027-02-10"), ("今天+45天", "2027-02-10"), ("45天后", "2027-02-10"), ("in 2 weeks", "2027-01-10"), ("3 weeks ago", "2026-12-06"),
                                 ("3个月前", "2026-09-27"), ("2027-01-31 + 1 month", "2027-02-28"), ("2026/12/1 - 1 day", "2026-11-30"), ("12月1日+1年", "2027-12-01"),
                                 ("days until 2027-02-17", "52"), ("距离2027年2月17日还有几天", "52"), ("到2月17日还有多少天？", "52"), ("距离12月27日还有几天", "0"), ("days since 2026-12-01", "26"),
                                 ("2026-12-01 to 2027-02-17", "78"), ("2026-12-01到2027-02-17", "78"), ("2027-02-17 - today", "52"), ("2026-12-25到现在多少天", "2")] {
            XCTAssertEqual(dated(text)?.copy, expected, text)
        }
        XCTAssertEqual(dated("days until 2027-02-17")?.display, "52天"); XCTAssertEqual(dated("days until 2027-02-17", "en_US")?.display, "52 days")
        XCTAssertEqual(dated("days until 2027-02-17")?.question, "2026-12-27 → 2027-02-17")
        XCTAssertEqual(dated("in 45 days", "en_US")?.display, "Wed, Feb 10, 2027")
        // Clocks in Santiago skip midnight on 6 September 2026.
        let chile = SearchAnswer.answer("2026-09-06 to 2026-09-10", now: Date(timeIntervalSince1970: 1_798_319_100), zone: TimeZone(identifier: "America/Santiago")!, locale: Locale(identifier: "en_US"))
        XCTAssertEqual(chile?.copy, "4")
    }
    func testClocksElsewhere() {
        for (text, expected) in [("time in london", "21:05"), ("London time", "21:05"), ("伦敦时间", "21:05"), ("纽约现在几点", "16:05"), ("time in utc", "21:05"), ("3pm london", "00:00"),
                                 ("3:30 pm in london to new york", "10:30"), ("伦敦下午3点", "00:00"), ("伦敦下午3点半", "00:30"), ("伦敦15:00", "00:00"), ("纽约时间上午9点是北京几点", "22:00"),
                                 ("15:00 utc", "00:00"), ("伦敦晚上12点", "09:00"), ("伦敦凌晨12点", "09:00"), ("伦敦晚上11点", "08:00"), ("12am pst to utc", "08:00"), ("12pm pst to utc", "20:00")] {
            XCTAssertEqual(dated(text)?.copy, expected, text)
        }
        // London is still on the 26th, so its 3 pm is midnight here at the start of the 27th.
        // The exact wording is the system's and differs between macOS versions.
        let answer = dated("3pm london", "en_US"), shown = answer?.display ?? "", asked = answer?.question ?? ""
        for part in ["Sun", "Dec 27", "12:00 AM"] { XCTAssertTrue(shown.contains(part), shown) }
        for part in ["Dec 26", "3:00 PM", " → "] { XCTAssertTrue(asked.contains(part), asked) }
    }
    func testNamesThatOnlyMentionADateOrAPlaceStaySearches() {
        for text in ["today", "今天", "tokyo", "东京", "screen time", "时间", "real time", "london 3", "3 london", "2026-02-30 + 1 day", "2026-13-01 to 2026-12-01", "2027年", "12月27日",
                     "3月前", "25:00 london", "13pm london", "report to 2026-12-01", "today - notes", "3 days", "几天", "28 days later", "伦敦晚上1点", "time in", "time in nowhere", "a to b", "3pm"] {
            XCTAssertNil(dated(text), text)
        }
    }
}
