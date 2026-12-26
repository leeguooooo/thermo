import Darwin
import Foundation
import CryptoKit

/// "Why is this Mac slow?": load against cores, thermal throttling, memory pressure and the
/// programs using the most CPU (helpers folded into their app). Shared by the app's Overview card
/// and `thermo pulse`.
public struct MachinePulse: Codable, Sendable, Equatable {
    /// One program: an app with all its helper processes, or a single command-line process.
    public struct Hog: Codable, Sendable, Equatable, Identifiable {
        public var id: String
        public var name: String
        /// Percent of one core (200 = two cores busy).
        public var cpu: Double
        /// KiB; the legacy field name is kept for JSON compatibility.
        public var memoryKB: Int
        public var pids: [Int32]
        /// The .app for GUI programs; quitting goes through the app so it can save its work.
        public var app: String?
        /// False for anything no whole-row action stops: other users' or system processes,
        /// AI agent sessions, Thermo itself. One agent process can still be ended by hand; see `Part.stop`.
        public var quittable: Bool
        /// Where a command-line program runs (its working directory, `~/…`), e.g. the project a test runner belongs to.
        public var project: String? = nil
        /// An observed agent, terminal or editor in its current parent chain ("Claude Code", "Terminal", "Cursor").
        public var owner: String? = nil
        public var owners: [String]? = nil
        /// Resident mappings (RSS), including shared pages; not subtractable from footprint.
        public var residentKB: Int? = nil
        public var memoryMetric: MemoryMetric? = nil
        /// How long it has been running (its longest-lived process).
        public var uptime: TimeInterval? = nil
        /// Chromium/Electron: the highest renderer id, roughly how many pages it has opened since launch.
        public var pagesOpened: Int? = nil
        /// Its biggest processes (apps with several), largest first.
        public var parts: [Part]? = nil
        /// What to do about it, when there is something clear to do.
        public var advice: Advice? = nil
        /// Captured with the reading, for rechecking before an explicit quit/end action.
        public var processIdentities: [ProcessIdentity]? = nil
        public var applicationIdentity: ProcessIdentity? = nil
        /// The same command-line program running in other folders (other rows), so a row is never
        /// mistaken for every copy of the program.
        public var elsewhere: Elsewhere? = nil
        /// Processes counted in this row: every process of the program in this folder (or app).
        public var processCount: Int? = nil

        /// Display names alone cannot identify different inline programs using one runtime.
        public func isSameProgram(as other: Hog) -> Bool {
            name == other.name && (app == nil) == (other.app == nil) && inlineInvocation == other.inlineInvocation
        }

        fileprivate struct Program: Hashable { let name: String; let inline: String? }
        fileprivate var program: Program { Program(name: name, inline: inlineInvocation) }

        private var inlineInvocation: String? {
            let prefix = "cmd:\(name)|inline:"
            guard id.hasPrefix(prefix) else { return nil }
            let suffix = id.dropFirst(prefix.count)
            let digest = suffix.prefix(64)
            guard digest.count == 64, suffix.dropFirst(64).first == "|",
                  digest.allSatisfy({ "0123456789abcdef".contains($0) }) else { return nil }
            return String(digest)
        }
    }

    /// Other rows of the same command-line program, summed.
    public struct Elsewhere: Codable, Sendable, Equatable {
        public var processes: Int
        /// Folders (`~/…`), biggest first.
        public var projects: [String]
        public var memoryKB: Int
        public var memoryMetric: MemoryMetric?
    }

    /// One process of a multi-process app: the GPU process, a renderer (page), an extension …
    public enum MemoryMetric: String, Codable, Sendable { case footprint, residentEstimate, mixed, unavailable }

    public struct Part: Codable, Sendable, Equatable {
        public var pid: Int32
        /// main | GPU | renderer | extension | network | utility | helper
        public var role: String
        public var memoryKB: Int
        public var residentKB: Int?
        public var memoryMetric: MemoryMetric? = nil
        public var cpu: Double
        public var uptime: TimeInterval?
        /// Current parent PID; 1 alone does not distinguish launchd startup from adoption.
        public var ppid: Int32? = nil
        /// True for a command-line process this user may end whose starter has exited (see
        /// `AgentProcess.starterExited`). Never set for apps, agent sessions or protected processes.
        public var starterExited: Bool? = nil
        public var owner: String? = nil
        public var project: String? = nil
        /// How this one process may be stopped by hand; nil for system processes, other users'
        /// processes and Thermo itself, which are never stopped.
        public var stop: Stop? = nil
        /// True for an on-demand system XPC service this user may restart (`SystemService.restartable`).
        /// It is never ended like other processes, so `stop` stays nil.
        public var restartableService: Bool? = nil
    }

    /// `agentSession` is offered only on the Memory page, one process at a time, after a
    /// confirmation that names what is lost. Nothing automatic ends an agent session.
    public enum Stop: String, Codable, Sendable { case end, agentSession }

    public struct Advice: Codable, Sendable, Equatable {
        /// "restart": quit and reopen the app; it restores its windows and frees what it piled up.
        public var kind: String
        public var text: String
        /// Current footprint: an upper bound, since the reopened app will allocate memory again.
        public var freesKB: Int
        /// What happens to its windows: restoresItself (checked), thermoReopensTabs, unknown.
        public var windows: BrowserSession.Windows? = nil
    }

    public enum Memory: String, Codable, Sendable {
        case normal, warning, critical, unknown
        public var isHigh: Bool { self == .warning || self == .critical }
    }
    public enum Thermal: String, Codable, Sendable { case nominal, fair, serious, critical }
    /// The headline, most urgent first.
    public enum Verdict: String, Codable, Sendable { case hot, disk, overloaded, memory, busy, ok }

    public var load1: Double
    public var load5: Double
    public var cores: Int
    public var thermal: Thermal
    public var memory: Memory
    /// MiB; the legacy field name is kept for JSON compatibility.
    public var swapUsedMB: Int
    /// Size of the swap files on disk.
    public var swapTotalMB: Int = 0
    public var hogs: [Hog]
    public var sampled: Date
    /// Raw free space on the startup disk. Capacity alone does not measure I/O stalls.
    public var diskFreeBytes: Int64? = nil
    /// OS-reported capacity for important usage, including estimated reclaimable space.
    public var diskAvailableBytes: Int64? = nil
    public var activity: Activity? = nil

    /// Capacity-warning thresholds, not proof of failed writes or a performance cause.
    public static let diskCriticalBytes: Int64 = 2_000_000_000
    public static let diskLowBytes: Int64 = 5_000_000_000
    var effectiveDiskAvailableBytes: Int64? {
        if let available = diskAvailableBytes, available >= 0 { return available }
        if let free = diskFreeBytes, free >= 0 { return free }
        return nil
    }
    var diskCritical: Bool { effectiveDiskAvailableBytes.map { $0 < Self.diskCriticalBytes } ?? false }

    /// One-minute load divided by active logical processors; this is not CPU utilization.
    public var busy: Double { load1 / Double(max(1, cores)) }

    public var verdict: Verdict {
        if thermal == .serious || thermal == .critical { return .hot }
        if diskCritical { return .disk }
        if memory.isHigh && (memory == .critical || activity?.exchanging == true) { return .memory }
        if busy >= 2 { return .overloaded }
        if memory.isHigh { return .memory }
        if busy >= 1 { return .busy }
        return .ok
    }

    public var verdictText: String {
        let load = String(Int(load1.rounded())), n = String(cores)
        switch verdict {
        case .hot: return tr("macOS reports high thermal pressure")
        case .disk:
            return effectiveDiskAvailableBytes.map { tr("Disk space available is low: %1$@", Self.bytes($0)) }
                ?? tr("Disk space reading is unavailable")
        case .overloaded: return tr("High one-minute system load: %1$@ on %2$@ logical CPUs", load, n)
        case .memory: return tr(memory == .critical ? "macOS reports critical memory pressure" : "macOS reports elevated memory pressure")
        case .busy: return tr("One-minute system load: %1$@ on %2$@ logical CPUs", load, n)
        case .ok: return tr("No warning in the available CPU, memory and thermal readings")
        }
    }

    public struct NextStep: Codable, Sendable, Equatable {
        public let kind: String
        public let program: String?
        public let text: String
    }

    /// A next step tied to the currently observed pressure, rather than any app's age alone.
    public var nextStep: NextStep? {
        if diskCritical, thermal != .serious, thermal != .critical {
            return NextStep(kind: "freeDisk", program: nil,
                            text: tr("Review disk usage (Thermo → Disk, or thermo clean), then check actual available space, memory pressure and workload again."))
        }
        if thermal != .serious && thermal != .critical {
            if simulatorLoad != nil && (busy >= 1 || memory.isHigh) {
                return NextStep(kind: "reviewSimulator", program: nil,
                                text: tr("Check the running Simulator task before interrupting it. Recheck CPU and swap activity after it finishes."))
            }
            if showsParallelWork {
                return NextStep(kind: "reviewParallelWork", program: nil,
                                text: tr("Check the running jobs. Reduce parallelism or stagger them if possible."))
            }
            if memory.isHigh && activity?.exchanging == true {
                return NextStep(kind: "reviewMemory", program: nil,
                                text: tr("Review growing apps in Memory. Check swap activity again after work subsides."))
            }
        }
        if thermal == .serious || thermal == .critical || verdict == .overloaded {
            return NextStep(kind: "pauseWork", program: nil,
                            text: tr("Pause work you can postpone, then check CPU load and thermal pressure again."))
        }
        if memory.isHigh {
            let target = hogs.filter { $0.quittable && $0.memoryMetric != .unavailable && $0.memoryKB >= 512 * 1024 }.max { $0.memoryKB < $1.memoryKB }
            if let target, ChromeInspector.isBrowser(target.name) {
                return NextStep(kind: "inspectBrowser", program: target.name,
                                text: tr("Check %1$@'s pages first; close unused heavy pages before considering a full restart.", target.name))
            }
            if let target {
                return NextStep(kind: "reviewApp", program: target.name,
                                text: tr("If you are not using %1$@, save its work and quit it, then check memory pressure again.", target.name))
            }
            return NextStep(kind: "pauseWork", program: nil,
                            text: tr("Pause work in the apps you control, then check memory pressure again."))
        }
        if busy >= 1 {
            return NextStep(kind: "pauseWork", program: nil,
                            text: tr("Pause work you can postpone, then check CPU load and thermal pressure again."))
        }
        return nil
    }

    /// Observed context for the warning; one snapshot does not establish a causal diagnosis.
    public var culpritText: String? {
        if verdict == .disk, let available = effectiveDiskAvailableBytes {
            return tr("macOS reports %1$@ of available disk space. This may limit writes or swap growth; remaining capacity alone does not explain current load.",
                      Self.bytes(available))
        }
        if thermal == .serious || thermal == .critical {
            return tr("macOS reports high thermal pressure. This sample does not measure CPU throttling or identify a heat source.")
        }
        if hasLivePressureEvidence || verdict == .overloaded, let text = activityText { return text }
        if memory.isHigh {
            let swap = MemoryFormat.string(mebibytes: swapUsedMB)
            if let big = hogs.filter({ $0.memoryMetric != .unavailable && $0.memoryKB > 0 }).max(by: { $0.memoryKB < $1.memoryKB }) {
                return tr("Memory pressure is high; %1$@ of swap is in use. %2$@ uses the most memory in this sample (%3$@).",
                          swap, big.name, MemoryFormat.string(kibibytes: big.memoryKB))
            }
            return tr("Memory pressure is high; %1$@ of swap is in use.", swap)
        }
        // The list can be ordered by memory. Report the highest observed CPU use,
        // rather than calling the first row the cause of a one-minute load average.
        if let top = hogs.filter({ $0.cpu.isFinite && $0.cpu >= 0 }).max(by: { $0.cpu < $1.cpu }),
           top.cpu >= 50 {
            return tr("Current sample: %1$@ uses about %2$@ logical CPUs.", top.name, String(format: "%.1f", top.cpu / 100))
        }
        if busy >= 1 && swapUsedMB >= 4096 {
            if memory == .normal {
                return tr("Memory pressure is normal; %1$@ of swap is in use — size alone does not mean it is swapping now.",
                          MemoryFormat.string(mebibytes: swapUsedMB))
            }
            return tr("Memory pressure is unavailable; %1$@ of swap is in use — size alone does not mean it is swapping now.",
                      MemoryFormat.string(mebibytes: swapUsedMB))
        }
        if busy >= 1 { return tr("Load is high, but no single program stands out.") }
        return nil
    }

    /// Capacity warning using the same OS-reported metric as the headline and threshold.
    public var diskText: String? {
        guard let available = effectiveDiskAvailableBytes, available < Self.diskLowBytes, !diskCritical else { return nil }
        return tr("macOS reports %1$@ of available disk space. Review disk usage before it fills up.", Self.bytes(available))
    }

    static func bytes(_ b: Int64) -> String { ByteCountFormatter.string(fromByteCount: b, countStyle: .file) }

    /// Report configured swap capacity without promising reclaim timing or inferring I/O.
    public var swapDiskText: String? {
        guard swapTotalMB >= 8192 else { return nil }
        return tr("Reported swap capacity: %1$@. Capacity is not a measure of current swap activity.", Self.gb(swapTotalMB * 1024))
    }

    static func gb(_ kb: Int) -> String { MemoryFormat.string(kibibytes: kb) }

    // MARK: sampling

    /// One-off sample (the CLI): measures CPU over a short window. The app keeps a `PulseSampler`
    /// so each refresh costs one cheap pass instead.
    public static func sample(processes: ProcessTable? = nil) -> MachinePulse {
        if processes == nil { return PulseSampler().sample() }
        return measure(hogs: group(processes!.entries, byMemory: memoryLevel() != .normal))
    }

    static func memoryLevel() -> Memory {
        var level: Int32 = 0
        var size = MemoryLayout<Int32>.size
        guard sysctlbyname("kern.memorystatus_vm_pressure_level", &level, &size, nil, 0) == 0 else { return .unknown }
        switch level { case 1: return .normal; case 2: return .warning; case 4: return .critical; default: return .unknown }
    }

    /// Load, memory, swap and thermal state around a list of programs.
    package static func measure(hogs: [Hog]) -> MachinePulse {
        var avg = [Double](repeating: 0, count: 3)
        getloadavg(&avg, 3)
        let memory = memoryLevel()
        var swap = xsw_usage()
        var size = MemoryLayout<xsw_usage>.size
        sysctlbyname("vm.swapusage", &swap, &size, nil, 0)
        let thermal: Thermal
        switch ProcessInfo.processInfo.thermalState {
        case .fair: thermal = .fair
        case .serious: thermal = .serious
        case .critical: thermal = .critical
        default: thermal = .nominal
        }
        let relevantHogs = hogs.map { hog -> Hog in
            var hog = hog
            if !memory.isHigh { hog.advice = nil }
            return hog
        }
        let volume = try? URL(fileURLWithPath: NSHomeDirectory()).resourceValues(forKeys: [.volumeAvailableCapacityKey, .volumeAvailableCapacityForImportantUsageKey])
        return MachinePulse(load1: avg[0], load5: avg[1], cores: ProcessInfo.processInfo.activeProcessorCount,
                            thermal: thermal, memory: memory, swapUsedMB: Int(swap.xsu_used / 1_048_576),
                            swapTotalMB: Int(swap.xsu_total / 1_048_576), hogs: relevantHogs, sampled: Date(),
                            diskFreeBytes: volume?.volumeAvailableCapacity.map(Int64.init),
                            diskAvailableBytes: volume?.volumeAvailableCapacityForImportantUsage)
    }

    /// How many of the busiest programs a reading lists.
    public static let busiestLimit = 4

    /// Folds helper processes into their app and returns the busiest programs (plus the biggest
    /// ones when memory is short).
    /// `limit: nil` returns every program of this user, idle ones included (for `thermo pulse quit`).
    public static func group(_ procs: [AgentProcess], byMemory: Bool = false, me: pid_t = getpid(), limit: Int? = busiestLimit,
                             owner: (AgentProcess) -> String? = { _ in nil }) -> [Hog] {
        group(procs.map { p in
            let reading = p.memoryReading ?? ProcessMemoryReading(footprintKB: p.footprintKB > 0 ? p.footprintKB : nil,
                                                                  residentKB: p.rssKB)
            return Candidate(pid: p.pid, uid: p.uid, name: p.name, cpu: p.cpu,
                             memoryKB: reading.footprintKB ?? reading.residentKB ?? 0,
                             details: ProcessDetails(executable: p.executable, argv: p.argv, cwd: p.cwd),
                             owner: owner(p), residentKB: reading.residentKB, uptime: p.elapsed > 0 ? p.elapsed : nil,
                             memoryMetric: reading.footprintKB != nil ? .footprint : reading.residentKB != nil ? .residentEstimate : .unavailable,
                             ppid: p.ppid, starterExited: p.starterExited)
        }, byMemory: byMemory, me: me, limit: limit)
    }

    /// A process worth considering, with what it takes to name it.
    struct Candidate {
        var pid: pid_t
        var uid: uid_t
        var name: String
        var cpu: Double
        var memoryKB: Int
        var details: ProcessDetails
        var owner: String? = nil
        var residentKB: Int? = nil
        var uptime: TimeInterval? = nil
        var memoryMetric: MemoryMetric = .footprint
        var ppid: pid_t? = nil
        var starterExited = false
    }

    static func group(_ procs: [Candidate], byMemory: Bool, me: pid_t, limit: Int? = busiestLimit) -> [Hog] {
        var byKey: [String: Hog] = [:]
        // Every process given is counted; the size threshold applies to whole programs, so a row
        // never sums only its bigger processes.
        for p in procs {
            let (key, name, app) = groupKey(p.details, fallback: p.name)
            let exe = p.details.executable ?? ""
            var project: String?
            if app == nil, let cwd = p.details.cwd, cwd != "/", !FS.isContainer(cwd) { project = tilde(cwd) }
            // The same rule the action gate applies, so a row never offers what the gate would refuse
            // (an agent started through an interpreter, for example).
            let agent = ProcessTable.agentNames.contains(name.lowercased()) || exe.contains("/claude/versions/")
                || ProcessActionGate.isAgent(.init(pid: p.pid, ppid: 1, uid: p.uid, name: name, executable: p.details.executable,
                                                   argv: p.details.argv, cwd: nil, started: nil))
            let own = p.pid != me && p.uid == getuid() && !exe.hasPrefix("/System/") && !exe.hasPrefix("/usr/")
            let quittable = own && !agent
            let stop: Stop? = !own ? nil : agent ? .agentSession : .end
            let service = !own && SystemService.restartable(executable: p.details.executable, pid: p.pid, ppid: p.ppid ?? 0, uid: p.uid, me: me)
            // In place: copying the row out and back would copy its pids and parts for every process.
            func add(_ h: inout Hog) {
                if app == nil, !h.pids.isEmpty, h.owner != p.owner || h.owners != nil {
                    // Owners disagree: keep each, claim none for the row.
                    var owners = h.owners ?? [h.owner ?? unknownOwner]
                    let o = p.owner ?? unknownOwner
                    if !owners.contains(o) { owners.append(o) }
                    h.owners = owners.count > 1 ? owners : nil
                    h.owner = owners.count > 1 ? nil : p.owner
                }
                if h.pids.isEmpty { h.memoryMetric = p.memoryMetric }
                else if h.memoryMetric != p.memoryMetric { h.memoryMetric = .mixed }
                h.cpu += p.cpu
                h.memoryKB += p.memoryKB
                h.pids.append(p.pid)
                h.quittable = h.quittable && quittable
                if h.pids.count == 1 { h.residentKB = p.residentKB }
                else if let r = p.residentKB, let existing = h.residentKB { h.residentKB = existing + r }
                else { h.residentKB = nil }
                if let u = p.uptime, u > (h.uptime ?? 0) { h.uptime = u }
                if let id = rendererID(p.details.argv), id > (h.pagesOpened ?? 0) { h.pagesOpened = id }
                do {
                    if h.parts == nil { h.parts = [] }
                    h.parts!.append(Part(pid: p.pid, role: role(p.details.argv), memoryKB: p.memoryKB, residentKB: p.residentKB,
                                      memoryMetric: p.memoryMetric, cpu: p.cpu, uptime: p.uptime,
                                      ppid: p.ppid, starterExited: app == nil && stop == .end && p.starterExited ? true : nil,
                                      owner: p.owner, project: project, stop: stop,
                                      restartableService: service ? true : nil))
                }
            }
            add(&byKey[key, default: Hog(id: key, name: name, cpu: 0, memoryKB: 0, pids: [], app: app, quittable: quittable,
                                         project: project, owner: app == nil ? p.owner : nil)])
        }
        // Sorted once per program: dozens of copies of a shell or an agent are common.
        let copies = Dictionary(grouping: byKey.values.filter { $0.app == nil }, by: \.program)
            .mapValues { $0.sorted { $0.memoryKB > $1.memoryKB } }
        for (k, var h) in byKey {
            // Keep the full inventory for drill-down; presentation decides what to expand.
            if let parts = h.parts {
                h.parts = parts.sorted { a, b in
                    a.memoryKB == b.memoryKB ? a.pid < b.pid : a.memoryKB > b.memoryKB
                }
            }
            h.advice = advice(for: h)
            if h.app == nil { h.elsewhere = elsewhere(of: h, in: copies[h.program] ?? []) }
            h.processCount = h.pids.count
            byKey[k] = h
        }
        guard let limit else { return byKey.values.sorted { $0.cpu > $1.cpu } }
        let programs = byKey.values.filter { $0.cpu > 0.5 || $0.memoryKB > 200_000 }
        var top = Array(programs.sorted { $0.cpu > $1.cpu }.prefix(limit).filter { $0.cpu >= 5 })
        if byMemory {
            for h in programs.sorted(by: { $0.memoryKB > $1.memoryKB }).prefix(2) where !top.contains(where: { $0.id == h.id }) {
                top.append(h)
            }
        }
        return top
    }

    static let unknownOwner = "unknown"

    /// What every memory and CPU number in pulse output means; printed with `--json` so a reading
    /// is never an unlabeled "MB".
    public static let units: [String: String] = [
        "activity": "Measured window in seconds. CPU busy percent is machine-wide. Swap rates are MiB/s of VM pages, not physical disk throughput. Simulator and parallel task CPU are percent of one core, overlapping programs.",
        "memoryKB": "KiB. memoryMetric footprint: phys_footprint, Activity Monitor's Memory column, including compressed memory (also when that is swapped out); residentEstimate: resident set size, used when footprint is unavailable; mixed: both within one row; unavailable: not readable",
        "residentKB": "KiB resident set size (RSS) at sampling: pages in RAM now, shared pages counted in every process; not comparable with footprint",
        "cpu": "percent of one core (200 = two cores) over the sampling window",
        "swapUsedMB": "MiB of swap in use, whole machine",
        "uptime": "seconds since the row's longest-running process started",
    ]

    /// Which programs pulse lists and what a row counts.
    public static let selection = "programs: up to 4 using at least 5% CPU, plus the 2 largest by memory when memory is tight. A row is an app with all its processes, or one command-line program in one folder with all its processes there (processCount); elsewhere sums the same program in other folders. thermo pulse inspect NAME lists every copy."

    /// The row a process belongs to: its app, or the same command-line tool in the same folder
    /// (e.g. 4 vitest workers).
    static func groupKey(_ d: ProcessDetails, fallback: String) -> (key: String, name: String, app: String?) {
        let exe = d.executable ?? ""
        if let r = exe.range(of: ".app/") {
            let appPath = String(exe[..<r.lowerBound]) + ".app"
            return (appPath, ((appPath as NSString).lastPathComponent as NSString).deletingPathExtension, appPath)
        }
        let name = unversioned(programName(d, fallback: fallback))
        if isInlineEvaluation(d) {
            // The visible runtime name is shared, but different inline invocations are not
            // the same program. Keep their rows distinct without putting source into the ID.
            let invocation = [name] + d.argv.dropFirst()
            let digest = SHA256.hash(data: Data(invocation.joined(separator: "\0").utf8))
                .map { String(format: "%02x", $0) }.joined()
            return ("cmd:\(name)|inline:\(digest)|\(d.cwd ?? "")", name, nil)
        }
        return ("cmd:\(name)|\(d.cwd ?? "")", name, nil)
    }

    /// The other rows of the same command-line program (other folders), summed. `copies`: every row of it, biggest first.
    static func elsewhere(of h: Hog, in copies: [Hog]) -> Elsewhere? {
        guard copies.count > 1 else { return nil }
        let others = copies.filter { $0.id != h.id }
        guard !others.isEmpty else { return nil }
        let metrics = Set(others.compactMap(\.memoryMetric))
        return Elsewhere(processes: others.reduce(0) { $0 + $1.pids.count },
                         projects: others.map { $0.project ?? unknownOwner },
                         memoryKB: others.reduce(0) { $0 + $1.memoryKB },
                         memoryMetric: metrics.count == 1 ? metrics.first : metrics.isEmpty ? nil : .mixed)
    }

    /// What a Chromium / Electron helper is, from its `--type=` flags.
    static func role(_ argv: [String]) -> String {
        func has(_ prefix: String) -> Bool { argv.contains { $0.hasPrefix(prefix) } }
        if has("--type=gpu-process") { return "GPU" }
        if has("--type=renderer") { return has("--extension-process") ? "extension" : "renderer" }
        if has("--type=utility") { return argv.contains { $0.contains("NetworkService") } ? "network" : "utility" }
        if has("--type=") { return "helper" }
        return "main"
    }

    /// A part's role, for people ("page" rather than "renderer").
    /// What a few command-line tools are, for programs whose name says nothing to most people.
    public static func toolNote(_ name: String) -> String? {
        switch name.lowercased() {
        case "workerd": return tr("workerd is the Cloudflare Workers runtime for local use; wrangler dev and Workers test runs (vitest) start it.")
        case "esbuild": return tr("esbuild is a JavaScript bundler; dev servers and build tools start it.")
        case "chromedriver": return tr("chromedriver drives Chrome for automated browser tests.")
        default: return nil
        }
    }

    public static func roleName(_ role: String) -> String {
        switch role {
        case "GPU": return tr("GPU")
        case "renderer": return tr("page")
        case "extension": return tr("extension")
        case "network": return tr("network")
        case "utility": return tr("utility")
        case "main": return tr("main")
        default: return tr("helper")
        }
    }

    /// Memory pressure and thermal state as words.
    public static func memoryName(_ m: Memory) -> String {
        switch m { case .normal: return tr("normal"); case .warning: return tr("tight"); case .critical: return tr("running out"); case .unknown: return tr("unavailable") }
    }

    public static func thermalName(_ t: Thermal) -> String {
        switch t {
        case .nominal: return tr("normal")
        case .fair: return tr("warm")
        case .serious: return tr("hot, slowing down")
        case .critical: return tr("critical, slowing down")
        }
    }

    /// `--renderer-client-id=1975`: Chromium numbers every renderer it starts.
    static func rendererID(_ argv: [String]) -> Int? {
        argv.lazy.compactMap { a -> Int? in
            guard a.hasPrefix("--renderer-client-id=") else { return nil }
            return Int(a.dropFirst("--renderer-client-id=".count))
        }.first
    }

    /// Optional advice for a large app under pressure. Age/size is not a leak diagnosis,
    /// and no footprint/RSS difference is treated as per-process swap.
    static func advice(for h: Hog) -> Advice? {
        guard h.app != nil, h.quittable, let up = h.uptime, up >= 12 * 3600, h.memoryKB >= 2 * 1_048_576 else { return nil }
        // A large footprint alone does not prove a leak or per-task swap.
        guard h.memoryMetric == nil || h.memoryMetric == .footprint, h.memoryKB >= 6 * 1_048_576 else { return nil }
        let hours = String(Int(up / 3600))
        var text: String
        if let pages = h.pagesOpened, pages >= 100 {
            text = tr("%1$@ has run for %2$@ hours and opened about %3$@ pages; it currently uses %4$@. Restarting may release accumulated memory.",
                      h.name, hours, String(pages), gb(h.memoryKB))
        } else {
            text = tr("%1$@ has run for %2$@ hours; it currently uses %3$@. Restarting may release accumulated memory.", h.name, hours, gb(h.memoryKB))
        }
        // Only promise what was checked.
        let windows = BrowserSession.windows(for: h.name)
        text = sentences(text, restartNote(windows))
        return Advice(kind: "restart", text: text, freesKB: h.memoryKB, windows: windows)
    }

    /// Two sentences as one (no space after a Chinese full stop).
    public static func sentences(_ a: String, _ b: String) -> String {
        a.isEmpty ? b : a + (a.hasSuffix("。") ? "" : " ") + b
    }

    /// What restarting does to the app's windows, in plain words.
    public static func restartNote(_ w: BrowserSession.Windows) -> String {
        switch w {
        case .restoresItself: return tr("It reopens your tabs itself.")
        case .thermoReopensTabs: return tr("It is not set to reopen its tabs, so Thermo saves them and opens them again; anything typed and not sent is lost.")
        case .unknown: return tr("Save your work first: it may not reopen its windows.")
        }
    }

    static let interpreters: Set<String> = ["node", "python", "python3", "ruby", "bun", "deno", "java", "perl", "php", "uv", "npx", "tsx", "ts-node"]

    /// Interpret only runtime options before the script/module operand. A script's own
    /// `-e` argument must not change its name, and preload/encoding options consume values.
    private static func isInlineEvaluation(_ d: ProcessDetails) -> Bool {
        let runtime = (d.argv.first.map { ($0 as NSString).lastPathComponent } ?? "").lowercased()
        let flags: [String], values: Set<String>
        if runtime.hasPrefix("python") {
            flags = ["-c"]; values = ["-W", "-X", "--check-hash-based-pycs"]
        } else {
            switch runtime {
            case "node", "bun", "tsx", "ts-node":
                flags = ["-e", "--eval", "-p", "--print"]
                values = ["-r", "--require", "--import", "--loader", "--experimental-loader", "--input-type", "--conditions", "--title", "--icu-data-dir", "--openssl-config", "--redirect-warnings", "--env-file", "--env-file-if-exists", "--cwd", "--tsconfig", "--project", "--compiler-options"]
            case "ruby":
                flags = ["-e"]
                values = ["-I", "-r", "-C", "-F", "-K", "-E", "--encoding", "--external-encoding", "--internal-encoding"]
            case "perl":
                flags = ["-e", "-E"]
                values = ["-I", "-M", "-m", "-F"]
            case "php":
                flags = ["-r", "-R", "-B", "-E"]
                values = ["-d", "-c", "-z", "--define", "--php-ini", "--zend-extension"]
            case "deno": flags = []; values = ["--config", "--import-map", "--cert", "--location"]
            default: return false
            }
        }
        let shortInline = Set(flags.filter { $0.count == 2 }.compactMap(\.last))
        let shortValues = Set(values.filter { $0.count == 2 }.compactMap(\.last))
        var index = 1
        while index < d.argv.count {
            let arg = d.argv[index]
            if arg == "--" { return false }
            if flags.filter({ $0.hasPrefix("--") }).contains(where: { flag in
                arg == flag || arg.hasPrefix(flag + "=")
            }) { return true }
            if values.contains(arg) { index += 2; continue }
            if arg.hasPrefix("-"), !arg.hasPrefix("--") {
                let cluster = Array(arg.dropFirst())
                for (offset, option) in cluster.enumerated() {
                    if runtime.hasPrefix("python"), option == "m" { return false }
                    if shortInline.contains(option) { return true }
                    if shortValues.contains(option) {
                        if offset == cluster.count - 1 { index += 1 }
                        break
                    }
                }
            }
            if !arg.hasPrefix("-") { return runtime == "deno" && arg == "eval" }
            index += 1
        }
        return false
    }

    /// "vitest" rather than "node": for an interpreter, the package or script it runs.
    static func programName(_ d: ProcessDetails, fallback: String) -> String {
        let first = d.argv.first.map { ($0 as NSString).lastPathComponent } ?? (d.executable as NSString?)?.lastPathComponent ?? fallback
        guard interpreters.contains(first.lowercased()) || first.lowercased().hasPrefix("python") else { return first.isEmpty ? fallback : first }
        if isInlineEvaluation(d) { return first }
        for arg in d.argv.dropFirst() where !arg.hasPrefix("-") {
            // …/node_modules/.pnpm/vitest@1/node_modules/vitest/dist/x.js → vitest; …/node_modules/.bin/tsc → tsc
            let parts = arg.split(separator: "/").map(String.init)
            if let i = parts.lastIndex(of: "node_modules"), i + 1 < parts.count {
                let next = parts[i + 1]
                if next == ".bin", i + 2 < parts.count { return parts[i + 2] }
                if next.hasPrefix("@"), i + 2 < parts.count { return next + "/" + parts[i + 2] }
                if next != ".pnpm" { return next }
            }
            if arg.contains("/") || arg.contains(".") {
                let base = ((arg as NSString).lastPathComponent as NSString).deletingPathExtension
                if !base.isEmpty, !["index", "main", "cli", "bin", "server"].contains(base) { return base }
                // index.js and friends say little; their folder says more.
                let dir = ((arg as NSString).deletingLastPathComponent as NSString).lastPathComponent
                if !dir.isEmpty, dir != "dist", dir != "bin", dir != "lib" { return dir }
            }
            if !arg.contains("/") { return arg }  // e.g. `python -m pytest` → handled below
        }
        if let m = d.argv.firstIndex(of: "-m"), m + 1 < d.argv.count { return d.argv[m + 1] }
        return first
    }

    /// `npx desktop-commander@latest` and `desktop-commander` are one program; `@scope/pkg@1.2` → `@scope/pkg`.
    static func unversioned(_ name: String) -> String {
        guard let at = name.lastIndex(of: "@"), at != name.startIndex else { return name }
        let base = String(name[..<at])
        return base.isEmpty || base == "@" ? name : base
    }

    private static let home = NSHomeDirectory()

    static func tilde(_ path: String) -> String {
        return path == home ? "~" : path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path
    }
}
