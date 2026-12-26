@testable import AgentCore
import AgentDoctor
import CleanKit
import XCTest
@testable import NetworkFeature

final class ListeningPortTests: XCTestCase {
    private func result(_ output: String, status: Int32 = 0, truncated: Bool = false, timedOut: Bool = false) -> CommandRunner.Result {
        var value = CommandRunner.Result(status: status, output: output, timedOut: timedOut, cancelled: false)
        value.truncated = truncated
        return value
    }
    /// Recorded from `lsof -nP -a -u UID -iTCP -iUDP -sTCP:LISTEN -F0pftPn` on macOS 27; PIDs and addresses replaced.
    private let recorded = [
        "p700", "f22|tIPv6|PTCP|n*:8770",
        "p720", "f10|tIPv4|PUDP|n*:*", "f12|tIPv6|PUDP|n*:54122",
        "p800", "f18|tIPv4|PTCP|n127.0.0.1:3000", "f19|tIPv6|PTCP|n[::1]:3000", "f34|tIPv6|PUDP|n[2001:db8::7a33]:65203->[2001:db8:400::]:443",
        "p801", "f7|tIPv4|PTCP|n192.0.2.10:9000", "f8|tIPv6|PTCP|n[fe80::1%en0]:9001",
    ].map { $0.split(separator: "|").joined(separator: "\0") + "\0\n" }.joined()

    func testRecordedOutputKeepsOnlyOpenPorts() {
        let reading = ListeningSockets.parse(result(recorded))
        XCTAssertTrue(reading.available); XCTAssertTrue(reading.complete)
        XCTAssertEqual(reading.sockets.map { "\($0.pid) \($0.transport.rawValue) \($0.endpoint.label)" }, [
            "700 TCP *:8770", "720 UDP *:54122", "800 TCP 127.0.0.1:3000", "800 TCP [::1]:3000", "801 TCP 192.0.2.10:9000", "801 TCP [fe80::1%en0]:9001"])
        XCTAssertEqual(reading.sockets.map(\.endpoint.addressKind), [.wildcardAddress, .wildcardAddress, .loopback, .loopback, .specifiedAddress, .specifiedAddress])
    }

    /// Recorded from a Java process: the socket is IPv6, the address IPv4.
    func testIPv6SocketOnAnIPv4AddressIsRead() {
        let reading = ListeningSockets.parse(result("p900\0\nf16\0tIPv6\0PTCP\0n127.0.0.1:63671\0\nf17\0tIPv6\0PTCP\0nlocalhost:80\0\n"))
        XCTAssertEqual(reading.sockets.map(\.endpoint.label), ["127.0.0.1:63671"])
        XCTAssertEqual(reading.sockets.map(\.endpoint.family), ["IPv4"]); XCTAssertEqual(reading.sockets.map(\.endpoint.addressKind), [.loopback])
        XCTAssertFalse(reading.complete, "a name is still not an address")
        XCTAssertTrue(ListeningSockets.parse(result("p900\0\nf16\0tIPv6\0PTCP\0n127.0.0.1:63671\0\n")).complete)
    }

    func testDamagedRecordsAreLeftOutAndReported() {
        let damaged = "p800\0\nf1\0tIPv4\0PTCP\0nlocalhost:http\0\nf2\0tIPv4\0PTCP\0\nf3\0tIPv4\0PTCP\0n127.0.0.1:99999\0\nf4\0tIPv4\0PTCP\0n127.0.0.1:3000\0\npabc\0\nf5\0tIPv4\0PTCP\0n*:22\0\n"
        let reading = ListeningSockets.parse(result(damaged))
        XCTAssertEqual(reading.sockets.map(\.endpoint.port), [3000], "a record without a readable PID has no owner")
        XCTAssertFalse(reading.complete)
        let cut = ListeningSockets.parse(result("p800\0\nf4\0tIPv4\0PTCP\0n*:3000\0\nf5\0tIPv4\0PTCP\0n*:80", truncated: true))
        XCTAssertEqual(cut.sockets.map(\.endpoint.port), [3000]); XCTAssertFalse(cut.complete)
    }

    func testNoMatchIsAnEmptyListAndAFailureIsNot() {
        XCTAssertEqual(ListeningSockets.parse(result("", status: 1)), .init(sockets: []))
        XCTAssertFalse(ListeningSockets.parse(result("", timedOut: true)).available)
        XCTAssertFalse(ListeningSockets.parse(result("could not run", status: -1)).available)
        XCTAssertNil(PortReading.make(.init(sockets: [], available: false), asked: Date(), identity: { _ in nil }, details: { _ in .init() }))
    }

    private let asked = Date(timeIntervalSince1970: 1_000)
    private func identity(_ pid: Int32, _ executable: String, started: TimeInterval = 500, uid: UInt32 = getuid()) -> ProcessIdentity {
        .init(pid: pid, uid: uid, started: Date(timeIntervalSince1970: started), executable: executable)
    }
    private func ports(_ identities: [Int32: ProcessIdentity], argv: [String] = ["node", "server.js"], cwd: String = "/work/site") throws -> [ListeningPort] {
        try XCTUnwrap(PortReading.make(ListeningSockets.parse(result(recorded)), asked: asked, identity: { identities[$0] },
                                       details: { .init(executable: identities[$0]?.executable, argv: argv, cwd: cwd) })).ports
    }

    func testBothAddressFamiliesShareOneRowWithReachAndProject() throws {
        let rows = try ports([700: identity(700, "/opt/bin/server"), 800: identity(800, "/opt/bin/node"), 801: identity(801, "/opt/bin/node")])
        XCTAssertEqual(rows.map(\.port), [3000, 8770, 9000, 9001])
        let local = rows[0]
        XCTAssertEqual(local.endpoints.count, 2); XCTAssertFalse(local.reachableFromNetwork)
        XCTAssertEqual(local.folder, "/work/site"); XCTAssertTrue(local.endable)
        XCTAssertEqual(local.url?.absoluteString, "http://localhost:3000")
        XCTAssertTrue(rows[1].reachableFromNetwork); XCTAssertEqual(rows[1].address, "localhost:8770")
        XCTAssertEqual(rows[2].url?.absoluteString, "http://192.0.2.10:9000", "localhost would not answer there")
        XCTAssertNil(rows[3].url, "a link-local address needs its interface")
    }

    func testUDPHasNoBrowserLinkAndAppsShowNoFolder() throws {
        let rows = try ports([720: identity(720, "/Applications/Fixture.app/Contents/MacOS/Fixture")])
        XCTAssertEqual(rows.map(\.port), [54122]); XCTAssertNil(rows[0].url); XCTAssertEqual(rows[0].address, "localhost:54122")
        XCTAssertEqual(rows[0].name, "Fixture"); XCTAssertNil(rows[0].folder); XCTAssertFalse(rows[0].endable, "apps are quit, not ended")
        XCTAssertNil(ProjectFolder.shown("/Users/fixture", executable: "/opt/bin/node", home: "/Users/fixture"))
        XCTAssertEqual(ProjectFolder.shown("/Users/fixture/site", executable: "/opt/bin/node", home: "/Users/fixture"), "~/site")
    }

    func testReusedPIDIsNotBlamedForThePort() throws {
        XCTAssertEqual(try ports([800: identity(800, "/opt/bin/node", started: 1_001)]), [], "it started after the list was requested")
        var reads = 0
        let changing = PortReading.make(ListeningSockets.parse(result(recorded)), asked: asked, identity: { pid in
            guard pid == 800 else { return nil }
            reads += 1
            return self.identity(800, "/opt/bin/node", started: reads == 1 ? 500 : 900)
        }, details: { _ in .init() })
        XCTAssertEqual(changing?.ports, [], "it was replaced while its details were read")
    }

    func testAgentsSystemProcessesOtherUsersAndThermoCannotBeEnded() throws {
        XCTAssertFalse(try ports([800: identity(800, "/opt/bin/claude")], argv: ["claude"])[0].endable)
        XCTAssertFalse(try ports([800: identity(800, "/opt/bin/node")], argv: ["node", "/lib/@openai/codex/bin/codex.js"])[0].endable)
        XCTAssertFalse(try ports([800: identity(800, "/usr/libexec/rapportd")])[0].endable)
        XCTAssertFalse(try ports([800: identity(800, "/opt/bin/node", uid: getuid() + 1)])[0].endable)
        XCTAssertFalse(try ports([800: identity(800, "/Applications/Thermo.app/Contents/MacOS/Thermo")])[0].endable)
    }

    func testSearchByPortProgramProjectAndPID() throws {
        let row = try ports([800: identity(800, "/opt/bin/node")])[0]
        for query in ["", "3000", ":300", "30", "NODE", "site", "tcp", "800"] { XCTAssertTrue(row.matches(query), query) }
        for query in ["000", ":800", "python", "3001"] { XCTAssertFalse(row.matches(query), query) }
    }
}
