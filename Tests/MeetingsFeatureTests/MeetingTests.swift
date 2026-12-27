import XCTest
@testable import MeetingsFeature

final class MeetingTests: XCTestCase {
    func testJoinLinks() {
        for text in ["vc.feishu.cn/j/123", "meeting.tencent.com/dm/abc", "us02web.zoom.us/j/123",
                     "meet.google.com/abc-defg-hij", "teams.microsoft.com/l/meetup-join/abc"] {
            XCTAssertEqual(Meeting.link(in: ["email@example.org", "Join https://" + text])?.absoluteString, "https://" + text)
        }
        for link in ["http://zoom.us/j/1", "https://untrustedzoom.us/j/1", "https://zoom.us.example.org/j/1",
                     "https://zoom.us@evil.test/j/1", "https://zoom.us/settings", "file:///tmp/meet.google.com"] {
            XCTAssertNil(Meeting.link(in: [link]))
        }
    }
    func testRoundsUpUntilTheStart() throws {
        let now = Date()
        let m = Meeting(title: "Test", start: now.addingTimeInterval(61), url: try XCTUnwrap(URL(string: "https://zoom.us/j/1")))
        XCTAssertEqual(m.remaining(at: now), 2)
        XCTAssertEqual(m.remaining(at: now.addingTimeInterval(65)), 0)
    }
}
