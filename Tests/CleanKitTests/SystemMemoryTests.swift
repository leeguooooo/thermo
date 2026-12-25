@testable import CleanKit
@testable import AgentCore
import ThermoL10n
import XCTest

/// Issue #141: a root daemon (`fseventsd`) leaked 10 GB and no list or advice mentioned it.
final class SystemMemoryTests: XCTestCase {
    let gb = 1_048_576
    let fseventsd = "/System/Library/Frameworks/CoreServices.framework/Versions/A/Frameworks/FSEvents.framework/Versions/A/Support/fseventsd"

    override func setUp() { L10n.override = .english; SessionActivity.current = SessionActivity(home: "/nonexistent-thermo-test") }
    override func tearDown() { L10n.override = nil; SessionActivity.current = SessionActivity() }

    let output = """
    Processes: 6 total, 1 running, 5 sleeping, 40 threads
    PhysMem: 15G used (4708M wired, 6302M compressor), 322M unused.

    PID    UID MEM   CMPRS COMMAND
    347    0   10G+  8736M fseventsd
    415    88  993M  473M- WindowServer
    900    501 2679M 2676M Example Helper (
    0      0   77M   0B    kernel_task
    51     0   1072K 880K  exampled
    """

    var tight: SlowdownSystem {
        SlowdownSystem(memoryBytes: 16 << 30, swapUsed: 24 << 30, swapTotal: 26 << 30, pressure: .warning, load1: 4, cores: 10)
    }

    func result(_ output: String, status: Int32 = 0) -> CommandRunner.Result {
        .init(status: status, output: output, timedOut: false, cancelled: false)
    }

    func read(_ output: String, status: Int32 = 0) -> SystemMemory {
        SystemMemory.read(user: 501, run: { _ in self.result(output, status: status) }, path: { $0 == 347 ? self.fseventsd : nil })
    }

    func testTopOutputGivesOtherUsersProcessesWithTheirCompressedPart() {
        let m = read(output)
        XCTAssertTrue(m.available)
        XCTAssertEqual(m.processes.map(\.name), ["fseventsd", "WindowServer", "exampled"], "own processes and the kernel are left out")
        XCTAssertEqual(m.processes[0], .init(pid: 347, uid: 0, name: "fseventsd", executable: fseventsd, footprintKB: 10 * gb, compressedKB: 8736 * 1024))
        XCTAssertEqual(m.processes[1].compressedKB, 473 * 1024)
        XCTAssertEqual(m.processes[2].footprintKB, 1072)
        XCTAssertEqual(m.listed.map(\.pid), [347, 415])
        XCTAssertEqual(m.find("347")?.name, "fseventsd")
        XCTAssertEqual(m.find("fsevents")?.pid, 347)
        XCTAssertNil(m.find("900"))
    }

    func testUnreadableOutputIsNotTakenForNoSystemProcesses() {
        XCTAssertFalse(read(output, status: 1).available)
        XCTAssertFalse(read("").available)
        XCTAssertFalse(read("PID UID MEM CMPRS COMMAND\n900 501 5M 1M example").available, "no root process at all means it was not read")
        let d = SlowdownDiagnosis.diagnose([], system: tight, systemMemory: read(""), me: 1)
        XCTAssertEqual(d.systemUncounted, true)
        XCTAssertTrue(d.headline.contains(SystemMemory.unavailableText), d.headline)
    }

    /// The process list as the kernel gives it: the daemon is there with no memory reading.
    func processes() -> [SlowdownProcess] {
        var ps = [SlowdownProcess(pid: 347, ppid: 1, uid: 0, name: "fseventsd", executable: fseventsd, elapsed: 1_200_000),
                  SlowdownProcess(pid: 700, ppid: 1, name: "Example Browser", executable: "/Applications/Example Browser.app/Contents/MacOS/Example Browser",
                                  footprintKB: 3 * gb, elapsed: 20_000)]
        for i in 0..<6 {
            ps.append(.init(pid: 800 + Int32(i), ppid: 1, name: "example-mcp", executable: "/opt/tools/example-mcp", argv: ["example-mcp"],
                            footprintKB: 300 * 1024, elapsed: 9_000))
        }
        return ps
    }

    func testLeakingRootDaemonComesFirstAndUnrelatedAppsAreOnlyNoted() throws {
        let d = SlowdownDiagnosis.diagnose(processes(), system: tight, systemMemory: read(output), me: 1)
        XCTAssertEqual(d.culprits.map(\.name), ["fseventsd"])
        let c = try XCTUnwrap(d.culprits.first)
        XCTAssertEqual(c.kind, .systemDaemon)
        XCTAssertEqual(c.memoryKB, 10 * gb)
        XCTAssertTrue(c.evidence.contains("root") && c.evidence.contains("compressed"), c.evidence)
        XCTAssertTrue(d.headline.contains("fseventsd"), d.headline)
        XCTAssertFalse(d.headline.contains("Example"), d.headline)
        XCTAssertEqual(Set(d.also.map(\.kind)), [.heavyApp, .idleMCP])
        XCTAssertNil(d.systemUncounted)
    }

    func testDaemonIsOnlyPointedOutNeverEnded() throws {
        let d = SlowdownDiagnosis.diagnose(processes(), system: tight, systemMemory: read(output), me: 1)
        let c = try XCTUnwrap(d.culprits.first { $0.kind == .systemDaemon })
        XCTAssertEqual(c.action, .review)
        XCTAssertNil(c.identities)
        XCTAssertEqual(c.command, "sudo killall fseventsd")
        let plan = MemoryReliefPlan(d)
        XCTAssertEqual(plan.steps.first { $0.culprit.kind == .systemDaemon }?.tier, .manual)
        XCTAssertFalse(plan.safeIdentities.contains { $0.pid == 347 })
        XCTAssertFalse(SlowdownFix.endable(processes()[0], me: 1))
    }

    func testOtherDaemonsGetNoCommand() throws {
        let other = SystemMemory(processes: [.init(pid: 52, uid: 0, name: "exampled", executable: "/usr/libexec/exampled", footprintKB: 5 * gb),
                                             .init(pid: 53, uid: 0, name: "fseventsd", executable: "/opt/example/fseventsd", footprintKB: 4 * gb, compressedKB: 6 * gb),
                                             .init(pid: 415, uid: 88, name: "WindowServer", footprintKB: 6 * gb)])
        let d = SlowdownDiagnosis.diagnose([], system: tight, systemMemory: other, me: 1)
        XCTAssertEqual(d.culprits.map(\.name), ["exampled", "fseventsd"], "WindowServer's memory is other programs' windows")
        XCTAssertTrue(d.culprits.allSatisfy { $0.command == nil && $0.freesKB == 0 })
        XCTAssertTrue(d.culprits[0].guidance.contains("Restart the Mac"), d.culprits[0].guidance)
        XCTAssertTrue(d.culprits[1].guidance.contains("not part of macOS"), "same name, somebody else's program")
        XCTAssertFalse(d.culprits[1].evidence.contains("compressed"), "top can report more compressed than footprint; that is not shown")
        XCTAssertEqual(MemoryReliefPlan(d).steps.count, 2, "still shown although ending it is not offered")
    }

    func testCalmMacIsNotRead() {
        let calm = SlowdownSystem(memoryBytes: 16 << 30, swapUsed: 0, swapTotal: 0, pressure: .normal, load1: 1, cores: 10)
        let d = SlowdownDiagnosis.live([], system: calm, systemMemory: { XCTFail("top costs a second of CPU"); return .init(processes: []) })
        XCTAssertTrue(d.culprits.isEmpty)
    }

    func testReadingIsReusedUntilItAgesOrABigProcessIsGone() {
        let now = Date()
        let m = SystemMemory(sampled: now, processes: [.init(pid: 347, uid: 0, name: "fseventsd", executable: fseventsd, footprintKB: 10 * gb)])
        XCTAssertTrue(m.reusable(maxAge: 240, now: now.addingTimeInterval(100), path: { _ in self.fseventsd }))
        XCTAssertFalse(m.reusable(maxAge: 240, now: now.addingTimeInterval(300), path: { _ in self.fseventsd }))
        XCTAssertFalse(m.reusable(maxAge: 240, now: now.addingTimeInterval(100), path: { _ in nil }), "restarted: read again")
    }

    func testLiveReadingSeesRootProcesses() {
        let m = SystemMemory.read()
        XCTAssertTrue(m.available)
        XCTAssertTrue(m.processes.contains { $0.uid == 0 && $0.footprintKB > 0 })
        XCTAssertFalse(m.processes.contains { $0.uid == getuid() })
    }
}
