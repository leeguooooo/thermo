import XCTest
@testable import NetworkFeature

final class NettopParserTests: XCTestCase {
    /// Recorded from `nettop -P -L 2 -s 2 -x -n -t external -J bytes_in,bytes_out` on macOS 27, shortened.
    private let recorded = """
    ,bytes_in,bytes_out,
    apsd.385,79810080,55557467,
    mDNSResponder.470,2341269779,127314833,
    sharingd.720,0,0,
    UniversalContro.1630,39032,195716,
    2.1.345.2558,2315,7131,
    remoting_me2me_.5559,9609,9208,
    ,bytes_in,bytes_out,
    apsd.385,79810180,55557467,
    2.1.345.2558,2415,7331,

    """
    private func blocks(_ text: String) -> [TrafficBlock] {
        var parser = NettopParser()
        return parser.feed(Array(text.utf8)) + [parser.flush()].compactMap { $0 }
    }

    func testRecordedSamplesSplitAtHeadersAndKeepDotsInNames() {
        let result = blocks(recorded)
        XCTAssertEqual(result.count, 2)
        XCTAssertEqual(result[0].rows.count, 6)
        XCTAssertEqual(result[0].rows[1], .init(pid: 470, name: "mDNSResponder", bytesIn: 2_341_269_779, bytesOut: 127_314_833))
        XCTAssertEqual(result[0].rows[4], .init(pid: 2558, name: "2.1.345", bytesIn: 2315, bytesOut: 7131))
        XCTAssertEqual(result[1].rows.map(\.pid), [385, 2558])
        XCTAssertEqual(result.map(\.skipped), [0, 0])
    }

    func testEveryChunkSizeReadsTheSame() {
        let whole = blocks(recorded), bytes = Array(recorded.utf8)
        for size in [1, 2, 7, 64] {
            var parser = NettopParser(), result: [TrafficBlock] = []
            for start in stride(from: 0, to: bytes.count, by: size) { result += parser.feed(bytes[start..<min(start + size, bytes.count)]) }
            XCTAssertEqual(result + [parser.flush()].compactMap { $0 }, whole, "chunk \(size)")
        }
    }

    func testMalformedLinesAreCountedAndNeverBecomeNumbers() {
        let result = blocks(",bytes_in,bytes_out,\ngood.10,1,2,\nno-pid,1,2,\n.12,1,2,\nminus.13,-1,2,\nshort.14,1\nhuge.15,99999999999999999999999,2,\npid.99999999999,1,2,\nblank.16,,2,\nunits.17,1 KiB,2,\nlast.18,3,4,\n")
        XCTAssertEqual(result.first?.rows.map(\.name), ["good", "last"])
        XCTAssertEqual(result.first?.skipped, 8)
    }

    func testTextBeforeTheHeaderAndAnUnfinishedLineAreNotASample() {
        var parser = NettopParser()
        XCTAssertEqual(parser.feed(Array("warning: something\nold.1,5,6,\n".utf8)), [])
        XCTAssertNil(parser.flush())
        XCTAssertEqual(parser.feed(Array(",bytes_in,bytes_out,\napsd.3".utf8)), [])
        XCTAssertNil(parser.flush(), "half a line must wait for the rest")
        XCTAssertEqual(parser.feed(Array("85,7,8,\n".utf8)), [])
        XCTAssertEqual(parser.flush()?.rows, [.init(pid: 385, name: "apsd", bytesIn: 7, bytesOut: 8)])
        XCTAssertNil(parser.flush(), "a sample is delivered once")
    }

    func testExtraColumnsCommasInNamesAndCarriageReturns() {
        let result = blocks("time,,interface,state,bytes_in,bytes_out,\r\n15:01:02.123456,launchd.1,,,10,20,\r\n15:01:02.123456,a, b.44,en0,,30,40,\r\n")
        XCTAssertEqual(result.first?.rows, [.init(pid: 1, name: "launchd", bytesIn: 10, bytesOut: 20), .init(pid: 44, name: "a, b", bytesIn: 30, bytesOut: 40)])
    }

    func testAnEndlessLineIsDroppedAndTheNextSampleStillReads() {
        let result = blocks(",bytes_in,bytes_out,\n" + String(repeating: "x", count: 200_000) + "\nok.5,1,1,\n")
        XCTAssertEqual(result.first?.rows.map(\.pid), [5])
        XCTAssertEqual(result.first?.skipped, 1)
    }
}
