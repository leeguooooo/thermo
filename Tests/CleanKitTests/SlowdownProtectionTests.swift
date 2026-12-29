@testable import CleanKit
import AgentCore
import XCTest

final class SlowdownProtectionTests: XCTestCase {
    private func worker(_ pid: Int32) -> SlowdownProcess {
        .init(pid: pid, ppid: 77, name: "lua53", executable: "/project/bin/lua53",
              argv: ["lua53", "fleet_cmp.lua"], cpu: 60, started: Date(timeIntervalSince1970: 100))
    }

    func testOnlySimulatorEnvironmentMarkerCounts() {
        let marker = "SIMULATOR_UDID=12345678-1234-1234-1234-123456789ABC"
        let bytes = Array("/usr/libexec/example\0\0example\0\(marker)\0".utf8)
        XCTAssertTrue(SlowdownProtection.simulatorMarker(bytes, argc: 1))
        XCTAssertFalse(SlowdownProtection.simulatorMarker(bytes, argc: 2))
        XCTAssertFalse(SlowdownProtection.simulatorMarker([], argc: 1))
    }

    func testPressureNeedsTwoSamplesAndRecoveryNeedsThree() {
        var p = SlowdownProtection.Pressure()
        p.update(cpu: 96, swapRate: 0, memory: .normal)
        XCTAssertFalse(p.active)
        p.update(cpu: 60, swapRate: 100, memory: .warning)
        XCTAssertTrue(p.active)
        for _ in 0..<2 { p.update(cpu: 40, swapRate: 0, memory: .normal) }
        XCTAssertTrue(p.active)
        p.update(cpu: 40, swapRate: 0, memory: .normal)
        XCTAssertFalse(p.active)
        p.update(cpu: nil, swapRate: nil, memory: .critical)
        XCTAssertTrue(p.active)
    }

    func testNoSessionsOrUnknownProcesses() {
        for name in ["rex", "claude", "codex", "zsh", "ssh", "tmux", "node", "Thermo", "launchd_sim", "python"] {
            var p = worker(42)
            p.name = name
            p.executable = "/bin/" + name
            XCTAssertNil(SlowdownProtection.worker(p))
        }
        var p = worker(42)
        p.uid = 0
        XCTAssertNil(SlowdownProtection.worker(p))
        p = worker(42)
        p.started = nil
        XCTAssertNil(SlowdownProtection.worker(p))
        p = worker(42)
        p.ppid = 1
        XCTAssertNil(SlowdownProtection.worker(p))
        p = worker(42)
        p.argv.append("--mcp")
        XCTAssertNil(SlowdownProtection.worker(p))
        p = worker(42)
        p.argv = ["python", "-m", "pytest", "-q"]
        p.executable = "/opt/python/bin/python3.13"
        XCTAssertNotNil(SlowdownProtection.worker(p))
    }

    func testOnlyRestoreOwnChangesAndNeverFollowReusedPID() {
        let workers = [worker(11), worker(12), worker(13)]
        var live = Dictionary(uniqueKeysWithValues: workers.compactMap(SlowdownProtection.worker).map { ($0.pid, $0) })
        var levels: [Int32: Int32] = [11: 31, 12: 31, 13: 4]
        var changes: [Int32] = []
        let policy = SlowdownProtection(identity: { live[$0] }, priority: { levels[$0] }) { pid, bg in
            changes.append(pid)
            levels[pid] = bg ? 4 : 31
            return true
        }
        policy.reconcile([worker(11)], active: true)
        XCTAssertTrue(changes.isEmpty)
        policy.reconcile(workers, active: true)
        policy.reconcile(workers, active: true)
        XCTAssertEqual(changes, [11,12])
        live[11]?.started = Date()
        policy.reset()
        XCTAssertEqual(changes, [11,12,12])
        XCTAssertEqual(levels[12], 31)
        XCTAssertEqual(levels[13], 4)
    }

    func testFailedChangeIsNeverUndoneAndRestoreCanRetry() {
        let workers = [worker(11), worker(12)]
        let live = Dictionary(uniqueKeysWithValues: workers.compactMap(SlowdownProtection.worker).map { ($0.pid, $0) })
        var level: Int32 = 31
        var attempts: [Int32] = []
        let policy = SlowdownProtection(identity: { live[$0] }, priority: { _ in level }) { pid, bg in
            if bg { return pid == 12 }
            attempts.append(pid)
            return attempts.count == 2
        }
        policy.reconcile(workers, active: true)
        level = 4
        for _ in 0..<3 { policy.reset() }
        XCTAssertEqual(attempts, [12,12])
    }
}
