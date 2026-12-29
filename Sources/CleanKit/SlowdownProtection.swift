import AgentCore
import Darwin
import Foundation

/// One owner on the recorder's serial queue. No signals or process-group operations.
package final class SlowdownProtection {
    struct Pressure {
        var hot = 0, calm = 0
        var active = false

        mutating func update(cpu: Double?, swapRate: Double?, memory: MachinePulse.Memory) {
            let busy = (cpu ?? 0) >= 92 || (memory.isHigh && (swapRate ?? 0) >= 32)
            hot = busy ? hot + 1 : 0
            calm = (cpu ?? 100) < 80 && (swapRate ?? 100) < 16 && !memory.isHigh ? calm + 1 : 0
            if hot >= 2 || memory == .critical { active = true }
            if calm >= 3 { active = false }
        }
    }

    private var pressure = Pressure()
    private var baseline: (time: TimeInterval, counters: PulseCounters)?
    private var previous: [Int32: ProcessUsage] = [:]
    private var held: [Int32: ProcessIdentity] = [:]
    private let identity: (Int32) -> ProcessIdentity?
    private let priority: (Int32) -> Int32?
    private let apply: (Int32, Bool) -> Bool

    package convenience init() {
        self.init(identity: ProcessTable.identity, priority: Self.priority) { pid, background in
            // Unlike nice, Darwin background policy is reversible without root.
            setpriority(PRIO_DARWIN_PROCESS, id_t(pid), background ? PRIO_DARWIN_BG : 0) == 0
        }
    }

    init(identity: @escaping (Int32) -> ProcessIdentity?, priority: @escaping (Int32) -> Int32?,
         apply: @escaping (Int32, Bool) -> Bool) {
        self.identity = identity
        self.priority = priority
        self.apply = apply
    }

    static func priority(_ pid: Int32) -> Int32? {
        var task = proc_taskinfo()
        let size = Int32(MemoryLayout<proc_taskinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &task, size) == size else { return nil }
        return task.pti_priority
    }

    /// An executable allowlist plus worker-specific arguments. Never select a shell,
    /// terminal, session, generic interpreter, supervisor or an entire process tree.
    static func worker(_ p: SlowdownProcess) -> ProcessIdentity? {
        guard p.pid > 1, p.ppid > 1, p.uid == getuid(), p.uid != 0, p.cpu >= 10,
              let started = p.started, let path = p.executable, path.hasPrefix("/"),
              !path.contains("/CoreSimulator/"), !path.hasPrefix("/System/"),
              !SlowdownDiagnosis.isAgentSession(p), !SlowdownDiagnosis.isAppServer(p),
              !SlowdownDiagnosis.isMCP(p) else { return nil }
        let args = p.argv.dropFirst()
        switch (path as NSString).lastPathComponent.lowercased() {
        case "swift-frontend": guard args.contains("-frontend") else { return nil }
        case "clang", "clang++": guard args.contains("-cc1") else { return nil }
        case "rustc": guard args.contains("--crate-name") else { return nil }
        case "lua", "lua53", "lua5.3":
            guard let script = args.first, script.hasSuffix(".lua"),
                  script.hasSuffix("_test.lua") || script.hasSuffix("_cmp.lua") ||
                  (script as NSString).lastPathComponent == "sim.lua" else { return nil }
        case "python", "python3", "python3.13", "python3.14", "python3.15":
            guard args.starts(with: ["-m", "pytest"]) || args.first?.hasSuffix("/pytest") == true else { return nil }
        default: return nil
        }
        return ProcessIdentity(pid: p.pid, uid: p.uid, started: started, executable: path)
    }

    func reconcile(_ workers: [SlowdownProcess], active: Bool) {
        for (pid, original) in held {
            guard let live = identity(pid) else { continue }
            if live != original { held[pid] = nil; continue }
            guard !active, let level = priority(pid) else { continue }
            if level != 4 || (identity(pid) == original && apply(pid, false)) { held[pid] = nil }
        }
        guard active else { return }
        let candidates = workers.compactMap(Self.worker)
        guard candidates.count >= 2 else { return }
        for id in candidates where held[id.pid] == nil {
            guard priority(id.pid) == 31, identity(id.pid) == id else { continue }
            if apply(id.pid, true) { held[id.pid] = id }
        }
    }

    package func reset() {
        baseline = nil
        previous.removeAll()
        pressure = Pressure()
        reconcile([], active: false)
    }

    // Some simulator services have a host /usr/libexec path. Look only for a
    // valid device marker after argv. Never log or retain environment values.
    static func simulatorMarker(_ bytes: [UInt8], argc: Int) -> Bool {
        guard argc > 0, let end = bytes.firstIndex(of: 0),
              let first = bytes[(end + 1)...].firstIndex(where: { $0 != 0 }) else { return false }
        let prefix = "SIMULATOR_UDID=".utf8
        for value in bytes[first...].split(separator: 0, omittingEmptySubsequences: false).dropFirst(argc)
        where value.count == prefix.count + 36 && value.starts(with: prefix) {
            if UUID(uuidString: String(decoding: value.dropFirst(prefix.count), as: UTF8.self)) != nil { return true }
        }
        return false
    }

    private func simulatorService(_ row: ProcessUsage) -> Bool {
        guard let id = identity(row.pid), id.started == row.started, id.uid == getuid() else { return false }
        if id.executable.contains("/CoreSimulator/Volumes/") && id.executable.contains("/RuntimeRoot/") { return true }
        guard id.executable.hasPrefix("/usr/libexec/") else { return false }
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, row.pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 4, size <= 1_048_576 else { return false }
        var data = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &data, &size, nil, 0) == 0, size > 4, identity(row.pid) == id else { return false }
        let argc = data.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) }
        return Self.simulatorMarker(Array(data[4..<size]), argc: Int(argc))
    }

    /// Five-second counter deltas, independent of the slower history recorder.
    /// Only inspect processes under pressure. Return true for a possible simulator
    /// remnant, which is advisory only, even if every service has been adopted.
    package func poll(allowed: () -> Bool) -> Bool {
        let now = ProcessInfo.processInfo.systemUptime
        let old = baseline, counters = PulseCounters.read()
        baseline = (now, counters)
        guard let old, let activity = counters.activity(since: old.counters, seconds: now - old.time, simulator: nil) else {
            pressure = Pressure()
            previous.removeAll()
            reconcile([], active: false)
            return false
        }
        let rate = activity.swapInMiBPerSecond.flatMap { input in activity.swapOutMiBPerSecond.map { input + $0 } }
        pressure.update(cpu: activity.cpuBusyPercent, swapRate: rate, memory: MachinePulse.memoryLevel())
        guard pressure.active || pressure.hot > 0 else {
            previous.removeAll()
            reconcile([], active: false)
            return false
        }
        let rows = ProcessTable.usage()
        let parents = Set(rows.map(\.ppid))
        var workers: [SlowdownProcess] = []
        var simulatorCPU = 0.0
        let noSimulator = !rows.contains { $0.name == "launchd_sim" }
        for row in rows where pressure.active && row.cpuAvailable {
            guard let before = previous[row.pid], before.cpuAvailable, before.started == row.started,
                  row.cpuNanos > before.cpuNanos else { continue }
            let cpu = Double(row.cpuNanos - before.cpuNanos) / (now - old.time) / 1e7
            if noSimulator && row.ppid == 1 && cpu >= 1,
               simulatorService(row) { simulatorCPU += cpu }
            guard cpu >= 10, row.ppid > 1, !parents.contains(row.pid) else { continue }
            let details = ProcessTable.details(row.pid)
            workers.append(.init(pid: row.pid, ppid: row.ppid, uid: row.uid, name: row.name,
                                 executable: details.executable, argv: details.argv, cpu: cpu, started: row.started))
        }
        previous = Dictionary(rows.map { ($0.pid, $0) }, uniquingKeysWith: { a, _ in a })
        if !rows.isEmpty { held = held.filter { previous[$0.key] != nil || identity($0.key) != nil } }
        guard allowed() else { reset(); return false }
        reconcile(workers, active: pressure.active)
        return simulatorCPU >= 50
    }
}
