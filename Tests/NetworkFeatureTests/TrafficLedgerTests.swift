import AgentCore
import CleanKit
import XCTest
@testable import NetworkFeature

final class TrafficLedgerTests: XCTestCase {
    /// Processes the kernel would report; tests change them between samples.
    private final class Processes: @unchecked Sendable {
        var running: [Int32: ProcessIdentity] = [:]
        func set(_ pid: Int32, _ executable: String, started: TimeInterval = 100) {
            running[pid] = .init(pid: pid, uid: 501, started: Date(timeIntervalSince1970: started), executable: executable)
        }
        var lookup: TrafficLookup {
            .init(identity: { self.running[$0] }, exists: { self.running[$0] != nil },
                  owner: { pid, name, identity in TrafficLookup.describe(name: name, uid: 501, details: .init(executable: identity?.executable, argv: [], cwd: "/work/site"), pid: pid) })
        }
    }
    private let processes = Processes()
    private var ledger = TrafficLedger()
    private var second: UInt64 = 0

    private func sample(_ rows: [(Int32, String, UInt64, UInt64)], after seconds: UInt64 = 2) -> TrafficSnapshot {
        second += seconds
        return ledger.apply(.init(rows: rows.map { .init(pid: $0.0, name: $0.1, bytesIn: $0.2, bytesOut: $0.3) }),
                            at: second * 1_000_000_000, lookup: processes.lookup)
    }

    func testFirstSampleIsOnlyTheStartingPoint() {
        processes.set(10, "/opt/tool")
        let first = sample([(10, "tool", 5_000, 900)])
        XCTAssertFalse(first.measured); XCTAssertNil(first.inRate); XCTAssertEqual(first.bytesIn, 0)
        XCTAssertNil(first.programs.first?.inRate)
        let next = sample([(10, "tool", 7_000, 1_000)])
        XCTAssertEqual(next.inRate, 1_000); XCTAssertEqual(next.outRate, 50)
        XCTAssertEqual(next.bytesIn, 2_000); XCTAssertEqual(next.bytesOut, 100)
        XCTAssertEqual(next.programs.first?.processes.first?.folder, "/work/site")
    }

    func testAppHelpersFormOneProgramAndANewProcessCountsFromItsStart() {
        processes.set(10, "/Applications/Fixture.app/Contents/MacOS/Fixture")
        _ = sample([(10, "Fixture", 0, 0)])
        processes.set(11, "/Applications/Fixture.app/Contents/Frameworks/Fixture Helper.app/Contents/MacOS/Fixture Helper", started: 200)
        let next = sample([(10, "Fixture", 10, 0), (11, "Fixture Helper", 400, 0)])
        XCTAssertEqual(next.programs.map(\.name), ["Fixture"])
        XCTAssertEqual(next.programs[0].app, "/Applications/Fixture.app")
        XCTAssertEqual(next.programs[0].processes.count, 2)
        XCTAssertEqual(next.programs[0].bytesIn, 410)
        XCTAssertNil(next.programs[0].processes[0].folder)
    }

    func testReusedPIDStartsANewProcessAndKeepsTheOldTotal() {
        processes.set(10, "/opt/tool")
        _ = sample([(10, "tool", 1_000, 0)])
        _ = sample([(10, "tool", 3_000, 0)])
        processes.set(10, "/opt/tool", started: 500)
        let reused = sample([(10, "tool", 300, 0)])
        let program = reused.programs[0]
        XCTAssertEqual(program.processes.map(\.bytesIn), [300])
        XCTAssertEqual(program.endedCount, 1); XCTAssertEqual(program.endedIn, 2_000)
        XCTAssertEqual(program.bytesIn, 2_300)
        XCTAssertEqual(reused.inRate, 150)
    }

    func testReusedPIDWithAnotherNameBelongsToTheOtherProgram() {
        processes.set(10, "/opt/tool")
        _ = sample([(10, "tool", 0, 0)]); _ = sample([(10, "tool", 50, 0)])
        processes.set(10, "/opt/other", started: 500)
        let next = sample([(10, "other", 70, 0)])
        XCTAssertEqual(next.programs.map(\.name).sorted(), ["other", "tool"])
        XCTAssertEqual(next.programs.first { $0.name == "tool" }?.processes.count, 0)
        XCTAssertEqual(next.programs.first { $0.name == "tool" }?.bytesIn, 50)
        XCTAssertEqual(next.programs.first { $0.name == "other" }?.bytesIn, 70)
    }

    func testExecDoesNotCountEarlierBytesAgain() {
        processes.set(10, "/bin/launcher")
        _ = sample([(10, "launcher", 9_000, 0)])
        processes.set(10, "/opt/tool")
        let next = sample([(10, "tool", 9_100, 0)])
        XCTAssertEqual(next.bytesIn, 100)
    }

    func testAnUnexplainedDropAddsNothing() {
        processes.set(10, "/opt/tool")
        _ = sample([(10, "tool", 9_000, 0)])
        XCTAssertEqual(sample([(10, "tool", 4_000, 0)]).bytesIn, 0)
        XCTAssertEqual(sample([(10, "tool", 4_500, 0)]).bytesIn, 500)
    }

    func testExitedProcessKeepsItsBytesAndAQuietOneStaysListed() {
        processes.set(10, "/opt/tool"); processes.set(11, "/opt/idle")
        _ = sample([(10, "tool", 0, 0), (11, "idle", 0, 0)])
        _ = sample([(10, "tool", 800, 0), (11, "idle", 60, 0)])
        processes.running[10] = nil
        let next = sample([])
        XCTAssertEqual(next.bytesIn, 860); XCTAssertEqual(next.inRate, 0)
        XCTAssertEqual(next.programs.first { $0.name == "tool" }?.processes.count, 0)
        XCTAssertEqual(next.programs.first { $0.name == "idle" }?.processes.count, 1)
        // Its connections closed and nettop started the counter over.
        XCTAssertEqual(sample([(11, "idle", 40, 0)]).programs.first { $0.name == "idle" }?.bytesIn, 100)
    }

    func testPauseKeepsTotalsButCountsNothingThatHappenedMeanwhile() {
        processes.set(10, "/opt/tool")
        _ = sample([(10, "tool", 0, 0)]); _ = sample([(10, "tool", 500, 0)])
        ledger.rebase()
        let resumed = sample([(10, "tool", 90_000, 0)], after: 600)
        XCTAssertFalse(resumed.measured); XCTAssertEqual(resumed.bytesIn, 500)
        XCTAssertEqual(sample([(10, "tool", 90_100, 0)]).bytesIn, 600)
    }

    func testProcessWithoutReadableIdentityIsStillCounted() {
        _ = sample([(470, "mDNSResponder", 10, 10)])
        let next = sample([(470, "mDNSResponder", 30, 10)])
        XCTAssertEqual(next.programs.map(\.name), ["mDNSResponder"]); XCTAssertEqual(next.bytesIn, 20)
    }

    func testSortingAndSearch() {
        func program(_ name: String, _ rate: Double, _ total: UInt64, pid: Int32) -> TrafficProgram {
            .init(id: name, name: name, processes: [.init(id: name, pid: pid, label: name, folder: "~/work/" + name, inRate: rate, outRate: 0, bytesIn: total, bytesOut: 0)])
        }
        let all = [program("beta", 5, 1, pid: 21), program("alpha", 0, 90, pid: 22), program("gamma", 0, 95, pid: 215)]
        XCTAssertEqual(TrafficSort.speed.ordered(all, search: "").map(\.name), ["beta", "gamma", "alpha"])
        XCTAssertEqual(TrafficSort.total.ordered(all, search: "").map(\.name), ["gamma", "alpha", "beta"])
        XCTAssertEqual(TrafficSort.name.ordered(all, search: "").map(\.name), ["alpha", "beta", "gamma"])
        XCTAssertEqual(TrafficSort.name.ordered(all, search: " 21 ").map(\.name), ["beta"])
        XCTAssertEqual(TrafficSort.name.ordered(all, search: "WORK/al").map(\.name), ["alpha"])
    }
}
