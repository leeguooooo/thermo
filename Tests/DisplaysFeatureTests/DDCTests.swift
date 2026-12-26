import XCTest
@testable import DisplaysFeature

final class DDCPacketTests: XCTestCase {
    func testRequestsMatchTheDDCWireFormat() {
        XCTAssertEqual(DDCPacket.get(0x10, framing: .appleSilicon), [0x82, 0x01, 0x10, 0x6E ^ 0x82 ^ 0x01 ^ 0x10])
        XCTAssertEqual(DDCPacket.get(0x10, framing: .intel), [0x51, 0x82, 0x01, 0x10, 0xAC])
        let body: [UInt8] = [0x84, 0x03, 0x12, 0x01, 0x2C]
        let sum = body.reduce(0x6E ^ 0x51, ^)
        XCTAssertEqual(DDCPacket.set(0x12, value: 300, framing: .appleSilicon), body + [sum])
        XCTAssertEqual(DDCPacket.set(0x12, value: 300, framing: .intel), [0x51] + body + [sum])
    }
    func testReplyGivesCurrentAndMaximumAcrossBothBytes() {
        XCTAssertEqual(DDCPacket.parse(reply(0x10, current: 50, max: 100), code: 0x10), .value(current: 50, max: 100))
        XCTAssertEqual(DDCPacket.parse(reply(0x62, current: 0x0102, max: 0x0203), code: 0x62), .value(current: 0x0102, max: 0x0203))
        XCTAssertEqual(DDCPacket.parse(reply(0x10, current: 120, max: 100), code: 0x10), .value(current: 100, max: 100))
    }
    func testRefusedOrRangelessControlIsUnsupported() {
        XCTAssertEqual(DDCPacket.parse(reply(0x62, current: 0, max: 0, result: 1), code: 0x62), .unsupported)
        XCTAssertEqual(DDCPacket.parse(reply(0x62, current: 0, max: 0), code: 0x62), .unsupported)
    }
    func testNoiseIsNeverReadAsALevel() {
        var damaged = reply(0x10, current: 50, max: 100); damaged[9] ^= 1
        XCTAssertEqual(DDCPacket.parse(damaged, code: 0x10), .invalid)
        XCTAssertEqual(DDCPacket.parse(reply(0x12, current: 50, max: 100), code: 0x10), .invalid, "answer to another question")
        XCTAssertEqual(DDCPacket.parse([UInt8](repeating: 0, count: 11), code: 0x10), .invalid)
        XCTAssertEqual(DDCPacket.parse([0x6E, 0x80, 0xBE], code: 0x10), .invalid)
        XCTAssertEqual(DDCPacket.parse([], code: 0x10), .invalid)
    }
    func testScalingStaysInRangeAndRoundTrips() {
        XCTAssertEqual(DDCPacket.raw(0.5, max: 100), 50); XCTAssertEqual(DDCPacket.raw(2, max: 100), 100)
        XCTAssertEqual(DDCPacket.raw(-1, max: 100), 0); XCTAssertEqual(DDCPacket.raw(.nan, max: 100), 0)
        XCTAssertEqual(DDCPacket.raw(1, max: .max), .max); XCTAssertEqual(DDCPacket.fraction(current: 5, max: 0), 0)
        for raw in UInt16(0)...100 { XCTAssertEqual(DDCPacket.raw(DDCPacket.fraction(current: raw, max: 100), max: 100), raw) }
    }
}

final class DDCLinkTests: XCTestCase {
    private final class Monitor: DDCTransport {
        let framing = DDCPacket.Framing.appleSilicon
        var replies: [[UInt8]?] = [], accepts: [Bool] = [], sent: [[UInt8]] = [], asked = 0
        func write(_ packet: [UInt8]) -> Bool { sent.append(packet); return accepts.isEmpty ? false : accepts.removeFirst() }
        func exchange(_ request: [UInt8], replyLength: Int) -> [UInt8]? { asked += 1; return replies.isEmpty ? nil : replies.removeFirst() }
    }
    func testReadRetriesNoiseAndStopsAtTheFirstRealAnswer() {
        let monitor = Monitor(); monitor.replies = [nil, [1, 2, 3], reply(0x10, current: 7, max: 10), reply(0x10, current: 1, max: 10)]
        XCTAssertEqual(DDCLink(transport: monitor, pause: { _ in }).read(.brightness), .value(current: 7, max: 10))
        XCTAssertEqual(monitor.asked, 3)
    }
    func testSilentMonitorEndsAfterABoundedNumberOfTries() {
        let monitor = Monitor()
        XCTAssertEqual(DDCLink(transport: monitor, pause: { _ in }).read(.brightness), .invalid)
        XCTAssertEqual(monitor.asked, 4)
        XCTAssertFalse(DDCLink(transport: monitor, pause: { _ in }).write(.brightness, raw: 5))
        XCTAssertEqual(monitor.sent.count, 8)
    }
    func testWriteSucceedsWhenEitherCycleIsAccepted() {
        let monitor = Monitor(); monitor.accepts = [true, false]
        XCTAssertTrue(DDCLink(transport: monitor, pause: { _ in }).write(.contrast, raw: 5))
        XCTAssertEqual(monitor.sent, Array(repeating: DDCPacket.set(0x12, value: 5, framing: .appleSilicon), count: 2))
    }
}

final class WriteThrottleTests: XCTestCase {
    func testOnlyTheNewestValuePerKeyIsSentAndSendsAreSpaced() {
        var throttle = WriteThrottle<String, Int>(interval: 0.1)
        for value in 0...50 { throttle.offer("a", value) }
        throttle.offer("b", 1)
        guard case .send("a", 50) = throttle.next(now: 10) else { return XCTFail("first send is immediate and newest") }
        guard case let .wait(seconds) = throttle.next(now: 10.04) else { return XCTFail("must wait") }
        XCTAssertEqual(seconds, 0.06, accuracy: 0.0001)
        throttle.offer("a", 51)
        guard case .send("b", 1) = throttle.next(now: 10.11) else { return XCTFail("a busy key cannot starve another") }
        guard case .send("a", 51) = throttle.next(now: 10.22) else { return XCTFail("the last value always goes out") }
        guard case .idle = throttle.next(now: 10.33) else { return XCTFail("nothing left") }
        XCTAssertTrue(throttle.isEmpty)
    }
}

final class DisplayPortMatchTests: XCTestCase {
    private let dell = DisplayFingerprint(vendor: 0x10AC, product: 0xA0C4, week: 12, year: 2020, widthCM: 60, heightCM: 34, serial: 77, name: "DELL U2720Q", location: "path/a")
    func testEDIDPiecesNameSerialAndLocationAllCount() {
        // vendor 10AC, product C4A0 (low byte first), week 0C year 1E, size 3C22
        let port = DisplayPort(edid: "10ACC4A0-0000-0000-0C1E-0104B53C2278", name: "dell u2720q", location: "path/a", serial: 77)
        XCTAssertEqual(DisplayPortMatch.score(dell, port), 4 + 10 + 1 + 1)
        XCTAssertEqual(DisplayPortMatch.score(dell, .init()), 0)
        XCTAssertEqual(DisplayPortMatch.score(.init(), .init(edid: "00000000-0000-0000-0000-000000000000")), 0)
    }
    func testTwinsFollowTheirLocationAndStrangersStayUnmatched() {
        var twin = dell; twin.location = "path/b"
        let ports = [DisplayPort(name: "DELL U2720Q", location: "path/b"), DisplayPort(name: "DELL U2720Q", location: "path/a")]
        XCTAssertEqual(DisplayPortMatch.pair([dell, twin, .init(name: "Sidecar")], ports), [0: 1, 1: 0])
        XCTAssertEqual(DisplayPortMatch.pair([.init(name: "Virtual")], [.init(name: "LG")]), [:])
    }
}

func reply(_ code: UInt8, current: UInt16, max: UInt16, result: UInt8 = 0) -> [UInt8] {
    let bytes: [UInt8] = [0x6E, 0x88, 0x02, result, code, 0, UInt8(max >> 8), UInt8(max & 255), UInt8(current >> 8), UInt8(current & 255)]
    return bytes + [bytes.reduce(0x50, ^)]
}
