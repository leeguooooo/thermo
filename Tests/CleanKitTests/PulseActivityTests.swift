import XCTest
@testable import CleanKit
import AgentCore
import ThermoL10n

final class PulseActivityTests: XCTestCase {
    func testOnlyALiveViewMeasuresAgainAfterALongPause() {
        func short(_ last: UInt64?, _ now: UInt64, _ limit: TimeInterval?) -> Bool {
            PulseSampler.needsShortWindow(last: last, now: now, longestWindow: limit)
        }
        let second: UInt64 = 1_000_000_000
        XCTAssertTrue(short(nil, second, nil)); XCTAssertTrue(short(nil, second, 15))
        XCTAssertFalse(short(second, 4 * second, 15))
        XCTAssertTrue(short(second, 600 * second, 15))
        XCTAssertFalse(short(second, 301 * second, nil), "the history samples every five minutes on battery")
    }

    func testSimulatorUsesWholeTreeBeforeShortlisting() throws {
        var processes = [ProcessUsage(pid: 10, uid: 501, name: "launchd_sim"),
                         ProcessUsage(pid: 11, ppid: 10, uid: 501, name: "SpringBoard"),
                         ProcessUsage(pid: 12, ppid: 10, uid: 502, name: "other"),
                         ProcessUsage(pid: 13, uid: 501, name: "launchd_sim"),
                         ProcessUsage(pid: 14, ppid: 13, uid: 501, name: "sharingd"),
                         ProcessUsage(pid: 15, uid: 501, name: "diskimagesiod")]
        for pid in 100...241 {
            processes.append(ProcessUsage(pid: Int32(pid), ppid: 11, uid: 501, name: "helper"))
        }
        let sim = try XCTUnwrap(MachinePulse.SimulatorActivity.busiest(in: processes, uid: 501) { p in
            p.name == "launchd_sim" ? 0 : p.pid == 11 ? 11 : 5
        })
        XCTAssertEqual(sim.launchPID, 10)
        XCTAssertEqual(sim.processCount, 144)
        XCTAssertEqual(sim.cpu, 721)
        XCTAssertNil(MachinePulse.SimulatorActivity.busiest(in: processes, uid: 502) { _ in 10 })
    }

    func testInstallRequiresSameDeviceAndKeepsOnlyAppName() {
        let id = UUID().uuidString
        let boot = ["launchd_sim", "/tmp/CoreSimulator/Devices/\(id)/data/var/run/launchd_bootstrap.plist"]
        func app(_ target: String) -> String? {
            MachinePulse.SimulatorActivity.installation(bootstrap: boot, command: [
                "/tools/simctl", "install", target, "/private/project/Example.app/"
            ])
        }
        XCTAssertEqual(app(id.lowercased()), "Example.app")
        XCTAssertNil(app("booted"))
        XCTAssertNil(app(UUID().uuidString))
    }

    func testParallelWorkersIncludingGrandchildren() {
        var processes = [ProcessUsage(pid: 10, uid: 501, name: "Python")]
        for pid in 11...18 {
            processes.append(ProcessUsage(pid: Int32(pid), ppid: 10, uid: 501, name: "sh"))
            processes.append(ProcessUsage(pid: Int32(pid + 20), ppid: Int32(pid), uid: 501, name: "lua"))
        }
        processes.append(ProcessUsage(pid: 50, ppid: 11, uid: 502, name: "unrelated"))
        let tasks = MachinePulse.ParallelTask.sample(processes, byPid: Dictionary(uniqueKeysWithValues: processes.map { ($0.pid, $0) }),
                                                     cpu: { $0.name == "sh" ? 0 : 20 }, label: { _ in "run_all.py" })
        XCTAssertEqual(tasks.count, 1)
        XCTAssertEqual(tasks.first?.cpu, 160)
        XCTAssertEqual(tasks.first?.workers, 8)
        var pulse = MachinePulse(load1: 43, load5: 100, cores: 10, thermal: .nominal, memory: .warning,
                                 swapUsedMB: 10000, hogs: [], sampled: Date())
        pulse.activity = .init(seconds: 3, cpuBusyPercent: 98, swapInMiBPerSecond: 0,
                               swapOutMiBPerSecond: 0, simulator: nil, parallelTasks: tasks)
        XCTAssertEqual(pulse.nextStep?.kind, "reviewParallelWork")
        XCTAssertTrue(pulse.culpritText?.contains("run_all.py") == true)
        pulse.activity = .init(seconds: 3, cpuBusyPercent: 30, swapInMiBPerSecond: 0,
                               swapOutMiBPerSecond: 0, simulator: nil, parallelTasks: tasks)
        XCTAssertFalse(pulse.showsParallelWork)
    }

    func testWindowRatesAndInvalidCounters() throws {
        let old = PulseCounters(ticks: [0,0,0,0], swap: (100,100))
        let new = PulseCounters(ticks: [30,50,20,0], swap: (6500,3300))
        let a = try XCTUnwrap(new.activity(since: old, seconds: 2, simulator: nil, pageSize: 16384))
        XCTAssertEqual(a.swapInMiBPerSecond, 50)
        XCTAssertEqual(a.swapOutMiBPerSecond, 25)
        XCTAssertEqual(a.cpuBusyPercent, 80)
        XCTAssertNil(old.activity(since: new, seconds: 2, simulator: nil)?.swapInMiBPerSecond)
        XCTAssertNil(new.activity(since: old, seconds: 61, simulator: nil))
        XCTAssertNil(new.activity(since: old, seconds: 0, simulator: nil))
    }

    func testIncidentAndShutdown() throws {
        let browser = MachinePulse.Hog(id: "a", name: "Chrome", cpu: 10, memoryKB: 3980000,
                                       pids: [20], quittable: true)
        let helper = MachinePulse.Hog(id: "b", name: "sharingd", cpu: 187, memoryKB: 58000,
                                      pids: [21], quittable: false)
        var pulse = MachinePulse(load1: 625, load5: 270, cores: 10, thermal: .nominal, memory: .warning,
                                 swapUsedMB: 12913, hogs: [helper, browser], sampled: Date())
        pulse.activity = .init(seconds: 2, cpuBusyPercent: 100, swapInMiBPerSecond: 120,
                               swapOutMiBPerSecond: 184, simulator: .init(launchPID: 76175, processCount: 144, cpu: 721))
        XCTAssertEqual(pulse.nextStep?.kind, "reviewSimulator")
        XCTAssertNil(pulse.nextStep?.program)
        XCTAssertTrue(pulse.culpritText?.contains("76175") == true)
        XCTAssertFalse(pulse.culpritText?.contains("Chrome") == true)
        XCTAssertTrue(pulse.prioritizesLiveSummary)
        pulse.activity = .init(seconds: 2, cpuBusyPercent: 100, swapInMiBPerSecond: 120,
                               swapOutMiBPerSecond: 184, simulator: nil)
        XCTAssertEqual(pulse.verdict, .memory)
        XCTAssertEqual(pulse.nextStep?.kind, "reviewMemory")
        XCTAssertNil(pulse.nextStep?.program)
        XCTAssertTrue(pulse.culpritText?.contains("184.0") == true)
        pulse.diskFreeBytes = 100
        XCTAssertEqual(pulse.nextStep?.kind, "freeDisk")
        pulse.thermal = .critical
        XCTAssertEqual(pulse.verdict, .hot)
        XCTAssertEqual(pulse.nextStep?.kind, "pauseWork")
        XCTAssertFalse(pulse.culpritText?.contains("184.0") == true)
        pulse.thermal = .nominal
        pulse.diskFreeBytes = nil
        pulse.memory = .normal
        pulse.activity = .init(seconds: 2, cpuBusyPercent: 20, swapInMiBPerSecond: 0,
                               swapOutMiBPerSecond: 0, simulator: nil)
        XCTAssertFalse(pulse.hasLivePressureEvidence)
        XCTAssertNil(pulse.nextStep?.program)
        pulse.load1 = 2
        XCTAssertEqual(pulse.verdict, .ok)
        XCTAssertNil(pulse.nextStep)
    }
}
